//! Migration to LeanSphincsAccount as real Anvil transactions: an EOA through an
//! EIP-7702 delegation and EIP-8298, and a Kernel v3.3 account through an
//! ECDSA-authorized atomic batch, and a non-upgradeable account by moving its
//! funds to a new one. After each, the old ECDSA key is refused and a
//! leanSPHINCS signature, verified by leanVM, moves the account's funds.

mod common;

use alloy_network::ReceiptResponse;
use alloy_consensus::{SignableTransaction, TxEip1559, TxEip7702, TxEnvelope};
use alloy_eips::{Encodable2718, eip7702::Authorization};
use alloy_primitives::{Address, B256, Bytes, FixedBytes, TxKind, U256, keccak256};
use alloy_signer::SignerSync;
use alloy_signer_local::PrivateKeySigner;
use alloy_sol_types::{SolCall, sol};
use common::*;
use foundry_primitives::{Frame, FrameSignature, TxFrame, flags, mode, scheme};
use frametx_e2e::LeanSphincsKey;

sol! {
    function migrate(bytes32 pubKey);
    function pubKey() returns (bytes32);
    function setPubKey(bytes32 pubKey);
    function upgradeTo(address implementation);
    function initialize(bytes21 root, address hook, bytes validatorData, bytes hookData, bytes[] initConfig);
    function createAccount(bytes data, bytes32 salt) returns (address);
    function validate(uint256 signatureIndex);
}

const CHAIN_ID: u64 = 31337;
const ENTRY_POINT: Address = Address::new([0x43; 20]);
/// `bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)`.
const ERC1967_IMPLEMENTATION_SLOT: B256 =
    alloy_primitives::b256!("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc");

async fn raw(api: &Api, tx: TxEnvelope) -> Result<B256, String> {
    api.send_raw_transaction(tx.encoded_2718().into()).await.map_err(|e| e.to_string())
}

async fn pub_key(api: &Api, account: Address) -> B256 {
    B256::from_slice(&call(api, account, pubKeyCall {}.abi_encode().into()).await)
}

/// An EIP-7702 authorization by `signer` to delegate to `to` at `nonce`.
fn authorize(signer: &PrivateKeySigner, to: Address, nonce: u64) -> alloy_eips::eip7702::SignedAuthorization {
    let auth = Authorization { chain_id: U256::from(CHAIN_ID), address: to, nonce };
    let sig = signer.sign_hash_sync(&auth.signature_hash()).unwrap();
    auth.into_signed(sig)
}

