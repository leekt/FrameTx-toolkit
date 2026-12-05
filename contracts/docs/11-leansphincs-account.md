# LeanSphincsAccount: post-quantum accounts through EIP-8288

[`LeanSphincsAccount`](../src/accounts/LeanSphincsAccount.sol) is the toolkit's
post-quantum account. It is one small contract: a leanSPHINCS public key in storage, a
`validate(frameIndex, tripleIndex)` entry point, key rotation and `receive()`. It has no modules, no fallback
signer and no ECDSA recovery path. It also has no constructor.

## One code template, many accounts

The contract is deployed **once**, as a code template, with `new LeanSphincsAccount()`. It
has no constructor and no immutables. The template's key slot is empty, so the template
itself can never validate. Every account runs exactly the template's code, and only its key
in storage differs. Accounts come into existence three ways, all ending in the same code:

| Starting point | Mechanism | Key written by |
|---|---|---|
| Nothing (new account) | [`LeanSphincsFactory`](../src/accounts/LeanSphincsFactory.sol): CREATE2 initcode adopts the template's code with EIP-8298 `SETCODEFROM` | the initcode |
| EOA | [`LeanSphincsMigrator`](../src/accounts/LeanSphincsMigrator.sol): EIP-7702 delegate, then `SETCODEFROM` | `migrate` |
| Upgradeable proxy | `upgradeTo(template)` | `setPubKey` |

The factory and the migrator both copy the template's code instead of deploying a new copy,
so no account pays the code deposit for its own copy.

### New accounts: `LeanSphincsFactory`

`createAccount(pubKey)` deploys `LeanSphincsInit(pubKey, template)` with CREATE2, using
`pubKey` as the salt. The init constructor stores the key, calls `SETCODEFROM(template)`, and
returns empty data, as EIP-8298 requires of initcode that adopts code. When the creation
completes, the account holds the template's code.

`getAddress(pubKey)` returns the address before deployment, so funds can be sent there first.
Anyone may call `createAccount`: the address commits to the key, so whoever pays the gas gets
the same account.

## How it validates

With [EIP-8288](../../spec/upstream/eip-8288.md), the account checks no signature itself.
The transaction declares the signature as a dependency, and block validity requires a
recursive STARK that proves every declared dependency. A transaction from the account looks
like this:

| # | Mode | Target | Data |
|---|---|---|---|
| 0 | `DEP_VERIFY` (4) | null (the sender) | `0x…10 ‖ 0x00…00 ‖ pubKey`: 96 bytes |
| 1 | `VERIFY` (1), scope `BOTH` | account | `validate(0, 0)` (`0x19730b44`) |
| 2… | `SENDER` | anything | the calls to make |

The triple is `(scheme, data_hash, verification_key_hash)`:

- `scheme` is `LEANSPHINCS_SCHEME = 0x10`, left-padded to 32 bytes.
- `data_hash` is **32 zero bytes**. EIP-8288 replaces a zero data hash with
  `compute_sig_hash(tx)` in `dependencies(tx)`, so the proven statement is "`pubKey` signed
  *this* transaction". A transaction cannot embed its own hash, so zero is the only way to
  say this.
- `verification_key_hash` is the leanSPHINCS public key itself, `PK.seed (16) ‖ PK.root (16)`.

