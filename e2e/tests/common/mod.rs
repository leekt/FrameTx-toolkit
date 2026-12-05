//! Helpers shared by the end-to-end tests.
//!
//! Contract bytecode comes from `../contracts/out`; run `forge build` in
//! `contracts/` with the patched Foundry first.
#![allow(dead_code)]

use alloy_eips::Encodable2718;
use alloy_network::{ReceiptResponse, TransactionBuilder};
use alloy_primitives::{Address, B256, Bytes, TxKind, U256, keccak256};
use alloy_rpc_types::TransactionRequest;
use alloy_serde::WithOtherFields;
use anvil::{NodeConfig, NodeHandle, eth::EthApi, spawn};
use foundry_primitives::{
    Dependency, DependencyWrapper, FoundryNetwork, Frame, TxFrame, dep, flags, mode,
};
use frametx_e2e::{LeanSphincsKey, LeanVmBackend};

pub type Api = EthApi<FoundryNetwork>;

pub const ONE_ETHER: U256 = U256::from_limbs([1_000_000_000_000_000_000, 0, 0, 0]);

/// `(creation, runtime)` bytecode of `name` from the contracts build.
pub fn artifact(name: &str) -> (Bytes, Bytes) {
    let path = format!("{}/../contracts/out/{name}.sol/{name}.json", env!("CARGO_MANIFEST_DIR"));
    let json: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(&path)
            .unwrap_or_else(|err| panic!("{path}: {err}; run `forge build` in contracts/")),
    )
    .unwrap();
    let code = |key: &str| json[key]["object"].as_str().unwrap().parse::<Bytes>().unwrap();
    (code("bytecode"), code("deployedBytecode"))
}

pub fn selector(signature: &str) -> [u8; 4] {
    keccak256(signature)[..4].try_into().unwrap()
}

pub async fn node() -> (Api, NodeHandle) {
    spawn(node_config()).await
}

/// The e2e node: frame transactions, EIP-8298, EIP-3607 enforced as on
/// mainnet, blocks mined only on request, and leanVM verifying dependencies.
pub fn node_config() -> NodeConfig {
    NodeConfig::test()
        .with_frame_transactions(true)
        .enable_eip8298(true)
        .with_eip3607(true)
        .with_no_mining(true)
        .with_dependency_backend(LeanVmBackend::new())
}

/// Sends an ordinary transaction from a dev account and mines it.
pub async fn transact(api: &Api, handle: &NodeHandle, to: TxKind, input: Bytes) -> Option<Address> {
    let from = handle.dev_accounts().next().unwrap();
    let mut request = TransactionRequest::default().with_from(from).with_input(input);
    request.to = Some(to);
    let hash = api.send_transaction(WithOtherFields::new(request)).await.unwrap();
    api.mine_one().await.unwrap();
    let receipt = api.transaction_receipt(hash).await.unwrap().unwrap();
    assert!(receipt.0.status(), "setup transaction reverted: to {to:?}, gas used {}", receipt.0.gas_used);
    receipt.0.contract_address
}

/// Deploys the template and factory, and creates the account for each key.
/// Deploys the shared LeanSphincsAccount template.
pub async fn deploy_template(api: &Api, handle: &NodeHandle) -> Address {
    transact(api, handle, TxKind::Create, artifact("LeanSphincsAccount").0).await.unwrap()
}

/// `initcode || abi.encode(arg)` for a constructor taking one address.
pub fn with_address_arg(initcode: Bytes, arg: Address) -> Bytes {
    [initcode.as_ref(), B256::left_padding_from(arg.as_slice()).as_slice()].concat().into()
}

/// `selector || words`: ABI calldata whose arguments are all static words.
pub fn calldata(signature: &str, words: &[B256]) -> Bytes {
    let mut data = selector(signature).to_vec();
    words.iter().for_each(|w| data.extend_from_slice(w.as_slice()));
    data.into()
}

/// `eth_call` returning raw output.
pub async fn call(api: &Api, to: Address, input: Bytes) -> Bytes {
    let mut request = TransactionRequest::default().with_input(input);
    request.to = Some(TxKind::Call(to));
    api.call(WithOtherFields::new(request), None, Default::default()).await.unwrap()
}

/// Deploys the template and factory, and creates the account for each key.
pub async fn factory_accounts(api: &Api, handle: &NodeHandle, keys: &[&LeanSphincsKey]) -> Vec<Address> {
    let account_runtime = artifact("LeanSphincsAccount").1;
    let template = deploy_template(api, handle).await;
    let factory_init = with_address_arg(artifact("LeanSphincsFactory").0, template);
    let factory = transact(api, handle, TxKind::Create, factory_init).await.unwrap();

    let mut accounts = Vec::new();
    for key in keys {
        let predicted = call(api, factory, calldata("getAddress(bytes32)", &[key.vk()])).await;
        let account = Address::from_slice(&predicted[12..]);
        let create = calldata("createAccount(bytes32)", &[key.vk()]);
        transact(api, handle, TxKind::Call(factory), create).await;
        // EIP-8298: the account runs exactly the template's code, with its key stored.
        assert_eq!(api.get_code(account, None).await.unwrap(), account_runtime);
        api.anvil_set_balance(account, ONE_ETHER).await.unwrap();
        accounts.push(account);
    }
    accounts
}

/// `[DEP_VERIFY (0, vk), VERIFY validate(0, 0), SENDER pay `value` to `to`]`:
/// authorized by the dependency alone, with no signature entry.
pub async fn transfer(api: &Api, from: Address, nonce_gap: u64, key: &LeanSphincsKey, to: Address, value: U256) -> TxFrame {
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
pub fn signed(tx: &TxFrame, key: &LeanSphincsKey) -> (Dependency, Bytes) {
    let [dep] = tx.dependencies()[..] else { panic!("one dependency") };
    assert_eq!(dep.data_hash, tx.signature_hash());
    (dep, key.sign(dep.data_hash))
}

pub async fn send(api: &Api, wrapper: &DependencyWrapper) -> Result<Vec<B256>, String> {
    api.anvil_send_dependency_wrapper(wrapper.encode().into()).await.map_err(|e| e.to_string())
}

/// The block that mined `tx`, requiring the transaction and all its frames to succeed.
pub async fn block_of(api: &Api, tx: &TxFrame) -> B256 {
    let receipt = api.transaction_receipt(tx.trie_hash()).await.unwrap().expect("not mined");
    assert!(receipt.0.status(), "frame transaction reverted");
    // A frame can fail while the transaction succeeds: require every frame to.
    let frames = serde_json::to_value(&receipt.0).unwrap()["frameReceipts"]
        .as_array()
        .expect("frame receipts")
        .clone();
    assert!(frames.iter().all(|f| f["status"] == "0x1"), "a frame failed: {frames:?}");
    receipt.0.block_hash.unwrap()
}


/// Pays `value` from `account` to `to` in a frame transaction authorized only
/// by a leanSPHINCS signature from `key`, in a mode-0 wrapper, and mines it.
pub async fn pay_with_leansphincs(api: &Api, account: Address, key: &LeanSphincsKey, to: Address, value: U256) {
    let tx = transfer(api, account, 0, key, to, value).await;
    let (_, sig) = signed(&tx, key);
    send(api, &DependencyWrapper::direct(vec![tx.clone()], |_| sig.clone())).await.unwrap();
    api.mine_one().await.unwrap();
    block_of(api, &tx).await;
}