#[tokio::test(flavor = "multi_thread")]
async fn eoa_migrates_in_place_and_loses_its_ecdsa_key() {
    let (api, handle) = node().await;
    let template = deploy_template(&api, &handle).await;
    let migrator_init = with_address_arg(artifact("LeanSphincsMigrator").0, template);
    let migrator = transact(&api, &handle, TxKind::Create, migrator_init).await.unwrap();

    let eoa_key = PrivateKeySigner::from_bytes(&B256::repeat_byte(0x42)).unwrap();
    let eoa = eoa_key.address();
    api.anvil_set_balance(eoa, ONE_ETHER).await.unwrap();
    let key = LeanSphincsKey::from_seed(7);
    let fee = api.gas_price() * 2;

    // One type-4 transaction from the EOA: delegate to the migrator (the
    // sender's own nonce is bumped first, hence nonce 1) and call migrate on itself.
    let mut tx = TxEip7702 {
        chain_id: CHAIN_ID,
        nonce: 0,
        gas_limit: 500_000,
        max_fee_per_gas: fee,
        max_priority_fee_per_gas: 1,
        to: eoa,
        input: migrateCall { pubKey: key.vk() }.abi_encode().into(),
        authorization_list: vec![authorize(&eoa_key, migrator, 1)],
        ..Default::default()
    };
    let sig = eoa_key.sign_hash_sync(&tx.signature_hash()).unwrap();
    let hash = raw(&api, tx.clone().into_signed(sig).into()).await.unwrap();
    api.mine_one().await.unwrap();
    assert!(api.transaction_receipt(hash).await.unwrap().unwrap().0.status());

    // Same address, LeanSphincsAccount code (not a delegation indicator), the key stored.
    let code = api.get_code(eoa, None).await.unwrap();
    assert_eq!(code, artifact("LeanSphincsAccount").1);
    assert!(!code.starts_with(&[0xef, 0x01, 0x00]));
    assert_eq!(pub_key(&api, eoa).await, key.vk());

    // The ECDSA key can neither send (EIP-3607)...
    let send = TxEip1559 {
        chain_id: CHAIN_ID,
        nonce: api.transaction_count(eoa, None).await.unwrap().to(),
        gas_limit: 21_000,
        max_fee_per_gas: fee,
        max_priority_fee_per_gas: 1,
        to: TxKind::Call(Address::repeat_byte(0xaa)),
        value: U256::from(1u64),
        ..Default::default()
    };
    let sig = eoa_key.sign_hash_sync(&send.signature_hash()).unwrap();
    let sent = raw(&api, send.into_signed(sig).into()).await;
    api.mine_one().await.unwrap();
    if let Ok(hash) = sent {
        assert!(api.transaction_receipt(hash).await.unwrap().is_none(), "EIP-3607 must reject the ECDSA key");
    }
    assert_eq!(api.balance(Address::repeat_byte(0xaa), None).await.unwrap(), U256::ZERO);

    // ...nor re-delegate (EIP-7702 skips authorities with code), even relayed by someone else.
    let relayer = handle.dev_wallets().next().unwrap();
    tx.nonce = api.transaction_count(relayer.address(), None).await.unwrap().to();
    tx.to = relayer.address();
    tx.input = Bytes::new();
    let eoa_nonce = api.transaction_count(eoa, None).await.unwrap().to();
    tx.authorization_list = vec![authorize(&eoa_key, migrator, eoa_nonce)];
    let sig = relayer.sign_hash_sync(&tx.signature_hash()).unwrap();
    let hash = raw(&api, tx.into_signed(sig).into()).await.unwrap();
    api.mine_one().await.unwrap();
    assert!(api.transaction_receipt(hash).await.unwrap().is_some());
    assert_eq!(api.get_code(eoa, None).await.unwrap(), code, "re-delegation must be ignored");

    // The leanSPHINCS key now moves the funds still held at the old address.
    let to = Address::repeat_byte(0xbb);
    pay_with_leansphincs(&api, eoa, &key, to, U256::from(777u64)).await;
    assert_eq!(api.balance(to, None).await.unwrap(), U256::from(777u64));
}

/// `[VERIFY validate(0), ...senders]` from `account`, authorized by `owner`'s
/// secp256k1 signature: the rail of Kernel's frame shim and of OwnerAccount.
async fn ecdsa_tx(api: &Api, account: Address, owner: &PrivateKeySigner, senders: Vec<Frame>) -> TxFrame {
    let verify = Frame {
        mode: mode::VERIFY,
        flags: flags::APPROVE_EXECUTION_PAYMENT,
        gas_limit: 200_000,
        data: validateCall { signatureIndex: U256::ZERO }.abi_encode().into(),
        ..Default::default()
    };
    let mut tx = TxFrame {
        chain_id: U256::from(CHAIN_ID),
        nonce: api.transaction_count(account, None).await.unwrap().to(),
        sender: account,
        frames: std::iter::once(verify).chain(senders).collect(),
        signatures: vec![FrameSignature {
            scheme: scheme::SECP256K1,
            signer: Bytes::copy_from_slice(owner.address().as_slice()),
            msg: Bytes::new(),
            // The canonical hash commits to the entry's final length.
            signature: vec![0u8; 65].into(),
        }],
        max_priority_fee_per_gas: U256::from(1u64),
        ..Default::default()
    };
    tx.max_fee = U256::from(api.gas_price() * 2) * U256::from(tx.max_gas());
    // EIP-8141 secp256k1 is `v || r || s`, with v the recovery id.
    let sig = owner.sign_hash_sync(&tx.signature_hash()).unwrap();
    let mut encoded = vec![u8::from(sig.v())];
    encoded.extend_from_slice(&sig.r().to_be_bytes::<32>());
    encoded.extend_from_slice(&sig.s().to_be_bytes::<32>());
    tx.signatures[0].signature = encoded.into();
    tx.validate().unwrap();
    tx.validate_signatures().unwrap();
    tx
}

