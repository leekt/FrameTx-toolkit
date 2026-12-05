## Toolkit Appendix: Host-Supplied ASSERT Trace Fixture

### Status and boundary

EIP-7906 now assigns TXTRACE (`0xB6`) and EVENTDATACOPY (`0xB7`) and renames frame mode 3
to ASSERT; REVM and solc implement those opcodes as specified. What remains toolkit-local
is where the trace comes from: the toolkit does not construct it from execution. The
earlier non-normative TXDIFF and RECENTROOTREFLOAD fixtures, and the old `0xb6`-`0xb9`
allocation, are removed.

This appendix documents only the context accepted by the toolkit's `setFrameTx` cheatcode
and REVM host interface. It adds no transaction fields and nothing to
`compute_sig_hash(tx)`.

### Fixture context

| Context value | Introspection | Fixture meaning |
|---|---|---|
| transaction trace | `TXTRACE`, `EVENTDATACOPY` | Supplied balance, storage, code-hash and nonce diffs, events, gas pre-charge, and payer |

`setFrameTx` copies these values into the host context. It does not derive or validate the
trace. Callers must supply internally consistent data: balance, code and nonce diffs in
ascending address order, storage diffs in ascending `(address, key)` order, and events in
global emission order. TXTRACE and EVENTDATACOPY halt unless the current frame has mode
ASSERT; their parameter tables, operand order and gas follow EIP-7906.

The cheatcode supplies `nonce_keys = []`, so TXPARAM `0x0E`/`0x0F`/`0x10` return 0,
`keccak256(bytes32(0))` and 0. Raw keyed transactions supply the actual keys.

### Integration intentionally left pending

- placement and validation of a real ASSERT suffix, trace construction from actual execution,
  execution-body rollback and status-2 receipts;
- public-mempool rules for ASSERT frames.

Until then, the trace context is suitable only for compiler, interpreter, library, and
account-fixture experiments.

## Copyright

Copyright and related rights waived via [CC0](../LICENSE.md).
