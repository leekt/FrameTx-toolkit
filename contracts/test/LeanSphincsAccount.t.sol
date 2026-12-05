// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FrameTest, IFrameVm} from "./FrameTest.sol";
import {LeanSphincsAccount, LEAN_SPHINCS_PUBKEY_SLOT} from "../src/accounts/LeanSphincsAccount.sol";

/// Shared EIP-8288 fixtures: a dependency frame followed by the account's VERIFY frame.
abstract contract LeanSphincsFixtures is FrameTest {
    uint8 internal constant LEANSPHINCS = 0x10;
    uint8 internal constant LEANSTARK = 0x11;
    bytes32 internal constant SIG_HASH = bytes32(uint256(0x8288));

    function triple(uint8 scheme, bytes32 dataHash, bytes32 key)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(bytes32(uint256(scheme)), dataHash, key);
    }

    function frame(uint8 mode, uint8 flags, address target, bytes memory data)
        internal
        pure
        returns (IFrameVm.FrameTxFrame memory)
    {
        return IFrameVm.FrameTxFrame({
            mode: mode,
            flags: flags,
            target: target,
            gasLimit: mode == MODE_DEP_VERIFY ? uint64(3000 * (data.length / 96)) : 100_000,
            stateGasLimit: 0,
            value: 0,
            data: data,
            status: 0,
            executionGasUsed: 0,
            stateGasUsed: 0
        });
    }

    /// `[DEP_VERIFY(deps), VERIFY(account.validate(0, 0))]`, executing the VERIFY frame.
    function depContext(address account, uint64 scope, bytes memory deps)
        internal
        pure
        returns (IFrameVm.FrameTx memory ctx)
    {
        ctx = verifyContext(account, scope, SIG_HASH);
        IFrameVm.FrameTxFrame[] memory frames = new IFrameVm.FrameTxFrame[](2);
        // A null target resolves to the sender.
        frames[0] = frame(MODE_DEP_VERIFY, 0, account, deps);
        frames[1] = frame(
            MODE_VERIFY, uint8(scope), account, abi.encodeCall(LeanSphincsAccount.validate, (0, 0))
        );
        ctx.frames = frames;
        ctx.frameIndex = 1;
    }

    /// Re-point the executing VERIFY frame at triple `j` of frame `i`.
    function route(IFrameVm.FrameTx memory ctx, uint256 i, uint256 j)
        internal
        pure
        returns (IFrameVm.FrameTx memory)
    {
        ctx.frames[ctx.frameIndex].data = abi.encodeCall(LeanSphincsAccount.validate, (i, j));
        return ctx;
    }
}