fn self_call(account: Address, data: Vec<u8>, flags: u8) -> Frame {
    Frame {
        mode: mode::SENDER,
        flags,
        target: Some(account),
        gas_limit: 200_000,
        state_gas_limit: 200_000,
        data: data.into(),
        ..Default::default()
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn kernel_upgrades_in_place_and_loses_its_ecdsa_rail() {
    // The repository's experimental-EVM build of Kernel v3.3 is 29.7 KB; the
    // published build fits EIP-170. Only the size differs, not the behaviour.
    let (api, handle) = anvil::spawn(node_config().disable_code_size_limit(true)).await;
    let template = deploy_template(&api, &handle).await;
    let create = |name: &str, args: &[Address]| {
        let mut init = artifact(name).0.to_vec();
        args.iter().for_each(|a| init.extend_from_slice(B256::left_padding_from(a.as_slice()).as_slice()));
        Bytes::from(init)
    };
    let validator = transact(&api, &handle, TxKind::Create, create("ECDSAValidator", &[])).await.unwrap();
    let legacy = transact(&api, &handle, TxKind::Create, create("Kernel", &[ENTRY_POINT])).await.unwrap();
    let factory = transact(&api, &handle, TxKind::Create, create("KernelFactory", &[legacy])).await.unwrap();

    // A Kernel v3.3 account with an ECDSA root validator, as deployed today.
    let owner = PrivateKeySigner::from_bytes(&B256::repeat_byte(0x24)).unwrap();
    let mut root = [0u8; 21];
    root[0] = 0x01; // VALIDATION_TYPE_VALIDATOR
    root[1..].copy_from_slice(validator.as_slice());
    let init = initializeCall {
        root: FixedBytes(root),
        hook: Address::ZERO,
        validatorData: Bytes::copy_from_slice(owner.address().as_slice()),
        hookData: Bytes::new(),
        initConfig: vec![],
    };
    let create_account = createAccountCall { data: init.abi_encode().into(), salt: keccak256("kernel-to-leansphincs") };
    let account = Address::from_slice(&call(&api, factory, create_account.abi_encode().into()).await[12..]);
    transact(&api, &handle, TxKind::Call(factory), create_account.abi_encode().into()).await;

    // Its EntryPoint upgrades it to the EIP-8141 shim, so the ECDSA owner can
    // authorize frame transactions.
    let shim = transact(&api, &handle, TxKind::Create, create("KernelV33FrameAccount", &[legacy, validator])).await.unwrap();
    api.anvil_impersonate_account(ENTRY_POINT).await.unwrap();
    api.anvil_set_balance(ENTRY_POINT, ONE_ETHER).await.unwrap();
    let mut request = alloy_rpc_types::TransactionRequest::default();
    request.from = Some(ENTRY_POINT);
    request.to = Some(TxKind::Call(account));
    request.input = Bytes::from(upgradeToCall { implementation: shim }.abi_encode()).into();
    let hash = api.send_transaction(alloy_serde::WithOtherFields::new(request)).await.unwrap();
    api.mine_one().await.unwrap();
    assert!(api.transaction_receipt(hash).await.unwrap().unwrap().0.status());
    api.anvil_stop_impersonating_account(ENTRY_POINT).await.unwrap();
    api.anvil_set_balance(account, ONE_ETHER).await.unwrap();
    let proxy_code = api.get_code(account, None).await.unwrap();

    // The migration: one atomic batch authorized by the existing ECDSA owner.
    let key = LeanSphincsKey::from_seed(9);
    let migration = ecdsa_tx(
        &api,
        account,
        &owner,
        vec![
            self_call(account, upgradeToCall { implementation: template }.abi_encode(), flags::ATOMIC_BATCH),
            self_call(account, setPubKeyCall { pubKey: key.vk() }.abi_encode(), 0),
        ],
    )
    .await;
    api.send_raw_transaction(migration.encoded_2718().into()).await.unwrap();
    api.mine_one().await.unwrap();
    block_of(&api, &migration).await;

    let implementation = api.storage_at(account, ERC1967_IMPLEMENTATION_SLOT.into(), None).await.unwrap();
    assert_eq!(Address::from_slice(&implementation[12..]), template);
    assert_eq!(api.get_code(account, None).await.unwrap(), proxy_code, "same proxy, same address");
    assert_eq!(pub_key(&api, account).await, key.vk());

    // The ECDSA owner's frame validation is gone: its transaction is not mined.
    let to = Address::repeat_byte(0xcc);
    let pay = Frame { mode: mode::SENDER, target: Some(to), gas_limit: 50_000, state_gas_limit: 200_000, value: U256::from(1u64), ..Default::default() };
    let ecdsa = ecdsa_tx(&api, account, &owner, vec![pay]).await;
    let _ = api.send_raw_transaction(ecdsa.encoded_2718().into()).await;
    api.mine_one().await.unwrap();
    assert!(api.transaction_receipt(ecdsa.trie_hash()).await.unwrap().is_none(), "ECDSA must be refused");
    // Anvil keeps the unminable transaction pending; drop it to free its nonce.
    api.anvil_drop_transaction(ecdsa.trie_hash()).await.unwrap();

    // The leanSPHINCS key moves the funds.
    pay_with_leansphincs(&api, account, &key, to, U256::from(555u64)).await;
    assert_eq!(api.balance(to, None).await.unwrap(), U256::from(555u64));
}

#[tokio::test(flavor = "multi_thread")]
async fn non_upgradeable_account_moves_its_funds_to_a_new_account() {
    let (api, handle) = node().await;
    let owner = PrivateKeySigner::from_bytes(&B256::repeat_byte(0x33)).unwrap();
    let legacy_init = with_address_arg(artifact("OwnerAccount").0, owner.address());
    let legacy = transact(&api, &handle, TxKind::Create, legacy_init).await.unwrap();
    api.anvil_set_balance(legacy, U256::from(3u64) * ONE_ETHER).await.unwrap();

    // The new account comes from the factory; the old owner sends it the funds.
    let key = LeanSphincsKey::from_seed(11);
    let [fresh] = factory_accounts(&api, &handle, &[&key]).await[..] else { unreachable!() };
    let before = api.balance(fresh, None).await.unwrap();
    let moved = U256::from(2u64) * ONE_ETHER;
    let pay = Frame { mode: mode::SENDER, target: Some(fresh), gas_limit: 50_000, value: moved, ..Default::default() };
    let tx = ecdsa_tx(&api, legacy, &owner, vec![pay]).await;
    api.send_raw_transaction(tx.encoded_2718().into()).await.unwrap();
    api.mine_one().await.unwrap();
    block_of(&api, &tx).await;
    assert_eq!(api.balance(fresh, None).await.unwrap(), before + moved);

    // From here only the leanSPHINCS key spends them.
    let to = Address::repeat_byte(0xdd);
    pay_with_leansphincs(&api, fresh, &key, to, moved).await;
    assert_eq!(api.balance(to, None).await.unwrap(), moved);
}
