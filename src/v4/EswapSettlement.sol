// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EswapRouter} from "./EswapRouter.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "./types/PoolId.sol";
import {Currency} from "./types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {NativeTokens} from "./libraries/NativeTokens.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @dev Minimal read-only view of the hook's solver registry. A non-zero answer
///      proves the position is still OPEN: the entry is written at open and
///      deleted when the position is settled.
interface IEswapPositionState {
    function positionSolver(bytes32 poolId, address trader) external view returns (address);
    function positionEpoch(bytes32 poolId, address trader) external view returns (uint256);
    function latestPositionId(PoolId poolId, address trader) external view returns (uint256);
    function positionSolver(uint256 positionId) external view returns (address);
}

/**
 * @title EswapSettlement
 * @notice ERC-7683 destination settlement contract for cross-chain leveraged position opens.
 *         Fills on the DESTINATION chain: the filler bridges margin+borrow tokens to
 *         this contract, which then opens a leveraged position via the EswapRouter.
 *
* @dev ERC-7683 flow:
 *        Origin chain:  User signs CrossChainOrder ??' resolver translates for solvers
 *        Bridge:        Filler bridges margin+borrow tokens to destination chain
 *        Destination:   Filler calls settlement.fill() ??' pulls tokens, opens position
 *
 *      [FIX H-4] Positions are credited DIRECTLY to the order recipient (the
 *      swapper recovered from hookData), NOT to this settlement. The settlement
 *      acts only as the filler-side solver + margin funder for the router's
 *      solver-funded multi-pool open; the recipient owns the position claim from
 *      the first block. The recipient closes it exactly like any other position
 *      via EswapRouter.closePosition(...) ??" the router's C-1 rule demands the
 *      trader be the direct caller ??" and the hook pays close proceeds straight
 *      to the recipient's wallet.
 *
 *      IDestinationSettler interface (ERC-7683):
 *        fill(bytes32 orderId, bytes calldata originData, bytes calldata fillerData)
 */
