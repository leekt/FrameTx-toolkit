//! A leanVM-backed EIP-8288 proof system for Anvil, and leanSPHINCS keys.
//!
//! A dependency `(LEANSPHINCS, data_hash, vk)` is the leanVM claim
//! `(public_key = vk, message = data_hash)`. A direct proof is the signature; a
//! recursive proof is a leanVM aggregate proof whose claims are exactly the
//! dependencies.
//!
//! TODO(EIP-8288): the EIP commits a dependency proof to `get_deps_hash(deps)`;
//! leanVM commits to its own encoding of the sorted claim list. The two bind
//! the same set, but they are different digests until `DEPS_HASH` is fixed.

use alloy_primitives::{B256, Bytes};
use anvil::DependencyBackend;
use foundry_primitives::{Dependency, dep};
use lean_vm::{
    AggregateClaims, AggregateProof, MAX_RECURSIONS, OutputClaims, aggregate,
    lean_sphincs::{
        LeanSphincsPublicKey, LeanSphincsSignature, SECRET_KEY_LEN, SIG_SIZE, SecretKey, key_gen,
        sign, verify,
    },
};
use std::sync::Once;

/// leanVM code rate.
///
/// TODO(leanVM): proof parameters are not final.
pub const LOG_INV_RATE: usize = 2;

/// The leanVM claims a dependency list stands for, or `None` if one is not leanSPHINCS.
pub fn claims(deps: &[Dependency]) -> Option<AggregateClaims> {
    let mut lean_sphincs = deps
        .iter()
        .map(|d| {
            (d.scheme == dep::LEANSPHINCS_SCHEME)
                .then(|| (LeanSphincsPublicKey::from_bytes(&d.verification_key_hash.0), d.data_hash.0))
        })
        .collect::<Option<Vec<_>>>()?;
    lean_sphincs.sort();
    lean_sphincs.dedup();
    Some(AggregateClaims { lean_sphincs, ..Default::default() })
}

fn signature(proof: &[u8]) -> Option<LeanSphincsSignature> {
    <&[u8; SIG_SIZE]>::try_from(proof).ok().map(LeanSphincsSignature::from_bytes)
}

/// [`DependencyBackend`] proving with leanVM.
#[derive(Debug)]
pub struct LeanVmBackend;

impl LeanVmBackend {
    /// Starts leanVM's prover (once per process).
    pub fn new() -> Self {
        static SETUP: Once = Once::new();
        SETUP.call_once(|| lean_vm::setup(0));
        Self
    }
}

impl Default for LeanVmBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl DependencyBackend for LeanVmBackend {
    fn verify_direct(&self, dep: &Dependency, proof: &[u8]) -> bool {
        dep.scheme == dep::LEANSPHINCS_SCHEME
            && signature(proof).is_some_and(|sig| {
                verify(
                    &LeanSphincsPublicKey::from_bytes(&dep.verification_key_hash.0),
                    &dep.data_hash.0,
                    &sig,
                )
            })
    }

    fn verify_recursive(&self, deps: &[Dependency], proof: &[u8]) -> bool {
        let Some(claims) = claims(deps) else { return false };
        AggregateProof::from_bytes(proof).is_some_and(|proof| proof.verify(&claims))
    }

    fn aggregate(
        &self,
        deps: &[Dependency],
        direct: &[(Dependency, Bytes)],
        children: &[(Vec<Dependency>, Bytes)],
    ) -> Result<Bytes, String> {
        let output = claims(deps).ok_or("unsupported dependency scheme")?;
        // ponytail: one level of recursion; fold children in rounds if a block ever has more.
        if children.len() > MAX_RECURSIONS {
            return Err(format!("{} child proofs exceed MAX_RECURSIONS", children.len()));
        }
        let children = children
            .iter()
            .map(|(deps, proof)| {
                Some((claims(deps)?, AggregateProof::from_bytes(proof)?))
            })
            .collect::<Option<Vec<_>>>()
            .ok_or("malformed child proof")?;
        let raw = direct
            .iter()
            .map(|(dep, proof)| {
                Some((
                    LeanSphincsPublicKey::from_bytes(&dep.verification_key_hash.0),
                    dep.data_hash.0,
                    signature(proof)?,
                ))
            })
            .collect::<Option<Vec<_>>>()
            .ok_or("malformed signature")?;
        let (_, proof) =
            aggregate(&children, vec![], raw, None, OutputClaims::Only(&output), LOG_INV_RATE)
                .map_err(|err| format!("{err:?}"))?;
        Ok(proof.to_bytes().into())
    }
}

/// A leanSPHINCS key pair.
#[derive(Clone)]
pub struct LeanSphincsKey {
    secret: SecretKey,
    public: LeanSphincsPublicKey,
}

impl LeanSphincsKey {
    /// A deterministic key for tests.
    pub fn from_seed(seed: u8) -> Self {
        let secret = [seed; SECRET_KEY_LEN];
        Self { public: key_gen(&secret), secret }
    }

    /// `PK.seed || PK.root`: the account's `pubKey` and the triple's `vk`.
    pub fn vk(&self) -> B256 {
        B256::from(self.public.to_bytes())
    }

    /// The signature over `message`: the direct proof of `(vk, message)`.
    pub fn sign(&self, message: B256) -> Bytes {
        Bytes::copy_from_slice(&sign(&self.secret, &message.0).to_bytes())
    }
}
