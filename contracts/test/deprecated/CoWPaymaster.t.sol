// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FrameTest, IFrameVm} from "../FrameTest.sol";
import {CoWPaymaster} from "../../src/deprecated/CoWPaymaster.sol";

/// Minimal ERC-20 for claim-path assertions. `transfer` returns true and moves
/// recorded balances; the frame fixtures themselves never execute it.
contract MockERC20 {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract CoWPaymasterTest is FrameTest {
    address private constant ACCOUNT = address(0xACC7);
    address private constant USER_TARGET = address(0x7043);
    bytes32 private constant SIG_HASH_A = bytes32(uint256(0xC0FFEE));
    bytes32 private constant SIG_HASH_B = bytes32(uint256(0xC0FFEE + 1));

    uint256 private constant MAX_COST = 1 ether;
    /// The order's flat per-transaction ETH cap.
    uint256 private constant COST_CAP = 1.5 ether;
    /// The flat bounty: tokens each sponsored transaction hands over.
    uint256 private constant BOUNTY = 2000e18;

    CoWPaymaster private paymaster;
    MockERC20 private token;
    address private maker = address(0xA13E);
    uint256 private orderId;

    function setUp() public {
        paymaster = CoWPaymaster(payable(deployAccountWithArgs("CoWPaymaster", "")));
        token = new MockERC20();
        vm.deal(maker, 10 ether);
        vm.prank(maker);
        orderId = paymaster.placeOrder{value: 2 ether}(address(token), BOUNTY, COST_CAP);
    }

    function _orderEthRemaining(uint256 id) private view returns (uint256 v) {
        (,, v,,,) = paymaster.orders(id);
    }

    function _orderTokenCollected(uint256 id) private view returns (uint256 v) {
        (,,,,, v) = paymaster.orders(id);
    }

    function _transferCall(address to, uint256 amount) private pure returns (bytes memory) {
        return abi.encodeWithSignature("transfer(address,uint256)", to, amount);
    }

    /// The canonical five-frame CoW fixture:
    ///   0 account VERIFY | 1 pay VERIFY | 2 bounty SENDER | 3 user_op SENDER | 4 settle DEFAULT
    function _cowContext(bytes32 sigHash) private view returns (IFrameVm.FrameTx memory ctx) {
        IFrameVm.FrameTxFrame[] memory frames = new IFrameVm.FrameTxFrame[](5);
        frames[0] = _frame(MODE_VERIFY, uint8(SCOPE_EXECUTION), ACCOUNT, abi.encodeWithSignature("validate(uint256)", 0));
        frames[1] = _frame(
            MODE_VERIFY,
            uint8(SCOPE_PAYMENT),
            address(paymaster),
            abi.encodeCall(CoWPaymaster.sponsorWithOrder, (orderId, 2))
        );
        frames[2] = _frame(MODE_SENDER, 0, address(token), _transferCall(address(paymaster), BOUNTY));
        frames[3] = _frame(MODE_SENDER, 0, USER_TARGET, abi.encodeWithSignature("doThing()"));
        frames[4] = _frame(MODE_DEFAULT, 0, address(paymaster), abi.encodeCall(CoWPaymaster.settle, (1)));

        ctx = IFrameVm.FrameTx({
            sender: ACCOUNT,
            nonce: 0,
            stateGasLeft: 0,
            sigHash: sigHash,
            maxPriorityFeePerGas: 0,
            maxFee: MAX_COST,
            gasPrice: 0,
            blobCount: 0,
            frameIndex: 1,
            frames: frames,
            signatures: new IFrameVm.FrameTxSignature[](0),
            trace: emptyTrace(),
            approvableScopes: SCOPE_PAYMENT
        });
    }

    function _frame(uint8 mode, uint8 flags, address target, bytes memory data)
        private
        pure
        returns (IFrameVm.FrameTxFrame memory)
    {
        return IFrameVm.FrameTxFrame({
            mode: mode,
            flags: flags,
            target: target,
            gasLimit: 300_000,
            stateGasLimit: 0,
            value: 0,
            data: data,
            status: 0,
            executionGasUsed: 0,
            stateGasUsed: 0
        });
    }

    /// Points `ctx` at the settle frame with the earlier frames completed.
    function _atSettleFrame(IFrameVm.FrameTx memory ctx) private pure {
        ctx.frameIndex = 4;
        ctx.frames[0].status = 1;
        ctx.frames[1].status = 1;
        ctx.frames[2].status = 1;
        ctx.frames[3].status = 1;
        ctx.approvableScopes = SCOPE_NONE;
    }

    function _settle(IFrameVm.FrameTx memory ctx) private returns (bool ok) {
        fvm.setFrameTx(ctx);
        (ok,) = address(paymaster).call(ctx.frames[4].data);
        fvm.clearFrameTx();
    }

    function _expectSettleRevert(IFrameVm.FrameTx memory ctx, bytes memory revertData) private {
        fvm.setFrameTx(ctx);
        (bool ok, bytes memory ret) = address(paymaster).call(ctx.frames[4].data);
        fvm.clearFrameTx();
        assertFalse(ok, "settle must revert");
        assertEq(ret, revertData, "settle revert reason");
    }

    // ------------------------------------------------------------------
    // Maker side
    // ------------------------------------------------------------------

    function test_placeOrder_recordsOrder() public view {
        (address maker_, address token_, uint256 eth, uint256 bounty, uint256 cap, uint256 collected) =
            paymaster.orders(orderId);
        assertEq(maker_, maker);
        assertEq(token_, address(token));
        assertEq(eth, 2 ether);
        assertEq(bounty, BOUNTY);
        assertEq(cap, COST_CAP);
        assertEq(collected, 0);
        assertEq(address(paymaster).balance, 2 ether, "deposit must pool in the paymaster");
    }

    function test_placeOrder_requiresDepositTokenAndBounty() public {
        vm.expectRevert(CoWPaymaster.NoDeposit.selector);
        paymaster.placeOrder(address(token), BOUNTY, COST_CAP);

        vm.expectRevert(CoWPaymaster.BadToken.selector);
        paymaster.placeOrder{value: 1}(address(0), BOUNTY, COST_CAP);

        vm.expectRevert(CoWPaymaster.NoBounty.selector);
        paymaster.placeOrder{value: 1}(address(token), 0, COST_CAP);
    }

    function test_cancelOrder_returnsEthToMakerOnly() public {
        vm.expectRevert(abi.encodeWithSelector(CoWPaymaster.NotMaker.selector, address(this)));
        paymaster.cancelOrder(orderId);

        uint256 before = maker.balance;
        vm.prank(maker);
        paymaster.cancelOrder(orderId);
        assertEq(maker.balance, before + 2 ether, "cancel must return the unspent ETH");
        assertEq(_orderEthRemaining(orderId), 0);

        vm.expectRevert(abi.encodeWithSelector(CoWPaymaster.UnknownOrder.selector, uint256(999)));
        paymaster.cancelOrder(999);
    }

    // ------------------------------------------------------------------
    // Pay frame (VERIFY)
    // ------------------------------------------------------------------

    function test_sponsor_approvesMatchingOrder() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);

        // Deny all scopes first: proves the success below reaches APPROVE.
        ctx.approvableScopes = SCOPE_NONE;
        assertRefusesFrame(address(paymaster), ctx, "pay frame must require its payment scope");

        ctx.approvableScopes = SCOPE_PAYMENT;
        assertApprovesFrame(address(paymaster), ctx, "pay frame must approve a covered, matched order");
    }

    function test_sponsor_refusesUnknownOrder() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        ctx.frames[1].data = abi.encodeCall(CoWPaymaster.sponsorWithOrder, (999, 2));
        assertRefusesFrame(address(paymaster), ctx, "unknown order must refuse");
    }

    function test_sponsor_refusesCostAboveOrderCap() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        // Within the order's remaining 2 ETH, above its 1.5 ETH per-tx cap.
        ctx.maxFee = 1.6 ether;
        assertRefusesFrame(address(paymaster), ctx, "max cost above the flat per-tx cap must refuse");
    }

    function test_sponsor_refusesWhenOrderCannotCoverMaxCost() public {
        // A cap large enough that only the deposit is the binding limit.
        vm.prank(maker);
        uint256 smallOrder = paymaster.placeOrder{value: 0.5 ether}(address(token), BOUNTY, 3 ether);
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        ctx.frames[1].data = abi.encodeCall(CoWPaymaster.sponsorWithOrder, (smallOrder, 2));
        assertRefusesFrame(address(paymaster), ctx, "max cost above the order's remaining ETH must refuse");
    }

    function test_sponsor_refusesWrongTokenFrame() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        ctx.frames[2].target = address(0xBAD);
        assertRefusesFrame(address(paymaster), ctx, "transfer of another token must refuse");
    }

    function test_sponsor_refusesNonSenderTransferFrame() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        ctx.frames[2].mode = MODE_DEFAULT;
        assertRefusesFrame(address(paymaster), ctx, "the bounty transfer must be a SENDER frame");
    }

    function test_sponsor_refusesWrongRecipient() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        ctx.frames[2].data = _transferCall(address(0xBEEF), BOUNTY);
        assertRefusesFrame(address(paymaster), ctx, "the bounty must pay this paymaster");
    }

    function test_sponsor_refusesInsufficientBounty() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        ctx.frames[2].data = _transferCall(address(paymaster), BOUNTY - 1);
        assertRefusesFrame(address(paymaster), ctx, "a bounty below the flat price must refuse");
    }

    // ------------------------------------------------------------------
    // Settle frame (DEFAULT)
    // ------------------------------------------------------------------

    function test_settle_debitsOrderAndCreditsTokens_thenClaims() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        _atSettleFrame(ctx);
        assertTrue(_settle(ctx), "settle must succeed for a completed, matched transaction");

        assertEq(_orderEthRemaining(orderId), 2 ether - MAX_COST, "max cost must be debited");
        assertEq(_orderTokenCollected(orderId), BOUNTY, "the bounty must credit the maker");
        assertTrue(paymaster.settledTx(SIG_HASH_A), "transaction must be marked settled");

        // Claim path: give the paymaster the tokens the fixture says arrived.
        token.mint(address(paymaster), BOUNTY);
        vm.expectRevert(abi.encodeWithSelector(CoWPaymaster.NotMaker.selector, address(this)));
        paymaster.claimTokens(orderId, address(this));
        vm.prank(maker);
        paymaster.claimTokens(orderId, maker);
        assertEq(token.balanceOf(maker), BOUNTY, "maker must receive the matched bounty");
        assertEq(_orderTokenCollected(orderId), 0);
    }

    function test_settle_isOncePerSigHash() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        _atSettleFrame(ctx);
        assertTrue(_settle(ctx));
        _expectSettleRevert(ctx, abi.encodeWithSelector(CoWPaymaster.AlreadySettled.selector, SIG_HASH_A));
    }

    function test_settle_revertsWhenOrderDrainedByEarlierSettlement() public {
        // Order holds 2 ether; the first settlement debits 1 ether, so a
        // second racing transaction with a 1.5 ether max cost (within the
        // per-tx cap) can no longer be covered.
        IFrameVm.FrameTx memory first = _cowContext(SIG_HASH_A);
        _atSettleFrame(first);
        assertTrue(_settle(first));

        IFrameVm.FrameTx memory second = _cowContext(SIG_HASH_B);
        second.maxFee = 1.5 ether;
        _atSettleFrame(second);
        fvm.setFrameTx(second);
        (bool ok,) = address(paymaster).call(second.frames[4].data);
        fvm.clearFrameTx();
        assertFalse(ok, "an order drained below max cost must not settle from pooled ETH");
    }

    function test_settle_revertsOnFailedTransferFrame() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        _atSettleFrame(ctx);
        ctx.frames[2].status = 0;
        _expectSettleRevert(ctx, abi.encodeWithSelector(CoWPaymaster.TransferFrameFailed.selector, uint256(2)));
    }

    function test_settle_revertsOnUnsuccessfulPayFrame() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        _atSettleFrame(ctx);
        ctx.frames[1].status = 0;
        _expectSettleRevert(ctx, abi.encodeWithSelector(CoWPaymaster.BadPayFrame.selector, uint256(1)));
    }

    function test_settle_revertsWhenPayFrameIsNotThisPaymasters() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        _atSettleFrame(ctx);
        // Point settle at the account's VERIFY frame instead of the pay frame.
        ctx.frames[4].data = abi.encodeCall(CoWPaymaster.settle, (0));
        _expectSettleRevert(ctx, abi.encodeWithSelector(CoWPaymaster.BadPayFrame.selector, uint256(0)));
    }

    function test_settle_revertsOnCurrentOrFutureFrame() public {
        IFrameVm.FrameTx memory ctx = _cowContext(SIG_HASH_A);
        _atSettleFrame(ctx);
        ctx.frames[4].data = abi.encodeCall(CoWPaymaster.settle, (4));
        _expectSettleRevert(ctx, abi.encodeWithSelector(CoWPaymaster.FrameNotCompleted.selector, uint256(4)));
    }
}
