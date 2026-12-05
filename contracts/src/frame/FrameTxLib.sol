// SPDX-License-Identifier: CC0-1.0
pragma solidity ^0.8.30;

/// @title  FrameTxLib
/// @author taek <leekt216@gmail.com>
/// @notice Typed Solidity surface over the EIP-8141/native-SIGDATACOPY
///         opcodes: APPROVE (0xaa), TXPARAM (0xb0), FRAMEDATALOAD (0xb1),
///         FRAMEDATACOPY (0xb2), FRAMEPARAM (0xb3), SIGPARAM (0xb4), and
///         SIGDATACOPY (0xb5); the EIP-7906 ASSERT-frame opcodes TXTRACE (0xb6)
///         and EVENTDATACOPY (0xb7); and EIP-8288 dependency-frame helpers.
/// @dev    Requires the patched solc (`--experimental --evm-version @future`).
///         The toolkit host supplies the EIP-7906 trace; it is not
///         transaction-wire data.
///         Every function requires an active frame context. An absent context,
///         an out-of-bounds index, or another halt case flagged below causes an
///         exceptional halt, not a revert. TXTRACE and EVENTDATACOPY
///         additionally require the current frame to have MODE_ASSERT.
///
///         All functions are `internal`, so the library inlines and needs no
///         linking or deployment.
library FrameTxLib {
    // ---------------------------------------------------------------- values

    /// Signature schemes (`sigScheme`).
    uint256 internal constant SCHEME_ARBITRARY = 0;
    uint256 internal constant SCHEME_SECP256K1 = 1;
    uint256 internal constant SCHEME_P256 = 2;

    /// Frame modes (`frameMode`). Modes 0-2 are EIP-8141, MODE_ASSERT is
    /// EIP-7906, MODE_DEP_VERIFY is EIP-8288.
    uint256 internal constant MODE_DEFAULT = 0;
    uint256 internal constant MODE_VERIFY = 1;
    uint256 internal constant MODE_SENDER = 2;
    uint256 internal constant MODE_ASSERT = 3;
    uint256 internal constant MODE_DEP_VERIFY = 4;

    /// EIP-8288 dependency schemes (`dependencyScheme`). Only leanSPHINCS is
    /// currently valid; leanSTARK is reserved.
    uint256 internal constant DEP_SCHEME_LEANSPHINCS = 0x10;
    uint256 internal constant DEP_SCHEME_LEANSTARK = 0x11;

    /// Frame statuses (`frameStatus`).
    uint256 internal constant STATUS_FAILED = 0;
    uint256 internal constant STATUS_SUCCESS = 1;
    uint256 internal constant STATUS_SKIPPED = 2;

    /// APPROVE scopes (`approve`, `frameAllowedScope`).
    uint256 internal constant SCOPE_NONE = 0;
    uint256 internal constant SCOPE_PAYMENT = 1;
    uint256 internal constant SCOPE_EXECUTION = 2;
    uint256 internal constant SCOPE_BOTH = 3;

    /// The expiry verifier (`EXPIRY_VERIFIER`), created by a keyless
    /// deployment. A VERIFY frame targeting it carries an 8-byte big-endian
    /// deadline and reverts the transaction once `block.timestamp` passes it.
    address internal constant EXPIRY_VERIFIER = 0x81413f0cF12e9b6a49B1D0439E081c577D57FfFf;

    // ----------------------------------------------------- transaction scope

    /// @notice The current transaction type (TXPARAM 0x00).
    function txType() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x00)
        }
    }

    /// @notice The EIP-8141 scalar nonce or EIP-8250 nonce_seq (TXPARAM 0x01).
    function txNonce() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x01)
        }
    }

    /// @notice The transaction sender (TXPARAM 0x02). Unlike ORIGIN this is
    ///         defined even while no account has approved yet.
    function txSender() internal view returns (address v) {
        assembly ("memory-safe") {
            v := txparam(0x02)
        }
    }

    /// @notice `max_priority_fee_per_gas` (TXPARAM 0x03).
    function maxPriorityFeePerGas() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x03)
        }
    }

    /// @notice `max_fee` (TXPARAM 0x04): the transaction's whole fee budget in
    ///         wei. It bounds what APPROVE PAYMENT collects (`max_cost`), so a
    ///         payer holding `maxFee()` can always cover it.
    function maxFee() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x04)
        }
    }

    /// @notice `len(blob_versioned_hashes)` (TXPARAM 0x07).
    function blobCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x07)
        }
    }

    /// @notice The canonical signature hash (TXPARAM 0x08): the digest every
    ///         protocol-verified signature with an empty `msg` signed. Commits
    ///         to the chain id, nonce, sender, fees and every frame.
    function sigHash() internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := txparam(0x08)
        }
    }

    /// @notice `len(frames)` (TXPARAM 0x09).
    function frameCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x09)
        }
    }

    /// @notice The index of the frame executing right now (TXPARAM 0x0A).
    function currentFrameIndex() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x0A)
        }
    }

    /// @notice `len(signatures)` (TXPARAM 0x0B).
    function signatureCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x0B)
        }
    }

    /// @notice State gas remaining in the currently executing frame
    ///         (TXPARAM 0x0C). The toolkit meters the state dimension for the
    ///         charges EIP-8141 itself defines; opcode-level EIP-8037 charges
    ///         are not modeled yet.
    function stateGasLeft() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txparam(0x0C)
        }
    }

    /// @notice Pre-state sender account nonce, unchanged by keyed nonce consumption (EIP-8250).
    function legacyNonce() internal view returns (uint256 v) {
        assembly ("memory-safe") { v := txparam(0x0D) }
    }

    /// @notice Number of selected nonce keys (EIP-8250).
    function nonceKeyCount() internal view returns (uint256 v) {
        assembly ("memory-safe") { v := txparam(0x0E) }
    }

    /// @notice Hash of the length-prefixed, sorted nonce key set (EIP-8250);
    ///         `keccak256(bytes32(0))` for the empty set.
    function nonceKeysHash() internal view returns (bytes32 v) {
        assembly ("memory-safe") { v := txparam(0x0F) }
    }

    /// @notice First selected nonce key, or zero for the empty set. Key zero is
    ///         an ordinary key: check `nonceKeyCount() == 0` for the legacy nonce.
    function firstNonceKey() internal view returns (uint256 v) {
        assembly ("memory-safe") { v := txparam(0x10) }
    }

    // ----------------------------------------------------------- frame scope
    // FRAMEPARAM halts on an out-of-bounds `frameIndex`.

    /// @notice The frame's resolved target (FRAMEPARAM 0x00). A null target in
    ///         the envelope resolves to the sender before execution.
    function frameTarget(uint256 frameIndex) internal view returns (address v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x00)
        }
    }

    /// @notice The frame's execution gas limit, `limits.execution`
    ///         (FRAMEPARAM 0x01).
    function frameGasLimit(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x01)
        }
    }

    /// @notice The frame's mode (FRAMEPARAM 0x02): one of the MODE_* values.
    function frameMode(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x02)
        }
    }

    /// @notice The frame's raw flags (FRAMEPARAM 0x03).
    function frameFlags(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x03)
        }
    }

    /// @notice `len(data)` of the frame's input (FRAMEPARAM 0x04).
    function frameDataLength(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x04)
        }
    }

    /// @notice A PAST frame's status (FRAMEPARAM 0x05): one of the STATUS_*
    ///         values. Asking about the current or a later frame is an
    ///         exceptional halt, so guard with `currentFrameIndex()`.
    function frameStatus(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x05)
        }
    }

    /// @notice The scopes the frame allows APPROVE to grant (FRAMEPARAM 0x06):
    ///         `flags & 0x3`, one of the SCOPE_* values.
    function frameAllowedScope(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x06)
        }
    }

    /// @notice Whether the frame belongs to an atomic batch (FRAMEPARAM 0x07).
    function frameIsAtomicBatch(uint256 frameIndex) internal view returns (bool v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x07)
        }
    }

    /// @notice The frame's value (FRAMEPARAM 0x08).
    function frameValue(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x08)
        }
    }

    /// @notice The frame's state gas limit, `limits.state` (FRAMEPARAM 0x09).
    function frameStateGasLimit(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x09)
        }
    }

    /// @notice A PAST frame's receipt `gas_used.execution` (FRAMEPARAM 0x0A).
    ///         Asking about the current or a later frame is an exceptional
    ///         halt, so guard with `currentFrameIndex()`.
    function frameExecutionGasUsed(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x0A)
        }
    }

    /// @notice A PAST frame's receipt `gas_used.state` (FRAMEPARAM 0x0B). A
    ///         later frame's refill may still reduce it. Halts for the current
    ///         or a later frame.
    function frameStateGasUsed(uint256 frameIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := frameparam(frameIndex, 0x0B)
        }
    }

    /// @notice One word of a frame's input data (FRAMEDATALOAD), CALLDATALOAD
    ///         semantics: bytes past the end read as zero.
    function frameDataLoad(uint256 frameIndex, uint256 offset) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := framedataload(offset, frameIndex)
        }
    }

    /// @notice A slice of a frame's input data (FRAMEDATACOPY), CALLDATACOPY
    ///         semantics: bytes past the end are zero-filled, no bounds check.
    function frameDataSlice(uint256 frameIndex, uint256 offset, uint256 length)
        internal
        view
        returns (bytes memory data)
    {
        data = new bytes(length);
        assembly ("memory-safe") {
            framedatacopy(add(data, 0x20), offset, length, frameIndex)
        }
    }

    /// @notice A frame's full input data.
    function frameData(uint256 frameIndex) internal view returns (bytes memory) {
        return frameDataSlice(frameIndex, 0, frameDataLength(frameIndex));
    }

    /// @notice Whether the frame is the expiry verifier frame. The protocol
    ///         admits at most one, only as frame 0, so `isExpiryFrame(0)` is the
    ///         whole question of whether the transaction carries a deadline.
    function isExpiryFrame(uint256 frameIndex) internal view returns (bool) {
        return frameMode(frameIndex) == MODE_VERIFY && frameTarget(frameIndex) == EXPIRY_VERIFIER;
    }

    /// @notice An expiry frame's deadline: its 8-byte big-endian frame data,
    ///         which FRAMEDATALOAD returns left-aligned in the first word. Only
    ///         meaningful when `isExpiryFrame(frameIndex)` holds.
    function expiryDeadline(uint256 frameIndex) internal view returns (uint64) {
        return uint64(uint256(frameDataLoad(frameIndex, 0)) >> 192);
    }

    // ------------------------------------------------------- signature scope
    // SIGPARAM halts on an out-of-bounds `signatureIndex`.

    /// @notice The signer the protocol recovered and verified (SIGPARAM 0x00).
    ///         A verified fact, not a recovery: no ecrecover here. Halts for an
    ///         ARBITRARY entry, which has no protocol signer. Generic address
    ///         policies may use that as fail-closed behavior; policies that branch
    ///         or skip unsupported entries should inspect `sigScheme` first.
    function sigSigner(uint256 signatureIndex) internal view returns (address v) {
        assembly ("memory-safe") {
            v := sigparam(signatureIndex, 0x00)
        }
    }

    /// @notice The entry's signature scheme (SIGPARAM 0x01): SCHEME_*.
    function sigScheme(uint256 signatureIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := sigparam(signatureIndex, 0x01)
        }
    }

    /// @notice The entry's `msg` field (SIGPARAM 0x02). Zero means the entry
    ///         signed the canonical signature hash -- this transaction. Any
    ///         other value is a digest signed in some other context; counting
    ///         it as approval of this transaction is a replay hole.
    function sigMsg(uint256 signatureIndex) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := sigparam(signatureIndex, 0x02)
        }
    }

    /// @notice Whether the entry signed THIS transaction (`sigMsg == 0`).
    function signedThisTx(uint256 signatureIndex) internal view returns (bool) {
        return sigMsg(signatureIndex) == bytes32(0);
    }

    /// @notice `len(signature)` of an ARBITRARY entry's raw bytes
    ///         (SIGPARAM 0x03). Halts for protocol-validated schemes, whose
    ///         raw bytes -- length included -- are not introspectable.
    function sigLength(uint256 signatureIndex) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := sigparam(signatureIndex, 0x03)
        }
    }

    /// @notice A slice of an ARBITRARY entry's raw signature bytes
    ///         (`SIGDATACOPY` 0xB5), with CALLDATACOPY semantics:
    ///         bytes past the end are zero-filled, no bounds check. Halts if
    ///         the entry's scheme is not ARBITRARY -- protocol-verified schemes
    ///         keep their bytes opaque to allow future aggregation.
    function sigDataSlice(uint256 signatureIndex, uint256 offset, uint256 length)
        internal
        view
        returns (bytes memory data)
    {
        data = new bytes(length);
        assembly ("memory-safe") {
            sigdatacopy(add(data, 0x20), offset, length, signatureIndex)
        }
    }

    /// @notice An ARBITRARY entry's full raw signature bytes.
    function sigData(uint256 signatureIndex) internal view returns (bytes memory) {
        return sigDataSlice(signatureIndex, 0, sigLength(signatureIndex));
    }

    // ------------------------------------------- EIP-7906 ASSERT trace scope
    // Every TXTRACE wrapper exceptional-halts unless the current frame has
    // MODE_ASSERT. Indexed params also halt when the index is out of bounds.
    // `txtrace(param, index)` puts `param` on top of the stack.

    /// @notice Number of addresses with a net balance change (TXTRACE 0x00).
    function traceBalanceDiffCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x00, 0)
        }
    }

    /// @notice Number of `(address, slot)` pairs with a net storage change (TXTRACE 0x01).
    function traceStorageDiffCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x01, 0)
        }
    }

    /// @notice Number of addresses with a net code-hash change (TXTRACE 0x02).
    function traceCodeDiffCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x02, 0)
        }
    }

    /// @notice Number of addresses with a net nonce change (TXTRACE 0x03).
    function traceNonceDiffCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x03, 0)
        }
    }

    /// @notice Account of a balance-diff entry (TXTRACE 0x04).
    function traceBalanceAccount(uint256 index) internal view returns (address v) {
        assembly ("memory-safe") {
            v := txtrace(0x04, index)
        }
    }

    /// @notice Balance of a balance-diff entry at transaction start (TXTRACE 0x05).
    function traceBalanceBefore(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x05, index)
        }
    }

    /// @notice Balance of a balance-diff entry as of this call (TXTRACE 0x06).
    function traceBalanceAfter(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x06, index)
        }
    }

    /// @notice Account of a storage-diff entry (TXTRACE 0x07).
    function traceStorageAccount(uint256 index) internal view returns (address v) {
        assembly ("memory-safe") {
            v := txtrace(0x07, index)
        }
    }

    /// @notice Value of a storage-diff entry at transaction start (TXTRACE 0x08).
    function traceStorageBefore(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x08, index)
        }
    }

    /// @notice Value of a storage-diff entry as of this call (TXTRACE 0x09).
    function traceStorageAfter(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x09, index)
        }
    }

    /// @notice Slot key of a storage-diff entry (TXTRACE 0x0A).
    function traceStorageKey(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x0A, index)
        }
    }

    /// @notice Account of a code-diff entry (TXTRACE 0x0B).
    function traceCodeAccount(uint256 index) internal view returns (address v) {
        assembly ("memory-safe") {
            v := txtrace(0x0B, index)
        }
    }

    /// @notice Code hash of a code-diff entry at transaction start (TXTRACE 0x0C).
    function traceCodeHashBefore(uint256 index) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := txtrace(0x0C, index)
        }
    }

    /// @notice Code hash of a code-diff entry as of this call (TXTRACE 0x0D).
    function traceCodeHashAfter(uint256 index) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := txtrace(0x0D, index)
        }
    }

    /// @notice Account of a nonce-diff entry (TXTRACE 0x0E).
    function traceNonceAccount(uint256 index) internal view returns (address v) {
        assembly ("memory-safe") {
            v := txtrace(0x0E, index)
        }
    }

    /// @notice Nonce of a nonce-diff entry at transaction start (TXTRACE 0x0F).
    function traceNonceBefore(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x0F, index)
        }
    }

    /// @notice Nonce of a nonce-diff entry as of this call (TXTRACE 0x10).
    function traceNonceAfter(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x10, index)
        }
    }

    /// @notice Number of events in emission order (TXTRACE 0x11).
    function traceEventCount() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x11, 0)
        }
    }

    /// @notice Emitter of an event (TXTRACE 0x12).
    function traceEventEmitter(uint256 index) internal view returns (address v) {
        assembly ("memory-safe") {
            v := txtrace(0x12, index)
        }
    }

    /// @notice Number of topics on an event (TXTRACE 0x13).
    function traceEventTopicCount(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x13, index)
        }
    }

    /// @notice Topic 0 on an event; halts if absent (TXTRACE 0x14).
    function traceEventTopic0(uint256 index) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := txtrace(0x14, index)
        }
    }

    /// @notice Topic 1 on an event; halts if absent (TXTRACE 0x15).
    function traceEventTopic1(uint256 index) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := txtrace(0x15, index)
        }
    }

    /// @notice Topic 2 on an event; halts if absent (TXTRACE 0x16).
    function traceEventTopic2(uint256 index) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := txtrace(0x16, index)
        }
    }

    /// @notice Topic 3 on an event; halts if absent (TXTRACE 0x17).
    function traceEventTopic3(uint256 index) internal view returns (bytes32 v) {
        assembly ("memory-safe") {
            v := txtrace(0x17, index)
        }
    }

    /// @notice Byte length of an event's non-indexed data (TXTRACE 0x18).
    function traceEventDataLength(uint256 index) internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x18, index)
        }
    }

    /// @notice Total gas pre-charge deducted from the payer (TXTRACE 0x19).
    function traceGasPreCharge() internal view returns (uint256 v) {
        assembly ("memory-safe") {
            v := txtrace(0x19, 0)
        }
    }

    /// @notice Account charged the gas pre-charge (TXTRACE 0x1A).
    function traceGasPayer() internal view returns (address v) {
        assembly ("memory-safe") {
            v := txtrace(0x1A, 0)
        }
    }

    /// @notice A strict slice of an event's non-indexed data (EVENTDATACOPY
    ///         0xb7). Exceptional-halts outside MODE_ASSERT, for an invalid
    ///         event index, or when `dataOffset + length` exceeds the source;
    ///         unlike frame/signature copies, it never zero-fills an overrun.
    function eventDataSlice(uint256 eventIndex, uint256 dataOffset, uint256 length)
        internal
        view
        returns (bytes memory data)
    {
        data = new bytes(length);
        assembly ("memory-safe") {
            eventdatacopy(eventIndex, add(data, 0x20), dataOffset, length)
        }
    }

    /// @notice An event's full non-indexed data. ASSERT-only.
    function eventData(uint256 eventIndex) internal view returns (bytes memory) {
        return eventDataSlice(eventIndex, 0, traceEventDataLength(eventIndex));
    }

    // ---------------------------------------- EIP-8288 dependency-frame scope
    // A MODE_DEP_VERIFY frame's data is a list of 96-byte triples
    // `(bytes32 scheme, bytes32 dataHash, bytes32 vkHash)`. The protocol has
    // already proven every triple; a zero `dataHash` stands for `sigHash()`.

    /// @notice Number of dependency triples in `frameIndex`, or 0 if it is not
    ///         a dependency frame.
    function dependencyCount(uint256 frameIndex) internal view returns (uint256) {
        if (frameMode(frameIndex) != MODE_DEP_VERIFY) return 0;
        return frameDataLength(frameIndex) / 96;
    }

    /// @notice Scheme of triple `j` in dependency frame `frameIndex`.
    function dependencyScheme(uint256 frameIndex, uint256 j) internal view returns (uint256) {
        return uint256(frameDataLoad(frameIndex, j * 96));
    }

    /// @notice Data hash of triple `j`, with a zero hash resolved to `sigHash()`.
    function dependencyDataHash(uint256 frameIndex, uint256 j) internal view returns (bytes32 h) {
        h = frameDataLoad(frameIndex, j * 96 + 32);
        if (h == bytes32(0)) h = sigHash();
    }

    /// @notice Verification-key hash of triple `j`.
    function dependencyVkHash(uint256 frameIndex, uint256 j) internal view returns (bytes32) {
        return frameDataLoad(frameIndex, j * 96 + 64);
    }

    // ---------------------------------------------------------------- approve

    /// @notice APPROVE with no return data. Grants `scope` (a SCOPE_* value)
    ///         and EXITS THE FRAME successfully, like RETURN: nothing after
    ///         this call executes. Reverts if `scope` is not a subset of the
    ///         frame's allowed scope, or if the frame is not entitled to the
    ///         grant (EXECUTION requires the frame target to be the sender;
    ///         PAYMENT requires the payer to cover `max_cost`).
    function approve(uint256 scope) internal {
        assembly ("memory-safe") {
            approvetx(0, 0, scope)
        }
    }

    /// @notice APPROVE returning the raw contents of `data` to the frame caller.
    ///         This is RETURN-style data, not ABI encoding of a `bytes` value.
    function approve(uint256 scope, bytes memory data) internal {
        assembly ("memory-safe") {
            approvetx(add(data, 0x20), mload(data), scope)
        }
    }
}