contract LeanSphincsAccountTest is LeanSphincsFixtures {
    address internal constant ACCOUNT = address(0x5F1C5);
    bytes32 internal constant PUBKEY = keccak256("leanSPHINCS PK.seed || PK.root");
    bytes32 internal constant OTHER_PUBKEY = keccak256("someone else");

    function setUp() public {
        deployAccount("LeanSphincsAccount", ACCOUNT);
        vm.store(ACCOUNT, LEAN_SPHINCS_PUBKEY_SLOT, PUBKEY);
    }

    function test_pubKeyIsInNamespacedSlot() public view {
        assertEq(LeanSphincsAccount(payable(ACCOUNT)).pubKey(), PUBKEY);
        assertEq(vm.load(ACCOUNT, bytes32(0)), bytes32(0), "slot 0 must stay free");
    }

    function test_approvesSelfRelay() public {
        assertApprovesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)),
            "own leanSPHINCS dependency over the sig hash must approve"
        );
    }

    function test_approvesSponsoredExecution() public {
        assertApprovesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_EXECUTION, triple(LEANSPHINCS, 0, PUBKEY)),
            "a paymaster-paid transaction needs EXECUTION only"
        );
    }

    function test_approvesWhenDependencyIsAmongOthers() public {
        bytes memory deps = abi.encodePacked(
            triple(LEANSPHINCS, 0, OTHER_PUBKEY),
            triple(LEANSPHINCS, keccak256("other message"), PUBKEY),
            triple(LEANSPHINCS, 0, PUBKEY)
        );
        assertApprovesFrame(
            ACCOUNT,
            route(depContext(ACCOUNT, SCOPE_BOTH, deps), 0, 2),
            "routed to the third triple"
        );
        assertRefusesFrame(
            ACCOUNT, route(depContext(ACCOUNT, SCOPE_BOTH, deps), 0, 0), "routed to another key"
        );
        assertRefusesFrame(
            ACCOUNT, route(depContext(ACCOUNT, SCOPE_BOTH, deps), 0, 1), "routed to another message"
        );
    }

    function test_refusesTripleIndexOutOfRange() public {
        assertRefusesFrame(
            ACCOUNT,
            route(depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)), 0, 1),
            "an index past the frame's triples must not read padding"
        );
    }

    function test_refusesFrameIndexOfNonDependencyFrame() public {
        assertRefusesFrame(
            ACCOUNT,
            route(depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)), 1, 0),
            "routing to the VERIFY frame itself must refuse"
        );
    }

    function test_approvesDependencyFrameAfterVerifyFrame() public {
        IFrameVm.FrameTx memory ctx = depContext(ACCOUNT, SCOPE_BOTH, "");
        (ctx.frames[0], ctx.frames[1]) = (ctx.frames[1], ctx.frames[0]);
        ctx.frames[1] = frame(MODE_DEP_VERIFY, 0, ACCOUNT, triple(LEANSPHINCS, 0, PUBKEY));
        ctx.frameIndex = 0;
        assertApprovesFrame(ACCOUNT, route(ctx, 1, 0), "dependencies bind the tx wherever they sit");
    }

    function test_refusesWithoutDependency() public {
        IFrameVm.FrameTx memory ctx = depContext(ACCOUNT, SCOPE_BOTH, "");
        ctx.frames[0] = frame(MODE_DEFAULT, 0, address(0xCAFE), "");
        assertRefusesFrame(ACCOUNT, ctx, "no dependency, no approval");
    }

    function test_refusesOtherKey() public {
        assertRefusesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, 0, OTHER_PUBKEY)),
            "another key's signature must not approve"
        );
    }

    function test_refusesSignatureOverOtherMessage() public {
        assertRefusesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, keccak256("old tx"), PUBKEY)),
            "a signature over any explicit message is not a signature over this tx"
        );
    }

    function test_refusesLeanStarkWithSameBytes() public {
        assertRefusesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSTARK, 0, PUBKEY)),
            "a STARK whose vk hash equals the key is not a leanSPHINCS signature"
        );
    }

    function test_refusesTripleInNonDependencyFrame() public {
        IFrameVm.FrameTx memory ctx = depContext(ACCOUNT, SCOPE_BOTH, "");
        ctx.frames[0] = frame(MODE_DEFAULT, 0, address(0xCAFE), triple(LEANSPHINCS, 0, PUBKEY));
        assertRefusesFrame(ACCOUNT, ctx, "bytes in a DEFAULT frame are not proven by anyone");
    }

    function test_refusesWhenKeyUnset() public {
        vm.store(ACCOUNT, LEAN_SPHINCS_PUBKEY_SLOT, bytes32(0));
        assertRefusesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, 0, bytes32(0))),
            "an unset key must fail closed"
        );
    }

    function test_setPubKeyRotates() public {
        vm.prank(ACCOUNT);
        LeanSphincsAccount(payable(ACCOUNT)).setPubKey(OTHER_PUBKEY);

        assertRefusesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, 0, PUBKEY)),
            "the rotated-out key must stop working"
        );
        assertApprovesFrame(
            ACCOUNT,
            depContext(ACCOUNT, SCOPE_BOTH, triple(LEANSPHINCS, 0, OTHER_PUBKEY)),
            "the new key must work"
        );
    }

    function test_setPubKeyOnlySelf() public {
        vm.expectRevert(LeanSphincsAccount.NotSelf.selector);
        LeanSphincsAccount(payable(ACCOUNT)).setPubKey(OTHER_PUBKEY);
    }

    function test_setPubKeyRejectsZero() public {
        vm.prank(ACCOUNT);
        vm.expectRevert(LeanSphincsAccount.ZeroPubKey.selector);
        LeanSphincsAccount(payable(ACCOUNT)).setPubKey(bytes32(0));
    }
}

