// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {FrameTxLib} from "../frame/FrameTxLib.sol";

/// @title CoWPaymaster
/// @author taek <leekt216@gmail.com>
/// @notice An EIP-8141 coincidence-of-wants paymaster with flat-bounty
///         pricing: "get my transaction included and the tokens are yours."
///
/// Two sides of one want:
///   - A **maker** deposits ETH with `placeOrder(token, minTokensPerTx,
///     maxCostPerTx)`: "I will fund gas for transactions costing me at most
///     `maxCostPerTx` ETH each, as long as each one hands me at least
///     `minTokensPerTx` of `token`."
///   - A **sender** offers a flat token bounty for inclusion:
///
///       only_verify (account)                        VERIFY, EXECUTION
///       pay         (this,  sponsorWithOrder(...))   VERIFY, PAYMENT
///       transfer    (token, transfer(this, bounty))  SENDER
///       user_op     (...)                            SENDER
///       post_op     (this,  settle(payFrameIndex))   DEFAULT
///
/// There is no exchange rate and no refund accounting: the price of one
/// sponsorship is one bounty. The maker's spread is `minTokensPerTx` against
/// whatever the transaction really costs, bounded per transaction by
/// `maxCostPerTx` -- the protocol's payer_refund simply flows back into this
/// contract's pooled balance and widens that spread.
///
/// The pay frame proves, read-only, that the order accepts this transaction
/// (max cost within the order's per-transaction cap and remaining ETH, bounty
/// frame present), then calls APPROVE(APPROVE_PAYMENT) -- the protocol escrows
/// max_cost from this contract's pooled ETH. The post_op frame runs after
/// execution with state writes allowed: it confirms the bounty transfer frame
/// actually succeeded, debits the maker's ETH, and credits the bounty.
///
/// Mempool caveats: `sponsorWithOrder` reads this contract's own storage (the
/// order book), which the EIP-8141 public-mempool trace rules reject in a
/// validation prefix ("reads storage outside tx.sender"), and this contract is
/// not the canonical paymaster. It is therefore a private-relay / local-pool
/// paymaster by construction -- which is also where a CoW solver that quotes
/// and routes orders would sit.
contract CoWPaymaster {
    struct Order {
        /// Order owner; receives collected tokens and cancelled ETH.
        address maker;
        /// ERC-20 the maker wants.
        address token;
        /// ETH still available to spend on gas sponsorship, in wei.
        uint256 ethRemaining;
        /// Flat bounty: tokens (base units) each sponsored transaction must
        /// transfer here.
        uint256 minTokensPerTx;
        /// Refuse any single transaction whose max cost exceeds this, in wei.
        uint256 maxCostPerTx;
        /// Tokens received and not yet claimed by the maker.
        uint256 tokenCollected;
    }

    /// @notice ENTRY_POINT sentinel caller of DEFAULT / VERIFY frames.
    address internal constant ENTRY_POINT = address(0xaa);
    /// abi-encoded ERC-20 `transfer(address,uint256)` calldata length.
    uint256 internal constant TRANSFER_CALLDATA_LENGTH = 68;

    uint256 public nextOrderId;
    mapping(uint256 => Order) public orders;
    /// @notice One settlement per frame transaction. Keyed by the canonical
    ///         signature hash: transient storage cannot carry this flag, since
    ///         TSTORE/TLOAD are discarded between frames.
    mapping(bytes32 => bool) public settledTx;

    event OrderPlaced(
        uint256 indexed orderId,
        address indexed maker,
        address token,
        uint256 ethAmount,
        uint256 minTokensPerTx,
        uint256 maxCostPerTx
    );
    event OrderCancelled(uint256 indexed orderId, uint256 ethReturned);
    event TokensClaimed(uint256 indexed orderId, address to, uint256 amount);
    event Settled(uint256 indexed orderId, bytes32 indexed sigHash, uint256 ethCost, uint256 tokenAmount);

    error NoDeposit();
    error BadToken();
    error NoBounty();
    error UnknownOrder(uint256 orderId);
    error NotMaker(address caller);
    /// @dev Order's remaining ETH cannot cover this transaction's max cost.
    error OrderTooSmall(uint256 ethRemaining, uint256 maxCost);
    /// @dev Max cost above the order's flat per-transaction cap.
    error CostAboveOrderCap(uint256 maxCost, uint256 maxCostPerTx);
    /// @dev The referenced frame is not a SENDER-mode call of the order's token.
    error BadTransferFrame(uint256 frameIndex);
    /// @dev The token transfer does not pay this contract.
    error WrongRecipient(address to);
    /// @dev Bounty below the order's flat price.
    error InsufficientBounty(uint256 amount, uint256 minTokensPerTx);
    /// @dev The referenced frame is not this paymaster's successful pay frame.
    error BadPayFrame(uint256 frameIndex);
    /// @dev Frames must already have completed to have a readable status.
    error FrameNotCompleted(uint256 frameIndex);
    /// @dev The bounty transfer frame did not succeed, so no tokens arrived.
    error TransferFrameFailed(uint256 frameIndex);
    /// @dev This frame transaction has already been settled.
    error AlreadySettled(bytes32 sigHash);
    error EthTransferFailed();
    error TokenTransferFailed();

    // ------------------------------------------------------------------
    // Maker side
    // ------------------------------------------------------------------

    /// @notice Deposit ETH wanting `minTokensPerTx` of `token` for each
    ///         sponsored transaction costing at most `maxCostPerTx`.
    function placeOrder(address token, uint256 minTokensPerTx, uint256 maxCostPerTx)
        external
        payable
        returns (uint256 orderId)
    {
        if (msg.value == 0) revert NoDeposit();
        if (token == address(0)) revert BadToken();
        if (minTokensPerTx == 0) revert NoBounty();
        orderId = nextOrderId++;
        orders[orderId] = Order({
            maker: msg.sender,
            token: token,
            ethRemaining: msg.value,
            minTokensPerTx: minTokensPerTx,
            maxCostPerTx: maxCostPerTx,
            tokenCollected: 0
        });
        emit OrderPlaced(orderId, msg.sender, token, msg.value, minTokensPerTx, maxCostPerTx);
    }

    /// @notice Withdraw the order's unspent ETH. Collected tokens stay
    ///         claimable via `claimTokens`.
    function cancelOrder(uint256 orderId) external {
        Order storage order = _makerOrder(orderId);
        uint256 amount = order.ethRemaining;
        order.ethRemaining = 0;
        emit OrderCancelled(orderId, amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
    }

    /// @notice Claim the tokens this order has acquired.
    function claimTokens(uint256 orderId, address to) external {
        Order storage order = _makerOrder(orderId);
        uint256 amount = order.tokenCollected;
        order.tokenCollected = 0;
        emit TokensClaimed(orderId, to, amount);
        (bool ok, bytes memory ret) =
            order.token.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TokenTransferFailed();
    }

    // ------------------------------------------------------------------
    // Pay frame (VERIFY, flags = APPROVE_PAYMENT)
    // ------------------------------------------------------------------

    /// @notice Body of the `pay` frame: match this transaction against a
    ///         maker order and approve payment.
    /// @param orderId order funding this transaction's gas.
    /// @param transferFrameIndex index of the SENDER frame that transfers the
    ///        bounty to this contract. Both parameters arrive as frame data,
    ///        which the canonical signature hash commits to.
    /// @dev NOT `view`: APPROVE mutates the transaction-scoped approval
    ///      context. Everything before it is read-only, as a VERIFY frame runs
    ///      under STATICCALL and its revert invalidates the whole transaction.
    function sponsorWithOrder(uint256 orderId, uint256 transferFrameIndex) external {
        Order storage order = orders[orderId];
        if (order.maker == address(0)) revert UnknownOrder(orderId);

        // `max_fee` bounds the `max_cost` APPROVE PAYMENT collects.
        uint256 maxCost = FrameTxLib.maxFee();
        if (maxCost > order.maxCostPerTx) revert CostAboveOrderCap(maxCost, order.maxCostPerTx);
        if (order.ethRemaining < maxCost) revert OrderTooSmall(order.ethRemaining, maxCost);

        // The bounty must come from the sender's own authority, so require
        // SENDER mode: its caller is tx.sender, never ENTRY_POINT.
        _checkBountyFrame(order, transferFrameIndex);

        // ponytail: no order reservation is possible here -- VERIFY is a
        // STATICCALL. Two concurrent transactions can both pass against one
        // order; the loser's settle() reverts and its tokens stay unallocated
        // in this contract. Acceptable at MAX_PENDING_TXS_USING_NON_CANONICAL
        // _PAYMASTER = 1; a quoting solver enforces exclusivity off-chain.
        FrameTxLib.approve(FrameTxLib.SCOPE_PAYMENT);
    }

    // ------------------------------------------------------------------
    // post_op frame (DEFAULT)
    // ------------------------------------------------------------------

    /// @notice Body of the `post_op` frame: record the match. Debits the
    ///         maker's ETH by this transaction's max cost and credits the
    ///         bounty received in the transfer frame.
    /// @param payFrameIndex index of this contract's own successful pay frame.
    ///        `orderId` and `transferFrameIndex` are NOT taken as arguments:
    ///        they are re-decoded from that pay frame's calldata, so the order
    ///        settled is exactly the order verified.
    /// @dev Callable by anyone inside the frame transaction (every FrameTxLib
    ///      read halts outside one). The guards make it parameter-bound and
    ///      idempotent: the pay frame must be this contract's successful
    ///      PAYMENT-scoped VERIFY frame, and each canonical signature hash
    ///      settles once.
    function settle(uint256 payFrameIndex) external {
        uint256 currentIndex = FrameTxLib.currentFrameIndex();

        // Statuses are only readable for completed frames; FRAMEPARAM halts
        // (not reverts) on the current or a future frame, so gate explicitly.
        if (payFrameIndex >= currentIndex) revert FrameNotCompleted(payFrameIndex);
        if (
            FrameTxLib.frameMode(payFrameIndex) != FrameTxLib.MODE_VERIFY
                || FrameTxLib.frameTarget(payFrameIndex) != address(this)
                || FrameTxLib.frameAllowedScope(payFrameIndex) & FrameTxLib.SCOPE_PAYMENT == 0
                || FrameTxLib.frameStatus(payFrameIndex) != FrameTxLib.STATUS_SUCCESS
                || bytes4(FrameTxLib.frameDataLoad(payFrameIndex, 0)) != this.sponsorWithOrder.selector
        ) revert BadPayFrame(payFrameIndex);

        (uint256 orderId, uint256 transferFrameIndex) =
            abi.decode(FrameTxLib.frameDataSlice(payFrameIndex, 4, 64), (uint256, uint256));

        if (transferFrameIndex >= currentIndex) revert FrameNotCompleted(transferFrameIndex);
        if (FrameTxLib.frameStatus(transferFrameIndex) != FrameTxLib.STATUS_SUCCESS) {
            revert TransferFrameFailed(transferFrameIndex);
        }

        Order storage order = orders[orderId];
        uint256 amount = _checkBountyFrame(order, transferFrameIndex);

        bytes32 sigHash = FrameTxLib.sigHash();
        if (settledTx[sigHash]) revert AlreadySettled(sigHash);
        settledTx[sigHash] = true;

        // Flat-bounty accounting: debit the whole max cost, credit the whole
        // bounty. The payer_refund flows back into the pooled balance and is
        // simply part of the maker's spread -- deliberately not attributed.
        // Checked subtraction: if a concurrent settlement drained the order
        // below this transaction's cost, refuse rather than spend another
        // maker's pooled ETH.
        // ponytail: debits `max_fee`, an upper bound on `max_cost` (the
        // protocol no longer exposes `max_cost`); the excess is spread.
        order.ethRemaining -= FrameTxLib.maxFee();
        order.tokenCollected += amount;
        emit Settled(orderId, sigHash, FrameTxLib.maxFee(), amount);
    }

    /// @notice APPROVE(APPROVE_PAYMENT) reverts if this contract does not hold
    ///         the full max cost, so the pooled order ETH lives here.
    receive() external payable {}

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    function _makerOrder(uint256 orderId) internal view returns (Order storage order) {
        order = orders[orderId];
        if (order.maker == address(0)) revert UnknownOrder(orderId);
        if (order.maker != msg.sender) revert NotMaker(msg.sender);
    }

    /// @dev Read-only frame introspection shared by verify and settle: the
    ///      frame at `frameIndex` must be a SENDER-mode ERC-20 transfer of the
    ///      order's token paying this contract at least the order's flat
    ///      bounty. Returns the token amount.
    function _checkBountyFrame(Order storage order, uint256 frameIndex)
        internal
        view
        returns (uint256 amount)
    {
        if (
            FrameTxLib.frameMode(frameIndex) != FrameTxLib.MODE_SENDER
                || FrameTxLib.frameTarget(frameIndex) != order.token
                || FrameTxLib.frameDataLength(frameIndex) != TRANSFER_CALLDATA_LENGTH
                || bytes4(FrameTxLib.frameDataLoad(frameIndex, 0)) != bytes4(keccak256("transfer(address,uint256)"))
        ) revert BadTransferFrame(frameIndex);

        address to = address(uint160(uint256(FrameTxLib.frameDataLoad(frameIndex, 4))));
        if (to != address(this)) revert WrongRecipient(to);

        amount = uint256(FrameTxLib.frameDataLoad(frameIndex, 36));
        if (amount < order.minTokensPerTx) revert InsufficientBounty(amount, order.minTokensPerTx);
    }
}
