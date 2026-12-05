// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

/// Frame-context cheatcodes, declared here rather than imported.
///
/// They live in the patched Foundry (`leekt/foundry`) but are not yet in a
/// published `forge-std`, so tests declare the interface against `vm`'s address.
/// `setFrameTx` copies every value supplied by the test; it does not derive or
/// validate the EIP-7906 trace fields.
interface IFrameVm {
    struct FrameTxFrame {
        /// 0 DEFAULT, 1 VERIFY, 2 SENDER, 3 ASSERT (EIP-7906), 4 DEP_VERIFY (EIP-8288).
        uint8 mode;
        /// Low two bits are the approval scope.
        uint8 flags;
        /// Host-supplied resolved target; a real null target resolves to sender.
        address target;
        /// Execution gas limit (`limits.execution`).
        uint64 gasLimit;
        /// State gas limit (`limits.state`, EIP-8037).
        uint64 stateGasLimit;
        uint256 value;
        bytes data;
        /// 0 failed, 1 success, 2 skipped. Only read for frames before the current one.
        uint8 status;
        /// Receipt `gas_used.execution`. Only read for frames before the current one.
        uint64 executionGasUsed;
        /// Receipt `gas_used.state`. Only read for frames before the current one.
        uint64 stateGasUsed;
    }

    struct FrameTxSignature {
        /// 0 ARBITRARY, 1 SECP256K1, 2 P256; all other values are reserved.
        uint8 scheme;
        /// Host-supplied resolved signer. Ignored for ARBITRARY.
        address signer;
        bytes32 msgHash;
        bytes signature;
    }

    struct FrameTxBalanceDiff {
        address account;
        uint256 balanceBefore;
        uint256 balanceAfter;
    }

    struct FrameTxStorageDiff {
        address account;
        uint256 key;
        uint256 valueBefore;
        uint256 valueAfter;
    }

    struct FrameTxCodeDiff {
        address account;
        bytes32 codeHashBefore;
        bytes32 codeHashAfter;
    }

    struct FrameTxNonceDiff {
        address account;
        uint64 nonceBefore;
        uint64 nonceAfter;
    }

    struct FrameTxEvent {
        address emitter;
        bytes32[] topics;
        bytes data;
    }

    /// Host-supplied EIP-7906 trace, read by TXTRACE in an ASSERT frame.
    struct FrameTxTrace {
        FrameTxBalanceDiff[] balanceDiffs;
        FrameTxStorageDiff[] storageDiffs;
        FrameTxCodeDiff[] codeDiffs;
        FrameTxNonceDiff[] nonceDiffs;
        FrameTxEvent[] events;
        uint256 gasPreCharge;
        address gasPayer;
    }

    struct FrameTx {
        address sender;
        /// TXPARAM 0x01: scalar wire nonce.
        uint64 nonce;
        /// State gas remaining in the current frame, TXPARAM 0x0C.
        uint64 stateGasLeft;
        /// Canonical EIP-8141 signature hash; supplied rather than derived by the cheatcode.
        bytes32 sigHash;
        uint256 maxPriorityFeePerGas;
        /// TXPARAM 0x04: the whole fee budget in wei.
        uint256 maxFee;
        /// GASPRICE.
        uint256 gasPrice;
        uint64 blobCount;
        uint64 frameIndex;
        FrameTxFrame[] frames;
        FrameTxSignature[] signatures;
        /// EIP-7906 trace for TXTRACE (0xB6) and EVENTDATACOPY (0xB7).
        FrameTxTrace trace;
        /// Scopes APPROVE may grant, mirroring `frame.flags & 0x3`.
        uint64 approvableScopes;
    }

    function setFrameTx(FrameTx calldata frameTx) external;
    function clearFrameTx() external;
}