/// Two LeanSphincs parties in one transaction sharing a single dependency frame:
/// the sender approves EXECUTION, a second LeanSphincs account sponsors PAYMENT.
/// One DEP_VERIFY frame lists both triples; each account is routed to its own.
/// The payer's balance check is enforced only by a native frame host, so it is
/// covered by the Anvil end-to-end test, not here.
contract LeanSphincsSharedDependencyTest is LeanSphincsFixtures {
    address internal constant SENDER = address(0x5E4D);
    address internal constant PAYER = address(0xFA7E);
    bytes32 internal constant SENDER_KEY = keccak256("sender leanSPHINCS key");
    bytes32 internal constant PAYER_KEY = keccak256("payer leanSPHINCS key");
    uint256 internal constant MAX_FEE = 0.25 ether;

    function setUp() public {
        deployAccount("LeanSphincsAccount", SENDER);
        deployAccount("LeanSphincsAccount", PAYER);
        vm.store(SENDER, LEAN_SPHINCS_PUBKEY_SLOT, SENDER_KEY);
        vm.store(PAYER, LEAN_SPHINCS_PUBKEY_SLOT, PAYER_KEY);
        vm.deal(PAYER, MAX_FEE);
    }

    /// `[DEP_VERIFY(sender, payer), VERIFY sender EXECUTION, VERIFY payer PAYMENT, SENDER call]`.
    function sharedContext(bytes memory deps, uint256 senderTriple, uint256 payerTriple)
        internal
        pure
        returns (IFrameVm.FrameTx memory ctx)
    {
        ctx = verifyContext(SENDER, SCOPE_EXECUTION, SIG_HASH);
        ctx.frames = new IFrameVm.FrameTxFrame[](4);
        ctx.frames[0] = frame(MODE_DEP_VERIFY, 0, SENDER, deps);
        ctx.frames[1] = frame(
            MODE_VERIFY,
            uint8(SCOPE_EXECUTION),
            SENDER,
            abi.encodeCall(LeanSphincsAccount.validate, (0, senderTriple))
        );
        ctx.frames[2] = frame(
            MODE_VERIFY,
            uint8(SCOPE_PAYMENT),
            PAYER,
            abi.encodeCall(LeanSphincsAccount.validate, (0, payerTriple))
        );
        ctx.frames[3] = frame(MODE_SENDER, 0, address(0xCA11), "");
        ctx.maxFee = MAX_FEE;
    }

    function bothTriples() internal pure returns (bytes memory) {
        return
            abi.encodePacked(triple(LEANSPHINCS, 0, SENDER_KEY), triple(LEANSPHINCS, 0, PAYER_KEY));
    }

    function atSender(IFrameVm.FrameTx memory ctx) internal pure returns (IFrameVm.FrameTx memory) {
        ctx.frameIndex = 1;
        ctx.approvableScopes = SCOPE_EXECUTION;
        return ctx;
    }

    function atPayer(IFrameVm.FrameTx memory ctx) internal pure returns (IFrameVm.FrameTx memory) {
        ctx.frameIndex = 2;
        ctx.frames[1].status = 1; // The sender already approved execution.
        ctx.approvableScopes = SCOPE_PAYMENT;
        return ctx;
    }

    function test_bothPartiesApproveFromOneFrame() public {
        assertApprovesFrame(
            SENDER, atSender(sharedContext(bothTriples(), 0, 1)), "sender approves EXECUTION"
        );
        assertApprovesFrame(
            PAYER, atPayer(sharedContext(bothTriples(), 0, 1)), "payer approves PAYMENT"
        );
    }

    function test_partiesCannotBorrowEachOthersTriple() public {
        assertRefusesFrame(
            SENDER,
            atSender(sharedContext(bothTriples(), 1, 1)),
            "the sender must not approve with the payer's signature"
        );
        assertRefusesFrame(
            PAYER,
            atPayer(sharedContext(bothTriples(), 0, 0)),
            "the payer must not pay on the sender's signature"
        );
    }


    /// Declaring the same triple twice is legal: `dependencies(tx)` deduplicates
    /// it, while gas is charged per declaration. Either copy authorizes.
    function test_duplicateDeclarationEitherCopyApproves() public {
        bytes memory deps = abi.encodePacked(
            triple(LEANSPHINCS, 0, SENDER_KEY),
            triple(LEANSPHINCS, 0, SENDER_KEY),
            triple(LEANSPHINCS, 0, PAYER_KEY)
        );
        assertApprovesFrame(SENDER, atSender(sharedContext(deps, 0, 2)), "first copy");
        assertApprovesFrame(SENDER, atSender(sharedContext(deps, 1, 2)), "second copy");
        assertApprovesFrame(PAYER, atPayer(sharedContext(deps, 0, 2)), "payer after duplicates");
    }

    /// Triples may also be split across two dependency frames.
    function test_triplesSplitAcrossDependencyFrames() public {
        IFrameVm.FrameTx memory ctx = sharedContext(triple(LEANSPHINCS, 0, SENDER_KEY), 0, 0);
        IFrameVm.FrameTxFrame[] memory frames = new IFrameVm.FrameTxFrame[](5);
        frames[0] = ctx.frames[0];
        frames[1] = frame(MODE_DEP_VERIFY, 0, SENDER, triple(LEANSPHINCS, 0, PAYER_KEY));
        frames[2] = ctx.frames[1];
        frames[3] = ctx.frames[2];
        frames[4] = ctx.frames[3];
        frames[3].data = abi.encodeCall(LeanSphincsAccount.validate, (1, 0));
        ctx.frames = frames;

        ctx.frameIndex = 2;
        ctx.approvableScopes = SCOPE_EXECUTION;
        assertApprovesFrame(SENDER, ctx, "sender reads dependency frame 0");

        ctx.frameIndex = 3;
        ctx.frames[2].status = 1;
        ctx.approvableScopes = SCOPE_PAYMENT;
        assertApprovesFrame(PAYER, ctx, "payer reads dependency frame 1");
    }
}