contract EswapSettlement is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    EswapRouter public immutable router;

    error ZeroAddress();
    error OrderAlreadyFilled();
    error CloseFailed();
    error InvalidNotional();
    error InvalidLeverage();

    event PositionFilled(
        bytes32 indexed orderId, address indexed recipient, address indexed tokenIn, uint256 marginAmount
    );

    /// @notice Emitted when a filler recovers the borrow leg a closed position
    ///         returned to this settlement.
    event RepaymentClaimed(
        bytes32 indexed orderId, address indexed filler, address indexed token, uint256 amount
    );

    error NotFiller();
    error NothingToClaim();
    error PositionStillOpen();
    error FeeTooHigh();
    error FeeTransferFailed();

    /// @notice Settlement-rail service fee (bps of margin) charged to the filler
    ///         in the input/margin token. Default 0; owner-capped at 100 bps.
    uint256 public protocolFeeBps;
    /// @notice Recipient of settlement-rail fees.
    address public feeRecipient;

    event ProtocolFeeBpsSet(uint256 bps);
    event FeeRecipientSet(address indexed recipient);
    event RailFeeCharged(bytes32 indexed orderId, address indexed filler, address indexed token, uint256 amount);
    // [AUDIT S12-02] A claim cannot be priced until a full sweep has proven the
    // closed-order denominator covers every receipt currently held.
    error SyncRequired();

    // M-3: orderId replay protection
    mapping(bytes32 => bool) public filledOrders;

    // H-4: orderId ??' credited recipient (on-chain lookup after a bridge fill)
    mapping(bytes32 => address) public filledRecipient;

    // [AUDIT CRIT-ACT-02] The filler that bridged the notional is the economic
    // owner of the BORROW leg: it is registered as the position's solver, so a
    // close returns `principal + yield` to THIS contract. Without a per-order
    // ledger that money was unattributable and only the owner could move it via
    // `rescueToken`. Record who funded each order, in which token, and how much
    // principal they are owed, so any filler can pull its own repayment.
    //
    // [AUDIT NEW-CRIT-01] Paying purely out of `balanceOf(this)` let a filler
    // claim BEFORE its own position closed, spending another filler's repayment
    // (which is already sitting here after THAT position closed). Repayment is
    // therefore gated on the position actually being closed, which requires
    // remembering where it lives.
    mapping(bytes32 => address) public orderFiller;
    mapping(bytes32 => address) public fillerToken;
    mapping(bytes32 => uint256) public fillerPrincipal;
    mapping(bytes32 => address) public orderHook;
    mapping(bytes32 => bytes32) public orderPoolId;
    mapping(bytes32 => address) public orderRecipient;
    // [LIVENESS] The hook's position epoch for (pool, recipient) right after this
    // order opened. A later epoch means the order's position has since closed.
    mapping(bytes32 => uint256) public orderEpoch;
    // Exact positionId created for this order (immune to same-pool reopen overwrite).
    mapping(bytes32 => uint256) public orderPositionId;

    // [AUDIT F-04] Aggregate LIFETIME principal owed per repayment token.
    // `_settle` pays the settlement as a single `positionSolver`, so every
    // order's borrow-leg repayment lands in ONE balance with no per-order
    // attribution. Claims are capped pro-rata: `principal * receipts /
    // closedPrincipal`. `totalPrincipalOwed` is decremented as claims are paid
    // so `rescueToken` can never sweep a filler's unpaid principal.
    mapping(address => uint256) public totalPrincipalOwed;
    // [AUDIT NF-02 follow-up] Per-token list of order ids, used to compute the
    // claimable (closed-but-unclaimed) owed denominator. Open orders are
    // excluded from the denominator so they cannot dilute a closed order's
    // payout. Orders that never bridged principal (principal == 0) are skipped.
    mapping(address => bytes32[]) public orderIdsByToken;
    // [AUDIT WH-01] Lifetime receipts already distributed per token, and per
    // order. Entitlement is a share of RECEIPTS (`balance + totalRepaid`), not
    // of the current balance, which makes the split independent of the order in
    // which fillers claim: every order of a token is always dividing the same
    // pot. `fillerPrincipal` keeps the ORIGINAL principal; the paid part is
    // tracked here so an unpaid remainder survives a partial claim.
    mapping(address => uint256) public totalRepaid;
    mapping(bytes32 => uint256) public fillerClaimed;

    // [AUDIT S9-H03 / S12-01 / S12-02] Closed-order denominator + resume-safe
    // sweep.
    //
    // `closedOutstandingOwed` is the MONOTONIC lifetime principal of every order
    // observed as closed. It is only ever increased (when an order is first
    // counted) and NEVER reduced by a payout. Decrementing it on every claim
    // while `receipts` stayed invariant was the S12-01 ratchet: a filler could
    // re-claim and its entitlement `principal * receipts / shrinkingDenominator`
    // grew on each call until it had drained the whole pot.
    //
    // `repayScanCursor` WRAPS (S12-02): an order that is still open when first
    // scanned is revisited on later passes instead of being skipped forever.
    // `sweepReady` is set only when a full pass completed with no receipt
    // arriving mid-pass, which proves the denominator already includes every
    // order whose repayment is in the contract. `claimRepayment` refuses to
    // price a claim until that holds, so an unscanned closed order can never be
    // diluted out of its share.
    mapping(address => uint256) public repayScanCursor;
    mapping(address => uint256) public closedOutstandingOwed;
    mapping(bytes32 => bool) public countedClosed;
    mapping(address => bool) public sweepReady;
    mapping(address => uint256) public lastSweptReceipts;
    mapping(address => uint256) private _passStartReceipts;
    uint256 private constant SWEEP_CHUNK = 250;

    event ClosedOrdersSynced(address indexed token, uint256 from, uint256 to, uint256 addedOutstanding);

    error RescueExceedsSurplus(uint256 requested, uint256 surplus);

    constructor(EswapRouter _router) Ownable(msg.sender) {
        router = _router;
        feeRecipient = msg.sender;
    }

    function setProtocolFeeBps(uint256 bps) external onlyOwner {
        if (bps > 100) revert FeeTooHigh();
        protocolFeeBps = bps;
        emit ProtocolFeeBpsSet(bps);
    }

    function setFeeRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        feeRecipient = recipient;
        emit FeeRecipientSet(recipient);
    }

// ?"??"??"? Admin ?"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"?

    // ?"??"??"? ERC-7683 Destination Settler ?"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"?