// Base class for testing EIP-8141 accounts under Foundry.
//
// The patched forge compiles the frame contracts natively (the project's
// default profile drives the patched solc at the experimental future EVM
// version), and these helpers install the resulting runtimes with vm.etch.
// Execution itself is real -- the patched revm implements the opcodes, and the
// frame context comes from the setFrameTx cheatcode.
abstract contract FrameTest is Test {
    IFrameVm internal constant fvm = IFrameVm(address(vm));

    /// APPROVE scopes.
    uint64 internal constant SCOPE_NONE = 0;
    uint64 internal constant SCOPE_PAYMENT = 1;
    uint64 internal constant SCOPE_EXECUTION = 2;
    uint64 internal constant SCOPE_BOTH = 3;

    /// Frame modes: EIP-8141, EIP-7906 ASSERT, EIP-8288 DEP_VERIFY.
    uint8 internal constant MODE_DEFAULT = 0;
    uint8 internal constant MODE_VERIFY = 1;
    uint8 internal constant MODE_SENDER = 2;
    uint8 internal constant MODE_ASSERT = 3;
    uint8 internal constant MODE_DEP_VERIFY = 4;

    // Installs an account's compiled runtime from forge's own artifacts: the
    // frame contracts are compiled natively by the patched forge under the
    // experimental future-EVM profile. Fails loudly rather than silently
    // etching nothing if the artifact is absent.
    function deployAccount(string memory name, address at) internal returns (address) {
        bytes memory runtime = vm.getDeployedCode(string.concat(name, ".sol:", name));
        require(runtime.length > 0, string.concat("empty artifact for ", name));
        vm.etch(at, runtime);
        return at;
    }

    /// Deploys an account by running its real constructor, from the creation
    /// artifact.
    ///
    /// `deployAccount` etches runtime code, which leaves storage empty and every
    /// `immutable` as the zero placeholder in the artifact's deployed bytecode. An
    /// account configured through immutables (SponsoringPaymaster) can only be set up
    /// this way; for one with a constructor it also beats hand-hashing mapping slots
    /// into `vm.store`, where a wrong slot silently makes every assertion vacuous.
    function deployAccountWithArgs(string memory name, bytes memory args)
        internal
        returns (address account)
    {
        bytes memory initcode =
            abi.encodePacked(vm.getCode(string.concat(name, ".sol:", name)), args);
        assembly {
            account := create(0, add(initcode, 0x20), mload(initcode))
        }
        require(account != address(0), string.concat("deploy failed for ", name));
    }

    /// Fully initialized empty EIP-7906 trace.
    function emptyTrace() internal pure returns (IFrameVm.FrameTxTrace memory trace) {
        trace.balanceDiffs = new IFrameVm.FrameTxBalanceDiff[](0);
        trace.storageDiffs = new IFrameVm.FrameTxStorageDiff[](0);
        trace.codeDiffs = new IFrameVm.FrameTxCodeDiff[](0);
        trace.nonceDiffs = new IFrameVm.FrameTxNonceDiff[](0);
        trace.events = new IFrameVm.FrameTxEvent[](0);
    }

    /// A single-frame VERIFY context: the common shape for validating an account.
    function verifyContext(address account, uint64 approvableScopes, bytes32 sigHash)
        internal
        pure
        returns (IFrameVm.FrameTx memory)
    {
        IFrameVm.FrameTxFrame[] memory frames = new IFrameVm.FrameTxFrame[](1);
        frames[0] = IFrameVm.FrameTxFrame({
            mode: MODE_VERIFY,
            flags: uint8(approvableScopes),
            target: account,
            gasLimit: 100_000,
            stateGasLimit: 0,
            value: 0,
            data: "",
            status: 0,
            executionGasUsed: 0,
            stateGasUsed: 0
        });
        return IFrameVm.FrameTx({
            sender: account,
            nonce: 0,
            stateGasLeft: 0,
            sigHash: sigHash,
            maxPriorityFeePerGas: 0,
            maxFee: 0,
            gasPrice: 0,
            blobCount: 0,
            frameIndex: 0,
            frames: frames,
            signatures: new IFrameVm.FrameTxSignature[](0),
            trace: emptyTrace(),
            approvableScopes: approvableScopes
        });
    }

    /// Synthetic secp256k1 entry modeling the normative canonical-hash case.
    /// `setFrameTx` trusts these fields and performs no cryptographic verification.
    function secpSig(address signer) internal pure returns (IFrameVm.FrameTxSignature memory) {
        return
            IFrameVm.FrameTxSignature({
                scheme: 1, signer: signer, msgHash: bytes32(0), signature: ""
            });
    }

    /// Synthetic P256 entry modeling the normative canonical-hash case.
    /// `setFrameTx` trusts the resolved signer and does not verify or expose the
    /// protocol signature bytes; real `r || s || qx || qy` verification belongs
    /// in an end-to-end frame-transaction test.
    function p256Sig(address signer) internal pure returns (IFrameVm.FrameTxSignature memory) {
        return
            IFrameVm.FrameTxSignature({
                scheme: 2, signer: signer, msgHash: bytes32(0), signature: ""
            });
    }

    /// Synthetic ARBITRARY entry. The host performs no cryptographic validation,
    /// assigns no resolved signer, and exposes these raw bytes through SIGDATACOPY
    /// for the account or paymaster policy to interpret.
    function arbitrarySig(bytes memory signature)
        internal
        pure
        returns (IFrameVm.FrameTxSignature memory)
    {
        return IFrameVm.FrameTxSignature({
            scheme: 0, signer: address(0), msgHash: bytes32(0), signature: signature
        });
    }

    /// Calls the account as the ENTRY_POINT would for its VERIFY frame.
    function callAccount(address account) internal returns (bool ok) {
        (ok,) = account.call("");
    }

    /// Asserts the account approves under this context.
    function assertApproves(address account, IFrameVm.FrameTx memory ctx, string memory reason)
        internal
    {
        fvm.setFrameTx(ctx);
        assertTrue(callAccount(account), reason);
        fvm.clearFrameTx();
    }

    /// Asserts the account refuses under this context.
    ///
    /// A refusal and a wrongly-scoped APPROVE both surface as a failed call, so
    /// pair this with a positive case that pins the scope.
    function assertRefuses(address account, IFrameVm.FrameTx memory ctx, string memory reason)
        internal
    {
        fvm.setFrameTx(ctx);
        assertFalse(callAccount(account), reason);
        fvm.clearFrameTx();
    }

    /// Calls the account with the current frame's own data, as ENTRY_POINT would.
    ///
    /// The no-calldata form above reaches `receive()` on any account that has one,
    /// which succeeds whatever the policy decides; an account behind a Solidity
    /// dispatcher must be driven through this form or every assertion about it is
    /// vacuous. Requiring a selector is what stops an unset `data` from silently
    /// degrading back into that.
    function callAccountFrame(address account, IFrameVm.FrameTx memory ctx)
        internal
        returns (bool ok)
    {
        bytes memory data = ctx.frames[ctx.frameIndex].data;
        require(data.length >= 4, "frame data must carry a selector");
        (ok,) = account.call(data);
    }

    /// `assertApproves` driving the account with its frame data.
    function assertApprovesFrame(address account, IFrameVm.FrameTx memory ctx, string memory reason)
        internal
    {
        fvm.setFrameTx(ctx);
        assertTrue(callAccountFrame(account, ctx), reason);
        fvm.clearFrameTx();
    }

    /// `assertRefuses` driving the account with its frame data.
    function assertRefusesFrame(address account, IFrameVm.FrameTx memory ctx, string memory reason)
        internal
    {
        fvm.setFrameTx(ctx);
        assertFalse(callAccountFrame(account, ctx), reason);
        fvm.clearFrameTx();
    }
}
