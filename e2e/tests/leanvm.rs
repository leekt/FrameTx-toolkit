//! LeanSphincsAccount on Anvil with real leanSPHINCS signatures and leanVM
//! proofs: accounts from the real factory, EIP-8288 wrappers in both modes, and
//! the per-block aggregated proof checked independently of the node.

mod common;

use alloy_eips::Encodable2718;
use alloy_primitives::{Address, B256, U256, keccak256};
use anvil::DependencyBackend;
use common::*;
use foundry_primitives::{Dependency, DependencyWrapper, deduplicate_and_sort, deps_hash};
use frametx_e2e::{LeanSphincsKey, LeanVmBackend, claims};
use lean_vm::AggregateProof;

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
