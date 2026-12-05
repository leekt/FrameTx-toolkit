//! LeanSphincsAccount on Anvil with real leanSPHINCS signatures and leanVM
//! proofs: accounts from the real factory, EIP-8288 wrappers in both modes, and
//! the per-block aggregated proof checked independently of the node.
//!
//! Contract bytecode comes from `../contracts/out`; run `forge build` in
//! `contracts/` with the patched Foundry first.

use alloy_eips::Encodable2718;
use alloy_network::{ReceiptResponse, TransactionBuilder};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256, keccak256};
use alloy_rpc_types::TransactionRequest;
use alloy_serde::WithOtherFields;
use anvil::{DependencyBackend, NodeConfig, NodeHandle, eth::EthApi, spawn};
use foundry_primitives::{
    Dependency, DependencyWrapper, FoundryNetwork, Frame, TxFrame, deduplicate_and_sort, dep,
    deps_hash, flags, mode,
};
use frametx_e2e::{LeanSphincsKey, LeanVmBackend, claims};
use lean_vm::AggregateProof;

type Api = EthApi<FoundryNetwork>;

/// `(creation, runtime)` bytecode of `name` from the contracts build.
fn artifact(name: &str) -> (Bytes, Bytes) {
    let path = format!("{}/../contracts/out/{name}.sol/{name}.json", env!("CARGO_MANIFEST_DIR"));
    let json: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&path)
            .unwrap_or_else(|err| panic!("{path}: {err}; run `forge build` in contracts/")),
    )
    .unwrap();
    let code = |key: &str| json[key]["object"].as_str().unwrap().parse::<Bytes>().unwrap();
    (code("bytecode"), code("deployedBytecode"))
}

fn selector(signature: &str) -> [u8; 4] {
    keccak256(signature)[..4].try_into().unwrap()
}

async fn node() -> (Api, NodeHandle) {
    spawn(
        NodeConfig::test()
            .with_frame_transactions(true)
            .enable_eip8298(true)
            .with_no_mining(true)
            .with_dependency_backend(LeanVmBackend::new()),
    )
    .await
}

/// Sends an ordinary transaction from a dev account and mines it.
async fn transact(api: &Api, handle: &NodeHandle, to: TxKind, input: Bytes) -> Option<Address> {
    let from = handle.dev_accounts().next().unwrap();
    let mut request = TransactionRequest::default().with_from(from).with_input(input);
    request.to = Some(to);
    let hash = api.send_transaction(WithOtherFields::new(request)).await.unwrap();
    api.mine_one().await.unwrap();
    let receipt = api.transaction_receipt(hash).await.unwrap().unwrap();
    assert!(receipt.0.status(), "setup transaction reverted");
    receipt.0.contract_address
}

/// Deploys the template and factory, and creates the account for each key.
async fn factory_accounts(api: &Api, handle: &NodeHandle, keys: &[&LeanSphincsKey]) -> Vec<Address> {
    let (account_init, account_runtime) = artifact("LeanSphincsAccount");
    let template = transact(api, handle, TxKind::Create, account_init).await.unwrap();
    let (factory_init, _) = artifact("LeanSphincsFactory");
    let factory_init = [factory_init.as_ref(), B256::left_padding_from(template.as_slice()).as_slice()]
        .concat()
        .into();
    let factory = transact(api, handle, TxKind::Create, factory_init).await.unwrap();

    let mut accounts = Vec::new();
    for key in keys {
        let call = |sig: &str| -> Bytes { [selector(sig).as_slice(), key.vk().as_slice()].concat().into() };
        let mut request = TransactionRequest::default().with_input(call("getAddress(bytes32)"));
        request.to = Some(TxKind::Call(factory));
        let predicted = api
            .call(WithOtherFields::new(request), None, Default::default())
            .await
            .unwrap();
        let account = Address::from_slice(&predicted[12..]);

        transact(api, handle, TxKind::Call(factory), call("createAccount(bytes32)")).await;
        // EIP-8298: the account runs exactly the template's code, with its key stored.
        assert_eq!(api.get_code(account, None).await.unwrap(), account_runtime);
        api.anvil_set_balance(account, U256::from(10u64).pow(U256::from(18u64))).await.unwrap();
        accounts.push(account);
    }
    accounts
}