/**
     * @notice Fill a cross-chain order on the destination chain.
     * @param orderId   Unique order identifier from the origin chain event.
     * @param originData  ABI-encoded SwapParams from the origin chain order:
     *                    (PoolKey key, PoolKey standardPoolKey, bool zeroForOne,
     *                     int256 amountSpecified, uint8 leverage, address solver,
     *                     bytes hookData, uint256 minAmountOut).
     *                    The solver address in originData is overwritten with address(this).
     */
    function fill(
        bytes32 orderId,
        bytes calldata originData,
        bytes calldata /* fillerData */
    )
        external
        payable
        nonReentrant
    {
        // M-3 FIX: Prevent duplicate fills
        if (filledOrders[orderId]) revert OrderAlreadyFilled();
        filledOrders[orderId] = true;

        (
            PoolKey memory key,
            PoolKey memory standardPoolKey,
            bool zeroForOne,
            int256 amountSpecified,
            uint8 leverage,,
            bytes memory hookData,
            // [FIX H-3] Origin orders now carry an explicit output floor
            // (appended after hookData). It is forwarded into the router's
            // SwapParams and enforced inside the swap callback
            // (SwapOutputBelowMinimum), so a sandwiched fill reverts instead of
            // opening the position at a manipulated price.
            uint256 minAmountOut
        ) = abi.decode(originData, (PoolKey, PoolKey, bool, int256, uint8, address, bytes, uint256));

        (,, address recipient) = abi.decode(hookData, (bool, uint8, address));
        // [FIX H-4] Never open a position under the zero address.
        // [AUDIT S12-12] Also reject `recipient == address(this)` (which would
        // permanently trap the position inside the settlement contract) and
        // enforce the protocol leverage bounds (1..20) before `leverage - 1` or
        // `notional` approval math can run.
        if (recipient == address(0) || recipient == address(this)) revert ZeroAddress();
        if (leverage == 0 || leverage > 20) revert InvalidLeverage();

        uint256 marginAmount = uint256(amountSpecified < 0 ? -amountSpecified : amountSpecified);
        uint256 borrowAmount = marginAmount * uint256(leverage - 1);
        uint256 notional = marginAmount + borrowAmount;
        Currency inputCurrency = zeroForOne ? key.currency0 : key.currency1;
        address inputToken = Currency.unwrap(inputCurrency);

        // [AUDIT MED-05] A native-ETH order leg must not hit the ERC-20 pull
        // path (SafeERC20 on address(0x0) always reverts, bricking bridge fills
        // for native pairs). Native cannot be transferFrom'd, so the filler
        // funds it via msg.value exactly equal to the notional; ERC-20 legs
        // keep the transferFrom pull.
        bool native = NativeTokens.isNative(inputCurrency);
        uint256 railFee = (marginAmount * protocolFeeBps) / 10_000;
        if (native) {
            if (msg.value != notional + railFee) revert InvalidNotional();
        } else {
            IERC20(inputToken).safeTransferFrom(msg.sender, address(this), notional);
            IERC20(inputToken).forceApprove(address(router), notional);
        }

        EswapRouter.SwapParams memory params = EswapRouter.SwapParams({
            key: key,
            standardPoolKey: standardPoolKey,
            zeroForOne: zeroForOne,
            // [AUDIT S10-C03/S9-M05] Router expects exact-input (negative) amountSpecified.
            amountSpecified: -int256(marginAmount),
            leverage: leverage,
            solver: address(this),
            hookData: abi.encode(true, leverage, recipient),
            deadline: block.timestamp + router.DEFAULT_DEADLINE_SLACK(),
            minAmountOut: minAmountOut
        });

        // [FIX H-4] Solver-funded multi-pool open: the position is credited to
        // `recipient` while BOTH legs (margin + borrow) are pulled from this
        // settlement, which already holds the filler-bridged notional. The
        // recipient never has to approve the router.
        // Fund the borrow leg through this settlement's own borrow escrow (ERC-20)
        // or native borrow escrow (native), so the router's solver-authorization
        // check passes and the borrow is drawn from capital the filler bridged.
        // The margin leg follows: ERC-20 margin is pulled from this contract's
        // approval (notional - borrow), native margin is forwarded as msg.value.
        if (native) {
            if (borrowAmount > 0) router.depositNativeBorrow{value: borrowAmount}(address(this));
            router.swapMultiPoolForSolverFunded{value: marginAmount}(params, recipient, address(this));
        } else {
            if (borrowAmount > 0) router.depositBorrowEscrow(inputToken, borrowAmount);
            router.swapMultiPoolForSolverFunded(params, recipient, address(this));
        }

        // The router consumed `marginAmount` of the `notional` approval; the
        // borrow leg went in through the escrow above. Clear the residual so no
        // standing allowance to the router survives the fill.
        if (!native) IERC20(inputToken).forceApprove(address(router), 0);

        // Settlement-rail fee: charged to the filler in the input/margin token.
        // ERC-20: pulled straight to the fee recipient. Native: the fee is
        // included in msg.value above and forwarded after the router consumed
        // exactly `notional`.
        if (railFee > 0) {
            if (native) {
                (bool feeOk,) = feeRecipient.call{value: railFee}("");
                if (!feeOk) revert FeeTransferFailed();
            } else {
                IERC20(inputToken).safeTransferFrom(msg.sender, feeRecipient, railFee);
            }
            emit RailFeeCharged(orderId, msg.sender, inputToken, railFee);
        }

        filledRecipient[orderId] = recipient;
        orderFiller[orderId] = msg.sender;
        fillerToken[orderId] = inputToken;
        fillerPrincipal[orderId] = borrowAmount;
        orderHook[orderId] = address(key.hooks);
        orderPoolId[orderId] = PoolId.unwrap(key.toId());
        orderRecipient[orderId] = recipient;
        uint256 pid = IEswapPositionState(address(key.hooks)).latestPositionId(key.toId(), recipient);
        orderPositionId[orderId] = pid;
        orderEpoch[orderId] = pid;
        // [AUDIT F-04] Track the aggregate claimable principal for this token so
        // claims can be proportionally capped against what has actually arrived.
        totalPrincipalOwed[inputToken] += borrowAmount;
        orderIdsByToken[inputToken].push(orderId);
        emit PositionFilled(orderId, recipient, inputToken, marginAmount);
    }

    /// @notice Permissionless bounded scan that marks closed orders and adds
    ///         their principal to the monotonic `closedOutstandingOwed[token]`.
    /// @dev [AUDIT S9-H03/S10-H05/S12-02] The cursor WRAPS: a bounded pass that
    ///      ends before the last index resumes there on the next call, and once
    ///      the end is reached it restarts at zero, so no order is ever skipped
    ///      permanently. A pass only marks the denominator "ready" when no
    ///      receipt arrived while it was running (otherwise a position may have
    ///      closed after its slot was scanned and another pass is required).
    ///      Fully-settled/zero-principal entries are swap-popped to bound
    ///      storage without changing the lifetime denominator.
    function syncClosedOrders(address token, uint256 maxScan) public returns (uint256 scanned, uint256 added) {
        bytes32[] storage ids = orderIdsByToken[token];
        if (ids.length == 0) {
            sweepReady[token] = true;
            lastSweptReceipts[token] = _receipts(token);
            emit ClosedOrdersSynced(token, 0, 0, 0);
            return (0, 0);
        }
        if (maxScan == 0) maxScan = 1;

        uint256 i = repayScanCursor[token];
        if (i >= ids.length) i = 0;
        if (i == 0) _passStartReceipts[token] = _receipts(token);
        uint256 start = i;

        uint256 processed;
        while (i < ids.length && processed < maxScan) {
            bytes32 oid = ids[i];
            uint256 p = fillerPrincipal[oid];
            uint256 paid = fillerClaimed[oid];
            // [S10-H05] Swap-pop fully settled / zero-principal entries. The
            // slot now holds the former tail element, so do NOT advance `i`:
            // that element has not been examined in this pass yet.
            if (p == 0 || paid >= p) {
                if (countedClosed[oid]) delete countedClosed[oid];
                uint256 last = ids.length - 1;
                if (i != last) ids[i] = ids[last];
                ids.pop();
                processed++;
                if (i >= ids.length && ids.length > 0) i = 0;
                continue;
            }
            if (!countedClosed[oid] && !_positionStillOpen(oid)) {
                countedClosed[oid] = true;
                // Monotonic LIFETIME principal (S12-01): never reduced later.
                closedOutstandingOwed[token] += p;
                added += p;
            }
            i++;
            processed++;
        }

        if (i >= ids.length) {
            // Full pass completed. Only "ready" if the receipt set did not move
            // while we were scanning; otherwise an order may have closed after
            // its slot and needs another pass.
            repayScanCursor[token] = 0;
            uint256 nowReceipts = _receipts(token);
            if (nowReceipts == _passStartReceipts[token]) {
                sweepReady[token] = true;
                lastSweptReceipts[token] = nowReceipts;
            } else {
                sweepReady[token] = false;
            }
        } else {
            repayScanCursor[token] = i;
            sweepReady[token] = false;
        }
        emit ClosedOrdersSynced(token, start, repayScanCursor[token], added);
        scanned = processed;
    }

    /// @dev Receipts this settlement has ever taken in for `token`: what is still
    ///      here plus everything already paid out. Invariant across claim order.
    function _receipts(address token) internal view returns (uint256) {
        return NativeTokens.balanceOf(Currency.wrap(token), address(this)) + totalRepaid[token];
    }

    /// @dev Block a claim until the denominator provably covers every receipt
    ///      currently held. Runs one bounded sweep chunk itself; if the list is
    ///      larger than one chunk the caller must drive `syncClosedOrders`
    ///      externally (the revert would otherwise roll the progress back).
    function _ensureSweep(address token) internal {
        if (sweepReady[token] && _receipts(token) == lastSweptReceipts[token]) return;
        syncClosedOrders(token, SWEEP_CHUNK);
        if (!sweepReady[token] || _receipts(token) != lastSweptReceipts[token]) revert SyncRequired();
    }

    /**
     * @notice Claim the borrow-leg principal that a closed position returned to
     *         this settlement.
     * @dev The filler fronts `notional` and is the position's `positionSolver`,
     *      so `close`/`liquidation` pays `borrowAmount + yield` back here. This
     *      lets the FILLER (not just the owner) recover its principal without
     *      touching any other order's funds.
     *
     *      [AUDIT NEW-CRIT-01] The position MUST be closed before anything is
     *      paid out. Previously the only check was this contract's aggregate
     *      balance, so a filler whose position was still open could claim the
     *      repayment that ANOTHER filler's already-closed position had parked
     *      here, leaving the honest filler with nothing. The hook's
     *      `positionSolver[poolId][recipient]` entry is set at open and deleted
     *      at settlement, so a non-zero value proves the position is live.
     *
     *      The payout is capped PRO-RATA, not at the aggregate balance: with an
     *      uncovered liquidation shortfall the settlement holds less than it
     *      owes. Each order is entitled to `principal * receipts / closedOwed`
     *      where `receipts` is everything this token has ever repaid here (the
     *      current balance plus what was already paid out), and `closedOwed` is
     *      the MONOTONIC lifetime principal of every order observed as closed.
     *      Because the denominator never shrinks, repeated claims converge to a
     *      fixed per-order entitlement instead of ratcheting up, and the split is
     *      independent of the order in which fillers claim. [AUDIT F-04 /
     *      WH-01 / S12-01]
     */
    function claimRepayment(bytes32 orderId) external nonReentrant returns (uint256 amount) {
        address filler = orderFiller[orderId];
        if (filler == address(0) || msg.sender != filler) revert NotFiller();
        uint256 principal = fillerPrincipal[orderId];
        if (principal == 0) revert NothingToClaim();
        uint256 paid = fillerClaimed[orderId];
        if (paid >= principal) revert NothingToClaim();
        if (_positionStillOpen(orderId)) revert PositionStillOpen();

        address token = fillerToken[orderId];

        // [AUDIT S12-01/S12-02] Price the claim only against a denominator that
        // provably includes every closed order whose repayment is already here.
        // A bounded, wrapping sweep does this; large lists must be driven via the
        // permissionless `syncClosedOrders` first.
        _ensureSweep(token);
        // Defensive: the order passed the closure gate above, so it belongs in the
        // denominator. Counting it can only INCREASE the denominator and thus
        // lower this claim, never over-pay it.
        if (!countedClosed[orderId]) {
            countedClosed[orderId] = true;
            closedOutstandingOwed[token] += principal;
        }

        uint256 closedOwed = closedOutstandingOwed[token];
        if (closedOwed == 0) revert NothingToClaim();

        uint256 available = NativeTokens.balanceOf(Currency.wrap(token), address(this));
        if (available == 0) revert NothingToClaim();

        // [AUDIT WH-01] Entitlement = principal's share of the RECEIPTS the
        // settlement has ever taken in for this token (what is still here plus
        // what was already paid out), minus what this order already received.
        // The denominator is MONOTONIC (S12-01), so repeated claims converge to
        // a fixed per-order entitlement instead of ratcheting upward.
        uint256 receipts = available + totalRepaid[token];
        uint256 entitlement = FullMath.mulDiv(principal, receipts, closedOwed);
        if (entitlement > principal) entitlement = principal;
        amount = entitlement > paid ? entitlement - paid : 0;
        // [AUDIT N-04] NO dust minimum. The old `if (amount == 0 && paid == 0)
        // amount = 1;` let a filler whose pro-rata share rounded to zero siphon
        // one unit per order from the shared pot, diluting honest fillers (and
        // making dust orders profitable to spam). A zero share simply means the
        // order's claim is dust; it stays claimable if more receipts arrive.
        if (amount > available) amount = available;
        if (amount == 0) revert NothingToClaim();

        // Effects FIRST (CEI), then interactions.
        fillerClaimed[orderId] = paid + amount;
        totalRepaid[token] += amount;
        // [AUDIT S12-01] Do NOT decrement `closedOutstandingOwed`: it is the
        // lifetime closed principal and must stay monotonic. Only the unpaid
        // principal (used to bound owner rescue) is reduced here.
        totalPrincipalOwed[token] = totalPrincipalOwed[token] > amount ? totalPrincipalOwed[token] - amount : 0;
        emit RepaymentClaimed(orderId, filler, token, amount);

        // Interactions LAST.
        if (token == address(0)) {
            NativeTokens.transfer(Currency.wrap(address(0)), filler, amount);
        } else {
            IERC20(token).safeTransfer(filler, amount);
        }
    }

    /// @dev True while the hook still records a solver for the order's position.
    ///      Fails CLOSED: a hook that cannot answer is treated as "still open" so
    ///      an unverifiable order can never release funds.
    function _positionStillOpen(bytes32 orderId) internal view returns (bool) {
        address hook = orderHook[orderId];
        if (hook == address(0) || hook.code.length == 0) return true;
        uint256 positionId = orderPositionId[orderId];
        if (positionId != 0) {
            // Exact-position check: immune to later opens on same (pool,trader).
            try IEswapPositionState(hook).positionSolver(positionId) returns (address solver) {
                return solver != address(0);
            } catch {
                return true;
            }
        }
        // Legacy fallback for orders filled before positionId tracking.
        bytes32 poolId = orderPoolId[orderId];
        address trader = orderRecipient[orderId];
        try IEswapPositionState(hook).positionEpoch(poolId, trader) returns (uint256 epoch) {
            if (epoch != orderEpoch[orderId]) return false;
        } catch {
            return true;
        }
        try IEswapPositionState(hook).latestPositionId(PoolId.wrap(poolId), trader) returns (uint256 positionId2) {
            try IEswapPositionState(hook).positionSolver(positionId2) returns (address solver) {
                return solver != address(0);
            } catch {
                return true;
            }
        } catch {
            return true;
        }
    }

