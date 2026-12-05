# FrameTx specification baseline

Checked **2026-12-05** against immutable upstream sources. The active AA set is **8141,
7906, 8250, 8272, 8298, 8151, and 8288**. PFI and CFI proposals are eligible; DFI proposals are
excluded. EIP-7997 remains a deployment dependency. Already adopted EIP-7702 and EIP-7951
remain available for delegated accounts and P256/WebAuthn verification.

[Source pins and SHA-256 checksums](sources.json) identify byte-for-byte snapshots under
[`upstream/`](upstream/). [Fork inclusion decisions](inclusion.json) are pinned separately:
EIP document status (such as Draft) is not fork-inclusion status (PFI/CFI/SFI/DFI).
The check covers **45 EIPs**, including the complete `requires` dependency chain and
vFrame's EIP-712/EIP-1153 dependencies, plus **9 fork-inclusion records** with checksummed
status-history extracts. Inclusion records retain the upstream file hashes as provenance.
See the [2026-12-05 review](reviews/2026-12-05.md) for changes and implementation boundaries.

| EIP | Inclusion | Current specification | Toolkit boundary |
|---|---|---|---|
| [8141](https://eips.ethereum.org/EIPS/eip-8141) | Hegotá SFI | Envelope with `fees = [max_fee, max_priority_fee_per_gas]` and execution/state limits; length-committing signature hash; native SIGDATACOPY; EIP-7778 block accounting | Compiler, REVM, Forge and opt-in Anvil. Opcode-level EIP-8037 and public-mempool policy remain incomplete. |
| [7906](https://eips.ethereum.org/EIPS/eip-7906) | Hegotá CFI | Read-only trailing ASSERT (mode 3) frames; TXTRACE `0xB6` (params `0x00`-`0x1A`, flat 100 gas) and EVENTDATACOPY `0xB7` | Opcodes over host-supplied traces (`setFrameTx`). No raw ASSERT suffix execution, rollback or trace construction. |
| [8250](https://eips.ethereum.org/EIPS/eip-8250) | Hegotá CFI | `nonce_keys` and `nonce_seq`; `[]` is the legacy nonce and key 0 is ordinary; `nonce_seq = 2**64-1` is single-use; 12,100 access gas and 97,920 first-use state gas per key | Current keyed envelope, stateful checks and Anvil consumption. Activation-boundary eviction and keyed public-pool replacement are not modeled. |
| [8272](https://eips.ethereum.org/EIPS/eip-8272) | Hegotá CFI | Leading VERIFY frame at `0x8272D9679689Ea2f307140CdF9002D27dC00Ffff` with 72-byte tuples; canonical code by keyless deployment; EIP-7843 slotNumber | Tuple encoding helper. Canonical code is not installed, since Anvil tracks no slot numbers. |
| [8298](https://eips.ethereum.org/EIPS/eip-8298) | Hegotá CFI | SETCODEFROM `0xA7` adopts regular deployed code, written at the end of the successful top-level frame | REVM opcode behind Anvil `--enable-eip8298` (Prague+), solc `setcodefrom` at `@future`. Block-access-list code-hash entry not modeled. |
| [8151](https://eips.ethereum.org/EIPS/eip-8151) | Hegotá CFI | ecRecover checks recovered account raw code; empty output on failure or rejection; 3000 + 3100 cold / 200 warm | Existing opt-in compiler/REVM/Foundry support. Does not follow the delegation target. |
| [8288](https://eips.ethereum.org/EIPS/eip-8288) | No fork record | DEP_VERIFY (mode 4) frames of 96-byte `(scheme, data_hash, vk_hash)` triples; leanSPHINCS `0x10` only; 30,000 proof gas per triple; fixed receipt | Static frame rules, proof gas, fixed receipt, `dependencies(tx)` and a 16-dependency RPC limit. Proofs, `AGGREGATED_VK` and `DEPS_HASH` are not verified: dependencies are trusted locally. |

The latest inclusion records come from
[ethereum/forkcast](https://github.com/ethereum/forkcast/tree/94bba22de4ee2a6f6a068020853f38d9d4b10b7f/src/data/eips).
EIP-8250, EIP-8272 and EIP-7906 became Considered at ACDE 246 (2026-09-24); EIP-8151 and
EIP-8298 at ACDE 247 (2026-10-08). EIP-7819 and EIP-7851 were declined for Hegotá at
[ACDE 245, 2026-09-10](https://forkcast.org/calls/acde/245/). Their compiler opcodes,
REVM implementations, Anvil flags, and Solidity helpers are removed.

## Breaking changes from the 2026-09-16 profile

- `fees` is `[max_fee, max_priority_fee_per_gas]`: one wei budget replaces the per-gas and
  blob caps. The transaction is invalid if `max_fee` is below `max_gas * base_fee +
  blob_fee`; the tip is capped by the remaining budget. `TXPARAM 0x04` is `max_fee`;
  `0x05` and `0x06` halt. `FrameTxLib.maxFee()` replaces `maxFeePerGas`, `maxFeePerBlobGas`
  and `maxCost`, and paymasters cap on `max_fee`, an upper bound of `max_cost`.
- The signature hash replaces an empty-`msg` entry's bytes with their length, so the length
  is committed. Such bytes are priced as non-zero data. Existing signatures must be regenerated.
- `EXPIRY_VERIFIER` moved to `0x81413f0cF12e9b6a49B1D0439E081c577D57FfFf`.
- EIP-8250: `nonce_keys = []` selects the legacy account nonce (`TXPARAM 0x0E/0x0F/0x10`
  return 0, `keccak256(bytes32(0))`, 0); the `[0]` alias is gone.
- EIP-7906: POST_TX is renamed ASSERT; TXTRACE moves to `0xB6` with `param` on top of the
  stack and a new table including code and nonce diffs; EVENTDATACOPY moves to `0xB7`.
  The toolkit-local TXDIFF and RECENTROOTREFLOAD fixtures are removed.
- EIP-8037 caps ordinary transaction gas_limit at 2**32-1. EIP-8141 still explicitly
  bounds summed frame budgets below 2**64 and execution by EIP-7825. This toolkit follows
  the frame-specific constraints rather than silently applying the ordinary scalar cap.

## Checking for drift

```bash
tools/check-spec-drift.sh                  # all selected proposals and dependencies
tools/check-spec-drift.sh --offline        # verify local snapshot checksums
tools/check-spec-drift.sh --diff 8141 8250 # inspect selected upstream changes
```

The checker resolves EIPs master and Forkcast main once each, then fetches files at those
immutable revisions. It checks source hashes, required-dependency coverage, the EIP-8141
canonical copy, and inclusion status/call/date against verified evidence. The default
run also checks the two declined proposals for changes. It never changes the pins.
Review [VERSIONS.md](../VERSIONS.md) before advancing a source or toolchain revision.