/// `[DEP_VERIFY (0, vk), VERIFY validate(0, 0), SENDER pay `value` to `to`]`:
/// authorized by the dependency alone, with no signature entry.
async fn transfer(api: &Api, from: Address, nonce_gap: u64, key: &LeanSphincsKey, to: Address, value: U256) -> TxFrame {
    let mut triple = vec![0u8; 31];
    triple.push(dep::LEANSPHINCS_SCHEME);
    triple.extend_from_slice(&[0u8; 32]);
    triple.extend_from_slice(key.vk().as_slice());
    let mut validate = selector("validate(uint256,uint256)").to_vec();
    validate.extend_from_slice(&[0u8; 64]);
    let frames = vec![
        Frame {
            mode: mode::DEP_VERIFY,
            gas_limit: dep::LEANSPHINCS_VERIFICATION_GAS,
            data: triple.into(),
            ..Default::default()
        },
        Frame {
            mode: mode::VERIFY,
            flags: flags::APPROVE_EXECUTION_PAYMENT,
            gas_limit: 100_000,
            data: validate.into(),
            ..Default::default()
        },
        // Paying a fresh address creates an account: EIP-8037 state gas.
        Frame {
            mode: mode::SENDER,
            target: Some(to),
            gas_limit: 120_000,
            state_gas_limit: 200_000,
            value,
            ..Default::default()
        },
    ];
    let max_fee_per_gas = api.gas_price() * 2;
    let mut tx = TxFrame {
        chain_id: U256::from(31337u64),
        // Created accounts start at nonce 1 (EIP-161).
        nonce: api.transaction_count(from, None).await.unwrap().to::<u64>() + nonce_gap,
        sender: from,
        frames,
        max_priority_fee_per_gas: U256::from(1u64),
        ..Default::default()
    };
    tx.max_fee = U256::from(max_fee_per_gas) * U256::from(tx.max_gas());
    tx.validate().unwrap();
    tx
}

/// The only dependency of a [`transfer`], with its signature.
fn signed(tx: &TxFrame, key: &LeanSphincsKey) -> (Dependency, Bytes) {
    let [dep] = tx.dependencies()[..] else { panic!("one dependency") };
    assert_eq!(dep.data_hash, tx.signature_hash());
    (dep, key.sign(dep.data_hash))
}

async fn send(api: &Api, wrapper: &DependencyWrapper) -> Result<Vec<B256>, String> {
    api.anvil_send_dependency_wrapper(wrapper.encode().into()).await.map_err(|e| e.to_string())
}

async fn block_of(api: &Api, tx: &TxFrame) -> B256 {
    let receipt = api.transaction_receipt(tx.trie_hash()).await.unwrap().expect("not mined");
    assert!(receipt.0.status(), "dependency transaction reverted");
    // A frame can fail while the transaction succeeds: require every frame to.
    let frames = serde_json::to_value(&receipt.0).unwrap()["frameReceipts"]
        .as_array()
        .expect("frame receipts")
        .clone();
    assert!(frames.iter().all(|f| f["status"] == "0x1"), "a frame failed: {frames:?}");
    receipt.0.block_hash.unwrap()
}

/// Checks the block proof without the node: the proof is a leanVM proof of
/// exactly `deps`, and the header values derive from it.
async fn assert_block_proof(api: &Api, block: B256, deps: &[Dependency]) {
    let proof = api.anvil_get_dependency_proof(block).unwrap().expect("block has a proof");
    assert_eq!(proof.deps, deps);
    assert_eq!(proof.proof_hash, keccak256(&proof.proof));
    assert_eq!(proof.deps_hash, deps_hash(deps));
    let decoded = AggregateProof::from_bytes(&proof.proof).expect("leanVM proof");
    assert!(decoded.verify(&claims(deps).unwrap()), "block proof does not verify");
    // It proves exactly the block's set: dropping a dependency breaks it.
    assert!(!decoded.verify(&claims(&deps[1..]).unwrap()));
}