// ?"??"??"? Position Management ?"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"??"?

    // [FIX H-4] The settlement never owns positions, so it exposes no close()
    // here. After fill(), the RECIPIENT owns the position and closes it exactly
    // like any other position: EswapRouter.closePosition(hook, key, recipient,
    // solver, minAmountOut) ??" the router's C-1 rule requires the trader to be
    // the direct caller, and close proceeds pay the recipient directly from the
    // hook.

    /// @dev [AUDIT S9-H03] Accept native ETH so the hook can deliver ETH
    ///      settlement proceeds to this contract (and so `pullHookPayout` can
    ///      receive ETH credited by the hook's fallback payout path).
    receive() external payable {}

    /// @notice Pull a deferred hook payout (e.g. native ETH credited via the
    ///         hook's payoutCredits fallback) into this settlement contract.
    /// @dev Permissionless: funds remain inside this contract and are only
    ///      releasable through the existing filler accounting (`claimRepayment`).
    function pullHookPayout(address hook, Currency currency) external nonReentrant {
        IHookPayout(hook).claimPayout(currency);
    }

    /**
     * @notice Emergency withdrawal of ERC-20 tokens NOT related to open positions.
     * @dev Only for tokens that are NOT the position collateral/debt currencies.
     *      [AUDIT F-04] Also bounded by the surplus above outstanding filler
     *      principal: the owner must never be able to sweep a repayment that a
     *      filler is still owed.
     */
    function rescueToken(address token, address to, uint256 amount) external onlyOwner {
        uint256 owed = totalPrincipalOwed[token];
        uint256 bal = IERC20(token).balanceOf(address(this));
        uint256 surplus = bal > owed ? bal - owed : 0;
        if (amount > surplus) revert RescueExceedsSurplus(amount, surplus);
        IERC20(token).safeTransfer(to, amount);
    }

    /// @notice Claim solver-fee shares (open/close fee splits) accrued to this settlement contract.
    function claimSolverFee(address hook, address currency, uint256 amount, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        (bool ok, bytes memory ret) = hook.call(abi.encodeWithSignature("claimSolverFee(address,uint256,address)", currency, amount, to));
        if (!ok) { assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) } }
    }
}

interface IHookPayout {
    function claimPayout(Currency currency) external returns (uint256);
}