The protocol fixes the frame's other fields: `flags = 0`, `value = 0`, `limits.execution =
3000` per triple, `limits.state = 0`. The frame must not end an atomic batch. Each triple also
adds `dependency_proof_gas = 30000` of intrinsic gas.

`validate(frameIndex, tripleIndex)` reads exactly one triple: the one the transaction
builder points it at. It approves if that triple is `(0x10, 0, pubKey())`. The indices are
VERIFY calldata, which the signature hash covers, so they cannot be re-routed after signing,
and validation costs the same however many frames or triples the transaction carries. It
refuses all of the following:

- a `frameIndex` that is not a `DEP_VERIFY` frame, or a `tripleIndex` past its last triple;
- a triple naming another key;
- the right key with a **non-zero** data hash, which is a signature over some other message;
- the right 32 bytes under `LEANSTARK_SCHEME` (0x11), which is not a signature;
- the triple bytes in a non-`DEP_VERIFY` frame, which no one proves (the first rule);
- an unset (zero) key.

The dependency may sit before or after the VERIFY frame: dependencies bind the
transaction body wherever they appear. The approval scope comes from the VERIFY frame's flags
as in every other toolkit account: `BOTH` for self-relay, `EXECUTION` behind a paymaster,
`PAYMENT` when the account pays for another sender.

The signer submits the transaction in a mode-0 mempool wrapper together with its leanSPHINCS
signature, as the witness for the triple. Mempool nodes and builders aggregate it into the
recursive STARK. None of that touches the account.

### Storage

The key lives at the namespaced slot `keccak256("frametx.leansphincs.pubkey") - 1`, not slot
0. The account can then be installed over existing storage, behind a proxy or at an EOA that
was previously delegated, without colliding with what is already there.

### Key rotation

`setPubKey(bytes32)` is callable only by the account itself: a `SENDER` frame targeting the
account, authorized by the current key. It rejects zero, so rotation cannot lock the account.

## Migrating to a LeanSphincsAccount

The goal of a PQ migration is twofold: the account becomes controllable by the leanSPHINCS
key, and **every pre-quantum key loses control**. A migration that leaves an ECDSA path alive
is not finished, because a quantum attacker uses whichever path is weakest.

All three paths below are executed in
[`test/LeanSphincsMigration.t.sol`](../test/LeanSphincsMigration.t.sol).

Every path below reuses the code template described above.

### 1. EOA → same address (EIP-7702 + EIP-8298)

An EOA cannot be revoked by EIP-7702 alone. Delegated code runs at the EOA's address, but
the ECDSA key can still send transactions and sign a new delegation. EIP-8298 `SETCODEFROM`
closes this. Code that the account itself runs adopts a deployed contract's code as the
account's regular code. Once an account holds regular code, EIP-3607 rejects transactions
from its key, and EIP-7702 refuses to re-delegate it.

[`LeanSphincsMigrator`](../src/accounts/LeanSphincsMigrator.sol) is the one-shot delegate.
The EOA sends **one EIP-7702 (type-4) transaction to itself**:

- `authorization_list`: delegate to the migrator;
- `to`: the EOA itself;
- `data`: `migrate(pubKey)`.

`migrate` requires `msg.sender == address(this)`, so only the EOA can choose the key. Anyone
can relay a signed authorization, but a relayer cannot call `migrate` successfully. It stores
the key in the namespaced slot and executes `SETCODEFROM(template)`. At the end of the
transaction the account's code becomes the LeanSphincsAccount runtime.

What the test checks afterwards:

- the address and balance are unchanged;
- `eoa.code == template.code`, and it no longer begins with `0xef0100`;
- `pubKey()` returns the new key;
- a transaction with the matching dependency validates.

Notes:

- EIP-8298 is experimental. Anvil needs `--enable-eip8298`, and forge needs
  `enable_eip8298 = true`, which this project's `foundry.toml` sets.
- Do not combine the authorization and `migrate` across two transactions unless you must. A
  delegated but unmigrated EOA has no `validate`, so it can send only legacy-typed
  transactions until it calls `migrate`.
- If the EOA already delegates to another frame account, such as
  [`EOA7702FrameAccount`](../src/deprecated/EOA7702FrameAccount.sol), the same type-4
  transaction re-delegates to the migrator.
- Without EIP-8298 there is no in-place EOA migration that removes ECDSA. Use path 3 and
  move the assets.

### 2. Upgradeable smart account → same address (proxy upgrade)

For an ERC-1967/UUPS account such as Kernel v3.3, point the proxy at the template and set the
key. The proxy keeps its address, balance and token approvals. Both steps run as `SENDER`
frames from the account to itself, validated one last time by the old authority:

| # | Mode | Target | Data |
|---|---|---|---|
| 0 | `VERIFY` | account | old validation, e.g. `validate(uint256)` with the ECDSA owner |
| 1 | `SENDER`, `ATOMIC_BATCH_FLAG` | account | `upgradeTo(template)` |
| 2 | `SENDER` | account | `setPubKey(pubKey)` |

The atomic batch matters. If `setPubKey` failed after a committed upgrade, the account would
have no key and no way to set one. The batch reverts both steps together.

After the upgrade, the legacy rails are gone because the implementation no longer has them:

- Frame `validate(uint256)` with the ECDSA owner is refused;
- ERC-4337 `validateUserOp` reverts;
- `upgradeTo` from the old EntryPoint reverts.

The test checks each of these. Leftover storage, such as the Kernel validator configuration,
stays in place but is unreachable. Before upgrading, make sure no installed executor module or
other delegatecall target can still write the implementation slot.

### 3. Non-upgradeable smart account → new address (asset move)

An account whose code cannot change, such as `OwnerAccount`, `MultisigAccount` or
`SessionKeyAccount` here, keeps its old key forever. The only PQ migration is to leave it:

1. Create the new account with `LeanSphincsFactory.createAccount(pubKey)`, or just take
   `getAddress(pubKey)` and deploy later. Anyone may deploy it, because the address commits
   to the key.
2. In one transaction from the old account, authorized by its current policy, use `SENDER`
   frames to transfer ETH, tokens and positions to the new address, and to revoke approvals.

After the move, the old account still exists and its old key still controls it. Treat it as
burned: anything left behind or sent there later is exposed.

## Tests

| File | What it covers |
|---|---|
| `test/LeanSphincsAccount.t.sol` | Approval under `BOTH` and `EXECUTION`; routing to a triple among others or to a dependency frame after the VERIFY frame; refusal for a wrong route, an out-of-range triple, a non-dependency frame index, no dependency, another key, a non-zero data hash, a leanSTARK triple, a non-dependency frame and an unset key; rotation; self-only and non-zero `setPubKey` |
| `test/LeanSphincsAccount.t.sol` (`LeanSphincsSharedDependencyTest`) | A LeanSphincs sender (`EXECUTION`) and a LeanSphincs payer (`PAYMENT`) authorized from one shared dependency frame; neither can use the other's triple; duplicate declarations, either copy approves; triples split across two dependency frames |
| `test/LeanSphincsMigration.t.sol` | Keyless template refuses; factory creates at the predicted address with the template's code and key, and rejects a zero key and a redeploy; EOA → in place via 7702 + SETCODEFROM (address, balance, code, key, no delegation indicator, validation); self-only and non-zero `migrate`; Kernel v3.3 proxy → in place (implementation, key, validation, ECDSA frame, 4337 and EntryPoint upgrade rails all gone); non-upgradeable `OwnerAccount` → asset move |

Like the other account tests, these run the real frame opcodes under the patched revm. The
host context comes from `setFrameTx`, and the cheatcode does not prove dependencies. It also
does not enforce the payer's balance in `APPROVE(PAYMENT)`; only a native frame host does.

The Anvil suite (`foundry/crates/anvil/tests/it/frame_tx.rs`, `lean_sphincs_*`) sends real raw
frame transactions to the compiled LeanSphincsAccount runtime:

- **Self-relay:** carries no signature entry at all. It checks that `dependencies(tx)` replaces
  the zero data hash with the real signature hash and that `dependency_proof_gas` is 30000. It
  also checks the fixed dependency-frame receipt (3000 execution gas, no state gas, no logs),
  the payer, the SENDER effect and the nonce.
- **Wrong key or other message:** never mined.
- **LeanSphincs payer sponsoring a LeanSphincs sender:** both authorized from one shared
  dependency frame.
- **Payer refusals:** a payer that cannot cover `max_cost`, or one routed to the sender's
  triple, is never mined.

With a proof backend installed, Anvil also checks proof aggregation. The same suite runs it
against a stand-in backend: mempool wrappers in both modes, rejection of transactions without
evidence or with forged evidence, one block proof over several wrappers, and a block proof
narrowed when a wrapped transaction is not mined.

[`e2e/`](../../e2e/) runs the whole path with real cryptography: leanSPHINCS signatures and
leanVM proofs, with EIP-3607 enforced. It covers:

- factory accounts paying out under mode-0 and mode-1 wrappers, with the block proof verified
  independently of the node;
- all three migrations above as real transactions: the EOA type-4 migration, after which ECDSA
  can neither send nor re-delegate; the Kernel atomic-batch upgrade, after which ECDSA frame
  validation is refused; and the OwnerAccount asset move;
- after each migration, a payout authorized only by the leanSPHINCS key.

The open caveats are listed as TODOs in the [README](../../README.md#eip-8288-dependencies-end-to-end):
leanVM parameters are not final, `DEPS_HASH` is a placeholder, and the header fields are not in
the block hash.