#[tokio::test(flavor = "multi_thread")]
async fn factory_account_pays_out_with_a_leansphincs_signature() {
    let (api, handle) = node().await;
    let key = LeanSphincsKey::from_seed(1);
    let [account] = factory_accounts(&api, &handle, &[&key]).await[..] else { unreachable!() };
    let recipient = Address::repeat_byte(0xee);
    let value = U256::from(12345u64);
    let tx = transfer(&api, account, 0, &key, recipient, value).await;
    let (dep, sig) = signed(&tx, &key);

    // Without a wrapper the node has no evidence.
    assert!(api.send_raw_transaction(tx.encoded_2718().into()).await.is_err());
    // Another key's signature, and this key's signature over another message, fail.
    let other = LeanSphincsKey::from_seed(2);
    let forged = DependencyWrapper::direct(vec![tx.clone()], |d| other.sign(d.data_hash));
    assert!(send(&api, &forged).await.is_err());
    let replayed = DependencyWrapper::direct(vec![tx.clone()], |_| key.sign(B256::repeat_byte(1)));
    assert!(send(&api, &replayed).await.is_err());

    let wrapper = DependencyWrapper::direct(vec![tx.clone()], |_| sig.clone());
    assert_eq!(send(&api, &wrapper).await.unwrap(), vec![tx.trie_hash()]);
    api.mine_one().await.unwrap();

    let block = block_of(&api, &tx).await;
    assert_eq!(api.balance(recipient, None).await.unwrap(), value);
    let proof = api.anvil_get_dependency_proof(block).unwrap().unwrap();
    assert_eq!(proof.deps, vec![dep]);
    let decoded = AggregateProof::from_bytes(&proof.proof).unwrap();
    assert!(decoded.verify(&claims(&[dep]).unwrap()));
}

#[tokio::test(flavor = "multi_thread")]
async fn one_block_proof_aggregates_direct_and_recursive_wrappers() {
    let (api, handle) = node().await;
    let keys = [1, 2, 3].map(LeanSphincsKey::from_seed);
    let accounts = factory_accounts(&api, &handle, &keys.each_ref()).await;
    let recipient = Address::repeat_byte(0xee);
    let value = U256::from(1u64);
    let a = transfer(&api, accounts[0], 0, &keys[0], recipient, value).await;
    let b = transfer(&api, accounts[1], 0, &keys[1], recipient, value).await;
    // c waits on a nonce gap, so it is wrapped with b but not mined.
    let c = transfer(&api, accounts[2], 1, &keys[2], recipient, value).await;

    // a: mode 0, the signature itself.
    let (_, sig_a) = signed(&a, &keys[0]);
    send(&api, &DependencyWrapper::direct(vec![a.clone()], |_| sig_a.clone())).await.unwrap();

    // b and c: mode 1, one leanVM proof over both.
    let direct = vec![signed(&b, &keys[1]), signed(&c, &keys[2])];
    let bc = deduplicate_and_sort(direct.iter().map(|(d, _)| *d).collect());
    let stark = LeanVmBackend::new().aggregate(&bc, &direct, &[]).unwrap();
    let mut tampered = stark.to_vec();
    *tampered.last_mut().unwrap() ^= 1;
    let bad = DependencyWrapper::recursive(vec![b.clone(), c.clone()], tampered.into());
    assert!(send(&api, &bad).await.is_err(), "a tampered proof must not verify");
    send(&api, &DependencyWrapper::recursive(vec![b.clone(), c.clone()], stark)).await.unwrap();

    api.mine_one().await.unwrap();
    let block = block_of(&api, &a).await;
    assert_eq!(block_of(&api, &b).await, block);
    assert!(api.transaction_receipt(c.trie_hash()).await.unwrap().is_none());
    assert_eq!(api.balance(recipient, None).await.unwrap(), U256::from(2u64));

    // The block proof folds a's signature and the b+c child proof, narrowed to a and b.
    let deps = deduplicate_and_sort([a.dependencies(), b.dependencies()].concat());
    assert_block_proof(&api, block, &deps).await;
}
