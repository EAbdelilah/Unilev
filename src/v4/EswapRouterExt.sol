// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPoolManager} from "./interfaces/IPoolManager.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "./types/PoolId.sol";
import {Currency} from "./types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "./types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager as RealIPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId as RealPoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {EswapMarginLib} from "./EswapMarginLib.sol";
import {NativeTokens} from "./libraries/NativeTokens.sol";
import {EswapRouter} from "./EswapRouter.sol";

interface IEswapHookExt {
    function clearJITDelta(Currency token, address to, uint256 amount) external;
}

// [P0#2] Narrowest oracle surface used to compute the live pool market price
// (Chainlink-anchored 18-decimal exchange rate) for trigger comparisons. Points
// at the same PriceFeed contract the hook uses, so trigger evaluation and
// liquidation health share one oracle source.
interface IPriceFeedForTrigger {
    function getAmountInUsd(address token, uint256 amount) external view returns (uint256);
}

interface IHookPositionEpoch {
    function positionEpoch(bytes32 poolId, address trader) external view returns (uint256);
}

// [P0#2] Hook reads needed by the permissionless trigger-order executor:
// position existence (to distinguish "no position" from "healthy") and live
// liquidation state (liquidations always win over trigger closes).
interface IEswapTriggerHookRead {
    function positions(bytes32 poolId, address trader)
        external
        view
        returns (
            address trader_,
            uint256 collateralAmount,
            uint256 borrowedAmount,
            uint8 leverage,
            bool isLong,
            uint160 liquidationSqrtPrice,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity
        );
    function isPositionLiquidatable(PoolKey calldata key, address trader) external view returns (bool);
}

/**
 * @title EswapRouterExtLib
 * @notice Stateless signature & oracle/quoter math extracted from EswapRouterExt
 *         to keep EswapRouterExt well below the 24,576-byte EIP-170 limit.
 */
library EswapRouterExtLib {
    using PoolIdLibrary for PoolKey;

    error JitOraclePriceUnavailable();
    error TriggerPriceUnavailable();

    function isValidSignature(address expectedSigner, bytes32 digest, bytes memory signature)
        public
        view
        returns (bool)
    {
        if (expectedSigner == address(0)) return false;
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (err == ECDSA.RecoverError.NoError && recovered == expectedSigner) return true;
        return expectedSigner.code.length > 0
            && SignatureChecker.isValidERC1271SignatureNow(expectedSigner, digest, signature);
    }

    function quoteStandardFill(
        address manager,
        PoolKey memory standardPoolKey,
        bool zeroForOne,
        uint256 notional,
        uint256 discountBps
    ) public view returns (uint256 output, bool computable) {
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(
            RealIPoolManager(manager), RealPoolId.wrap(PoolId.unwrap(standardPoolKey.toId()))
        );
        if (sqrtPriceX96 == 0) return (0, false);
        if (zeroForOne) {
            output = FullMath.mulDiv(notional, uint256(sqrtPriceX96), 1 << 96);
            output = FullMath.mulDiv(output, uint256(sqrtPriceX96), 1 << 96);
        } else {
            uint256 temp = FullMath.mulDiv(notional, 1 << 96, uint256(sqrtPriceX96));
            output = FullMath.mulDiv(temp, 1 << 96, uint256(sqrtPriceX96));
        }
        output = (output * (10_000 - discountBps)) / 10_000;
        return (output, true);
    }

    function computeMarketPrice18(IPriceFeedForTrigger feed, PoolKey calldata key) public view returns (uint256) {
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        uint256 price0 = feed.getAmountInUsd(token0, 10 ** _tokenDecimals(token0));
        uint256 price1 = feed.getAmountInUsd(token1, 10 ** _tokenDecimals(token1));
        if (price0 == 0 || price1 == 0) revert TriggerPriceUnavailable();
        return FullMath.mulDiv(price0, 1e18, price1);
    }

    function jitOracleBounds(
        IPriceFeedForTrigger feed,
        Currency input,
        Currency output,
        uint256 inputAmount,
        uint256 leniency,
        uint256 ceilingBps
    ) public view returns (uint256 minOutput, uint256 maxOutput) {
        if (address(feed) == address(0) || leniency == 0) revert JitOraclePriceUnavailable();
        address inToken = Currency.unwrap(input);
        address outToken = Currency.unwrap(output);
        uint256 priceIn = feed.getAmountInUsd(inToken, 10 ** _tokenDecimals(inToken));
        uint256 priceOut = feed.getAmountInUsd(outToken, 10 ** _tokenDecimals(outToken));
        if (priceIn == 0 || priceOut == 0) revert JitOraclePriceUnavailable();

        uint256 inputUsd = feed.getAmountInUsd(inToken, inputAmount);
        uint256 fairOutput = FullMath.mulDiv(inputUsd, 10 ** _tokenDecimals(outToken), priceOut);
        minOutput = FullMath.mulDiv(fairOutput, 10000 - leniency, 10000);
        maxOutput = FullMath.mulDiv(fairOutput, 10000 + ceilingBps, 10000);
    }

    function _tokenDecimals(address token) private view returns (uint8 d) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("decimals()"));
        d = (ok && ret.length >= 32) ? uint8(uint256(abi.decode(ret, (uint256)))) : 18;
    }
}

/**
 * @title EswapRouterExt
 * @notice Companion to [EswapRouter] for the OFF-CORE execution surfaces that
 *         pushed the router past EIP-170 (24,576-byte contract code limit):
 *
 *           - [P0#2] Signed limit / stop-loss `TriggerOrder`s (arm / execute /
 *                    cancel). Execution re-enters PoolManager for a permissionless
 *                    CLOSE of the trader's position — handled by THIS contract's
 *                    own `unlockCallback`, not the router's.
 *           - [M-2]  ERC-7683 `CrossChainOrder` Initiation Gateway (initiate /
 *                    resolve / hashOrder). Fills forward the multi-pool open to
 *                    the CORE router via `EswapRouter.swapMultiPoolFor`, so the
 *                    unlock/callback/heap still live in one place.
 *           - [H-4/H-5] JIT spot swaps (executeJITSpotSwap / _jitSpotCallback).
 *           - Atomic margin trades (atomicMarginTrade / _atomicMarginCallback).
 *
 * @dev EIP-712 DOMAIN_SEPARATOR is pinned to the CANONICAL `EswapRouter`
 *      address (passed in the constructor), so off-chain signers keep signing
 *      against the router that front-ends the v4 pools — the ext is a
 *      permissionless relay/execution contract and never changes the signed
 *      order surface. The `manager.unlock(...)` flows below are the ONLY ones
 *      this contract initiates; PoolManager therefore calls back into
 *      `unlockCallback` of THIS contract (msg.sender == manager).
 */
contract EswapRouterExt is Ownable2Step {
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;
    using BalanceDeltaLibrary for BalanceDelta;

    /// @dev Required to receive native ETH from PoolManager during take() on
    ///      native-output positions (mirrors EswapRouter).
    receive() external payable {}

    IPoolManager public immutable manager;
    /// @dev The core router (single-pool + multi-pool + aggregator execution).
    ///      `initiate` forwards its fill here; also the EIP-712 verifying
    ///      contract all signatures are bound to.
    EswapRouter public immutable router;

    // ─── Domain ─────────────────────────────────────────────────────────────

    /// @dev EIP-712 domain pinned to the router, keeping the canonical signing
    ///      surface (name/version/verifyingContract) identical to the previous
    ///      single-contract deployment.
    bytes32 public immutable DOMAIN_SEPARATOR;

    enum CallType {
        CLOSE,
        ATOMIC_MARGIN,
        JIT_SPOT,
        SPOT_SWAP
    }

    // M-2: ERC-7683 nonce consumption
    mapping(bytes32 => bool) public filledOrders;

    // H-4: JIT swapper opt-in — swappers must approve JIT spot swaps
    mapping(address => bool) public jitApprovedSwappers;
    // [AUDIT S9-H01] Solver-consent nonce replay protection for JIT fills.
    mapping(address => mapping(uint256 => bool)) public usedJitSolverNonce;

    // 1x spot swap fee (router-level, explicit). Charged on input amount.
    uint16 public spotSwapFeeBps = 5; // default 0.05%
    address public spotFeeTreasury = 0xE7D59A5D58332c31CBFa10c728cF2042c94c7036;
    uint16 public constant MAX_SPOT_SWAP_FEE_BPS = 100; // 1.00% hard cap

    event SpotSwapFeeConfigSet(uint16 feeBps, address treasury);
    event SpotSwapExecuted(address indexed sender, address indexed recipient, PoolId indexed poolId, bool zeroForOne, uint256 amountIn, uint256 amountOut, uint256 fee);

    error SpotZeroAmount();
    error SpotZeroTreasury();
    error SpotSlippage();
    error SpotNativeIntentDelegationUnsupported();
    error SpotFoTUnsupported();

    // [AUDIT HIGH-2] JIT fill-price floor. `JITSpotParams.minSolverOutput` is
    // useless as a guard: `executeJITSpotSwap` forces the caller to be the
    // swapper, and the swapper supplies BOTH `solverOutput` and
    // `minSolverOutput`, so that require could never fail. Worse, the RFQ price
    // is entirely swapper-chosen, so an approved swapper could force a passive
    // whitelisted solver to dump inventory at any rate. The bound below is the
    // only trustless reference: the RFQ may not deviate from the
    // Chainlink-implied rate for the same input by more than this leniency.
    //
    // [AUDIT F-01] The floor is FAIL-CLOSED. Previously `0` (the default) meant
    // "no floor", and an unset `triggerPriceFeed` silently disabled it too, so
    // the deployed default was a critical drain. Now `0` and an unset feed are
    // both hard reverts, and the constructor arms a non-zero default.
    uint256 public jitOracleFloorLeniencyBps;

    /// @dev [AUDIT F-01] Mirror of the floor. `solverOutput` is swapper-supplied,
    ///      so the floor alone bounds only the DOWN side: an approved-but-
    ///      compromised swapper key could price the fill far ABOVE oracle and
    ///      drain a passive solver's standing router allowance through the
    ///      output leg. Solver inventory is paid market + this premium at most.
    uint256 public constant JIT_ORACLE_CEILING_PREMIUM_BPS = 200;

    event JitOracleFloorLeniencyBpsSet(uint256 bps);

    error JitFillBelowOracleFloor(uint256 solverOutput, uint256 oracleMinOutput);
    error JitFillAboveOracleCeiling(uint256 solverOutput, uint256 oracleMaxOutput);
    error JitOraclePriceUnavailable();
    error JitNativeCurrencyUnsupported();
    error NativeInsufficient();
    error HookMismatch();
    error UnsupportedFeature();
    error InvalidJITSolverSignature();
    error JITNonceUsed();

    /// @dev [AUDIT F-01] The floor can be tightened but never disabled: `0` is
    ///      rejected, so there is no configuration that re-opens the drain.
    function setJitOracleFloorLeniencyBps(uint256 bps) external onlyOwner {
        if (bps == 0 || bps > 1000) revert BpsTooHigh();
        jitOracleFloorLeniencyBps = bps;
        emit JitOracleFloorLeniencyBpsSet(bps);
    }

    /// @dev Oracle-implied acceptable RFQ output BAND for `inputAmount` of
    ///      `input`: the same input priced through the Chainlink feed and then
    ///      scaled by the configured floor leniency (down) and the fixed ceiling
    ///      premium (up). Reverts when the feed is unset or a leg is unpriced so
    ///      a missing oracle can never be read as "no bound".
    function _jitOracleBounds(Currency input, Currency output, uint256 inputAmount)
        internal
        view
        returns (uint256 minOutput, uint256 maxOutput)
    {
        return EswapRouterExtLib.jitOracleBounds(
            triggerPriceFeed, input, output, inputAmount, jitOracleFloorLeniencyBps, JIT_ORACLE_CEILING_PREMIUM_BPS
        );
    }

    // ─── [P0#2] Signed limit / stop-loss TriggerOrder ────────────────────────

    /// @dev A trader-signed conditional close. The executor (anyone) waits until
    ///      the pool's market price crosses `triggerPrice18` (an 18-decimal
    ///      exchange rate, `USD(token0 per whole unit) / USD(token1 per whole unit)`)
    ///      in the direction `aboveOrBelow`, then permissionlessly closes the
    ///      trader's position with the signed `minAmountOut` floor. The signature
    ///      pins the exact pool, price, direction, payout floor, nonce and expiry,
    ///      so neither the executed price nor the payout can deviate from what the
    ///      trader authored. `executorTipBps` caps the off-chain executor tip
    ///      (0-1000 = 0-10% of surplus); on-chain enforcement of the split is left
    ///      to a follow-up so this first cut cannot perturb the close settlement.
    struct TriggerOrder {
        bytes32 poolId;
        uint256 triggerPrice18;
        bool aboveOrBelow;
        uint256 minAmountOut;
        uint256 closeDeadline;
        uint256 nonce;
        // [AUDIT S12-06] widened from `uint8`: the old field could only express
        // 0..255, so the 1000 bps (10%) cap was unreachable dead code and any
        // value was implicitly authorised. `uint16` makes the cap real.
        uint16 executorTipBps;
        // [AUDIT S10-H02] Bind order to the position epoch to prevent cross-epoch replay.
        uint256 positionEpoch;
    }

    bytes32 public constant TRIGGER_ORDER_TYPEHASH = keccak256(
        "TriggerOrder(bytes32 poolId,uint256 triggerPrice18,bool aboveOrBelow,uint256 minAmountOut,uint256 closeDeadline,uint256 nonce,uint16 executorTipBps,uint256 positionEpoch)"
    );

    /// @dev Oracle source for the live market price. Points at the SAME Chainlink
    ///      PriceFeed the hook uses so trigger evaluation and liquidation health
    ///      never read from different oracles. Owner-set; 0 = trigger orders
    ///      disabled (executeTriggerOrder reverts TriggerPriceFeedNotSet).
    IPriceFeedForTrigger public triggerPriceFeed;

    /// @dev One armed order per (trader, pool) — a trader arms at most one
    ///      conditional close per pool at a time; re-arming overwrites.
    mapping(address => mapping(bytes32 => TriggerOrder)) public armedTriggerOrders;

    /// @dev Consumed (trader, poolId, nonce) keys: an executed trigger order can
    ///      never be replayed, even if the trader re-arms a different order.
    mapping(bytes32 => bool) public executedTriggerOrders;

    // [P0#2] Trigger-order errors.
    error TriggerPriceFeedNotSet();
    error NoArmedTriggerOrder();
    error TriggerOrderAlreadyExecuted();
    error TriggerOrderExpired();
    error TriggerNotHit();
    error PositionLiquidatable();
    error InvalidTriggerOrderSignature();
    error TriggerOrderEpochMismatch();
    error TriggerOrderPoolMismatch();
    error NoActivePosition();
    // [AUDIT S12-06] Strict signed-order bounds. A trigger order is the ONLY way
    // the ext can force a close on the trader's position, so an order that the
    // trader could not have meant (zero price, zero payout floor, absurd tip or
    // far-future expiry) is rejected at ARM time as well as at execution.
    error TriggerOrderZeroTriggerPrice();
    error TriggerOrderZeroMinAmountOut();
    error TriggerOrderDeadlineTooFar();
    error TriggerOrderTipTooHigh();
error TriggerPriceUnavailable();
error NativePayoutFailed();
    error NotOwner();
    error BpsTooHigh();

    /// @dev [AUDIT S12-06] Upper bound on how far ahead a trigger order may be
    ///      armed. An order that never expires is indistinguishable from a
    ///      standing force-close authorisation; one month is long enough for any
    ///      real stop-loss/limit and short enough to rotate.
    uint256 public constant MAX_TRIGGER_DEADLINE = 30 days;
    /// @dev [AUDIT S12-06] Cap on the trader-signed executor tip (10%). With the
    ///      field widened to `uint16` this bound is now reachable; before it was
    ///      dead code (a `uint8` can never exceed 255).
    uint256 public constant MAX_EXECUTOR_TIP_BPS = 1000;

    /// @dev [AUDIT S12-06] Validate the economic fields of a signed trigger order.
    ///      Shared by `armTriggerOrder` (fail fast, before storing) and
    ///      `executeTriggerOrder` (defence in depth: never act on a stored order
    ///      that does not satisfy the bounds, even if the storage was written by an
    ///      older build).
    function _validateTriggerOrder(TriggerOrder memory order) internal view {
        if (order.triggerPrice18 == 0) revert TriggerOrderZeroTriggerPrice();
        if (order.minAmountOut == 0) revert TriggerOrderZeroMinAmountOut();
        if (order.executorTipBps > MAX_EXECUTOR_TIP_BPS) revert TriggerOrderTipTooHigh();
        if (order.closeDeadline > block.timestamp + MAX_TRIGGER_DEADLINE) revert TriggerOrderDeadlineTooFar();
    }

    event TriggerPriceFeedSet(address indexed feed);
    event TriggerOrderArmed(
        address indexed trader, bytes32 indexed poolId, uint256 triggerPrice18, bool aboveOrBelow, uint256 nonce
    );
    event TriggerOrderExecuted(address indexed trader, bytes32 indexed poolId, uint256 nonce, address executor);
    event TriggerOrderCancelled(address indexed trader, bytes32 indexed poolId);

    // ─── ERC-7683 types ──────────────────────────────────────────────────────

    struct CrossChainOrder {
        address settlementContract;
        address swapper;
        uint256 nonce;
        uint32 originChainId;
        uint32 initiateDeadline;
        uint32 fillDeadline;
        bytes orderData;
    }

    struct Input {
        address token;
        uint256 amount;
    }

    struct Output {
        address token;
        uint256 amount;
        uint32 chainId;
        address recipient;
    }

    struct ResolvedCrossChainOrder {
        address settlementContract;
        address swapper;
        uint256 nonce;
        uint32 originChainId;
        uint32 initiateDeadline;
        uint32 fillDeadline;
        Input[] swapperInputs;
        Output[] swapperOutputs;
    }

    bytes32 public constant CROSS_CHAIN_ORDER_TYPEHASH = keccak256(
        "CrossChainOrder(address settlementContract,address swapper,uint256 nonce,uint32 originChainId,uint32 initiateDeadline,uint32 fillDeadline,bytes orderData)"
    );

    bytes32 public constant JIT_SPOT_TYPEHASH = keccak256(
        "JITSpotConsent(bytes32 poolId,bool zeroForOne,int256 amountSpecified,address solver,uint256 solverOutput,uint256 minSolverOutput,address swapper,uint256 deadline,uint256 nonce)"
    );

    bytes32 public constant SPOT_INTENT_TYPEHASH = keccak256(
        "SpotIntent(bytes32 poolId,bool zeroForOne,uint256 amountIn,uint256 minAmountOut,address payer,address recipient,uint256 deadline,uint256 nonce)"
    );
    mapping(address => mapping(uint256 => bool)) public usedSpotIntentNonce;

    // ─── JIT / atomic types ──────────────────────────────────────────────────

    struct AtomicMarginParams {
        PoolKey key;
        PoolKey standardPoolKey;
        bool zeroForOne;
        uint256 borrowAmount;
        uint256 minProfit;
    }

    struct JITSpotParams {
        PoolKey key;
        bool zeroForOne;
        int256 amountSpecified;
        address solver;
        uint256 solverOutput;
        // [FIX H-5] Minimum acceptable solver output for slippage protection against malicious solvers
        uint256 minSolverOutput;
        address swapper;
        // [AUDIT S9-H01] Solver consent + replay protection.
        uint256 deadline;
        uint256 nonce;
    }

    constructor(IPoolManager _manager, address _domainRouter) Ownable(msg.sender) {
        manager = _manager;
        router = EswapRouter(payable(_domainRouter));
        // [AUDIT F-01] Ship with the oracle band armed. 200 bps leaves a normal
        // RFQ spread intact (and matches the ceiling), while a swapper-priced
        // drain is now strictly -EV instead of free.
        jitOracleFloorLeniencyBps = 200;
        emit JitOracleFloorLeniencyBpsSet(200);
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("EswapRouter")),
                keccak256(bytes("1")),
                block.chainid,
                _domainRouter
            )
        );
    }

    // ─── [P0#2] Signed limit / stop-loss TriggerOrder ────────────────────────

    /// @notice Points the trigger-oracle surface at the Chainlink PriceFeed the
    ///         hook already uses. Owner-only; disabling (address(0)) turns
    ///         trigger orders off until a feed is re-set.
    function setTriggerPriceFeed(IPriceFeedForTrigger _priceFeed) external onlyOwner {
        triggerPriceFeed = _priceFeed;
        emit TriggerPriceFeedSet(address(_priceFeed));
    }

    /// @notice [P0#2] EIP-712 hash of a signed `TriggerOrder`.
    function hashTriggerOrder(TriggerOrder calldata order) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                TRIGGER_ORDER_TYPEHASH,
                order.poolId,
                order.triggerPrice18,
                order.aboveOrBelow,
                order.minAmountOut,
                order.closeDeadline,
                order.nonce,
                order.executorTipBps,
                order.positionEpoch
            )
        );
    }

    /// @notice [P0#2] The trader arms a conditional close by proving ownership of
    ///         the EIP-712 signature over the `TriggerOrder`. One order per
    ///         (trader, pool); re-arming overwrites the previous one.
    function armTriggerOrder(PoolKey calldata key, TriggerOrder calldata order, bytes calldata signature) external {
        if (PoolId.unwrap(key.toId()) != order.poolId) revert TriggerOrderPoolMismatch();
        if (block.timestamp > order.closeDeadline) revert TriggerOrderExpired();
        // [AUDIT S12-06] Reject an unusable/unsafe order before storing it.
        _validateTriggerOrder(order);

        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, hashTriggerOrder(order)));
        if (!_isValidSignature(msg.sender, digest, signature)) revert InvalidTriggerOrderSignature();

        armedTriggerOrders[msg.sender][order.poolId] = order;
        emit TriggerOrderArmed(msg.sender, order.poolId, order.triggerPrice18, order.aboveOrBelow, order.nonce);
    }

    /// @notice [P0#2] PERMISSIONLESS conditional close: any keeper may call this
    ///         once the pool's market price crosses the armed `TriggerOrder`.
    ///         Guards, in order:
    ///          1. An armed order exists, is not expired, and is not replayable.
    ///          2. The position exists. NOTE [AUDIT HIGH-02]: a liquidatable
    ///             position does NOT block execution — the trigger is the
    ///             trader's own signed exit and still enforces their
    ///             `minAmountOut` floor, so it beats being forcibly liquidated.
    ///          3. The live market price crossed the signed trigger in the signed
    ///             direction (`aboveOrBelow=true → market >= trigger`, else
    ///             `market < trigger`).
    ///         If all pass, the close is executed exactly as the trader signed it
    ///         (same unlock path as a manual close, same hook settlement), the
    ///         nonce is consumed and the armed order is cleared.
    function executeTriggerOrder(address hook, PoolKey calldata key, address trader) external {
        bytes32 poolId = PoolId.unwrap(key.toId());
        // Snapshot the armed order into memory: clearing the storage slot below
        // must not zero the fields we still emit and enforce afterwards.
        TriggerOrder memory order = armedTriggerOrders[trader][poolId];
        if (order.closeDeadline == 0) revert NoArmedTriggerOrder();
        // [AUDIT S12-06] Defence in depth: the same bounds enforced at arm time.
        _validateTriggerOrder(order);
        // [AUDIT S10-H02] Bind execution to the position epoch the trader signed.
        uint256 currentEpoch = IHookPositionEpoch(hook).positionEpoch(poolId, trader);
        if (order.positionEpoch != currentEpoch) revert TriggerOrderEpochMismatch();
        if (block.timestamp > order.closeDeadline) revert TriggerOrderExpired();

        bytes32 executionId = keccak256(abi.encode(trader, order.poolId, order.nonce));
        if (executedTriggerOrders[executionId]) revert TriggerOrderAlreadyExecuted();

        if (address(triggerPriceFeed) == address(0)) revert TriggerPriceFeedNotSet();

        // The position must exist.
        (, uint256 collateral,,,,,,,) = IEswapTriggerHookRead(hook).positions(PoolId.unwrap(key.toId()), trader);
        if (collateral == 0) revert NoActivePosition();
        // [AUDIT HIGH-02] Do NOT gate on isPositionLiquidatable. A stop-loss is
        // armed precisely to protect the trader as the market crosses under the
        // maintenance threshold; reverting in exactly that window hands the
        // trader to a liquidator (fee + seizure) despite their signed protection.
        // Execution still honors the trader's signed minAmountOut — the hook
        // enforces the payout floor and a keeper can never force a bad fill —
        // so the close simply happens on the trader's terms instead.

        // The live market price must have crossed the signed trigger.
        uint256 marketPrice18 = _computeMarketPrice18(key);
        bool hit = order.aboveOrBelow ? marketPrice18 >= order.triggerPrice18 : marketPrice18 < order.triggerPrice18;
        if (!hit) revert TriggerNotHit();

        // Consume the nonce and clear the armed slot before the close; both only
        // persist if the close succeeds (a revert rolls the whole tx back, so on
        // a failed close the order stays armed and replayable).
        executedTriggerOrders[executionId] = true;
        delete armedTriggerOrders[trader][poolId];

        emit TriggerOrderExecuted(trader, order.poolId, order.nonce, msg.sender);

        // The hook ignores the `solver` argument (it repays `positionSolver`),
        // so pass a zero address — the signed payout floor is what matters.
        router.extTriggerClose(hook, key, trader, order.minAmountOut);
    }

    /// @notice [P0#2] Trader disarms a conditional close.
    function cancelTriggerOrder(address trader, PoolKey calldata key) external {
        bytes32 poolId = PoolId.unwrap(key.toId());
        if (msg.sender != trader) revert NotOwner();
        if (armedTriggerOrders[trader][poolId].closeDeadline == 0) revert NoArmedTriggerOrder();
        delete armedTriggerOrders[trader][poolId];
        emit TriggerOrderCancelled(trader, poolId);
    }

    /// @dev [P0#2] Live pool market price as an 18-decimal exchange rate:
    ///      USD worth of ONE WHOLE token0 divided by USD worth of ONE WHOLE
    ///      token1 (both via getAmountInUsd(10**decimals), so cross-decimal pairs
    ///      like USDC/WETH price correctly). Same oracle the hook's liquidation
    ///      path reads — trigger evaluation and health share one source.
    ///      Reverts when either leg's feed is missing (0 USD value) so a fake
    ///      "below trigger" can never fire a stop-loss on an unavailable oracle.
    function _computeMarketPrice18(PoolKey calldata key) internal view returns (uint256) {
        return EswapRouterExtLib.computeMarketPrice18(triggerPriceFeed, key);
    }

    // ─── JIT spot ────────────────────────────────────────────────────────────

    /// @notice H-4: JIT swapper opt-in. Owner-only gate; only approved swappers
    ///         may execute a JIT spot swap (which bypasses the AMM for the
    ///         matched input/output).
    function setJitApprovedSwapper(address swapper, bool approved) external onlyOwner {
        jitApprovedSwappers[swapper] = approved;
    }

    /// @notice Configure 1x spot swap fee (capped). Treasury receives the fee.
    function setSpotSwapFee(uint16 feeBps, address treasuryAddr) external onlyOwner {
        if (feeBps > MAX_SPOT_SWAP_FEE_BPS) revert BpsTooHigh();
        if (feeBps > 0 && treasuryAddr == address(0)) revert SpotZeroTreasury();
        spotSwapFeeBps = feeBps;
        spotFeeTreasury = treasuryAddr;
        emit SpotSwapFeeConfigSet(feeBps, treasuryAddr);
    }

    /// @dev `payable` so a native-INPUT pair can fund the input leg: the
    ///      swapper's ETH rides in on msg.value, is threaded through the unlock
    ///      payload (the PoolManager calls back with zero value), and is
    ///      forwarded with `settle{value:}`, mirroring `_settleCurrency`. Any
    ///      surplus beyond the input amount is refunded to the swapper. A native
    ///      OUTPUT leg still reverts (the solver would have to supply ETH, which
    ///      `transferFrom` cannot do).
    function executeJITSpotSwap(JITSpotParams calldata params, bytes calldata solverSignature) external payable returns (bytes memory) {
        // [AUDIT HIGH-1] The committed JIT deltas pull `params.swapper`'s input
        // tokens and pay them `solverOutput`. Requiring the CALLER to be the
        // swapper closes the drain: previously ANY address could name an
        // approved swapper plus their own solver and set the solverOutput floor
        // to 0, moving the swapper's funds through a colluding solver at
        // ~zero cost. The counterparty must also be a whitelisted protocol
        // solver so the off-band "solverOutput" leg is provided by a trusted
        // liquidity provider, not an arbitrary attacker address.
        require(msg.sender == params.swapper, "Only swapper can execute JIT");
        require(router.registeredSolvers(params.solver), "JIT solver not whitelisted");
        return manager.unlock(abi.encode(CallType.JIT_SPOT, params, msg.value, solverSignature));
    }

    // ─── Best-route (P2#7, relocated from EswapRouter for EIP-170) ──────────

    error DeadlineExpired();

    /// @notice Best-route competition: open a leveraged position where the
    ///         notional fill routes through whichever venue — the deep standard
    ///         pool OR a whitelisted external aggregator — guarantees the higher
    ///         output. Moved off the core router (which exists to keep EswapRouter
    ///         under EIP-170); venue selection is composed on the ROUTER's public
    ///         entrypoints so the underlying opens stay byte-identical to the
    ///         direct `swapMultiPoolFor` / `swapMultiPoolForAggregator` paths.
    /// @dev Competition rule (identical to the previous in-router logic):
    ///        1. Deterministic standard-pool fill estimate for the notional
    ///           (slot0 price of `params.standardPoolKey`, 0.1% execution
    ///           discount) — see `_quoteStandardFill`.
    ///        2. Standard wins when it meets the trader's floor (or the standard
    ///           venue is unpriceable), mirroring the old `_bestRouteOpen`.
    ///           The aggregator is never executed in that case, so a weak/stale
    ///           aggregator quote can never force a worse fill.
    ///        3. Otherwise the AGGREGATOR venue is chosen and the trader's floor
    ///           — already ABOVE the standard estimate — forces the aggregator
    ///           to genuinely beat the standard pool's output or revert
    ///           (`SwapOutputBelowMinimum`, enforced by the router's fill path).
    ///      Margin is pulled from `trader`, borrow from `params.solver` — mirror
    ///      of `EswapRouter.swapMultiPoolForAggregator`. NOTE: any native-ETH
    ///      excess native refund from the underlying open is forwarded back to
    ///      `msg.sender` before this call returns.
    function swapMultiPoolBestRoute(EswapRouter.SwapParams calldata params, address trader, EswapRouter.AggregatorRoute calldata route)
        external
        payable
        returns (bytes memory)
    {
        // [AUDIT CRIT-4c] This contract is executor-whitelisted on the router, so
        // it relays `swapMultiPoolFor(params, trader)` — which pulls the margin
        // from `trader` — for ANYONE. Without a caller gate any address could
        // force-open a position against a victim's router allowance with an
        // attacker-chosen `minAmountOut` (including zero), i.e. a free sandwich
        // on a fill the victim never requested. Only the trader itself or a
        // governance-whitelisted relay may select the trader.
        if (msg.sender != trader && !router.executorWhitelist(msg.sender)) revert NotOwner();
        require(router.allowedAggregators(route.exchangeProxy), "Aggregator not whitelisted");
        if (block.timestamp > params.deadline) revert DeadlineExpired();

        uint256 marginAmount =
            uint256(int256(params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified));
        uint256 borrowAmount = marginAmount * uint256(params.leverage - 1);
        uint256 notional = marginAmount + borrowAmount;

        (uint256 standardOut, bool standardComputable) =
            _quoteStandardFill(params.standardPoolKey, params.zeroForOne, notional);

        // The router refunds excess ETH to its caller (this contract). Forward
        // whatever came back to the original caller, measured against the balance
        // before this call so ETH already held here is never swept.
        uint256 ethBefore = address(this).balance - msg.value;
        bytes memory result = (!standardComputable || standardOut >= params.minAmountOut)
            ? router.swapMultiPoolFor{value: msg.value}(params, trader)
            : router.swapMultiPoolForAggregator{value: msg.value}(params, trader, route);

        uint256 refund = address(this).balance - ethBefore;
        if (refund > 0) {
            (bool ok,) = payable(msg.sender).call{value: refund}("");
            require(ok, "refund failed");
        }
        return result;
    }

    /// @dev Deterministic spot-depth estimate of a NOTIONAL-sized fill on the
    ///      given execution pool — the same projection the public
    ///      `EswapRouter.quoteExactInput` quoter uses (slot0 price, execution
    ///      discount from `EswapRouter.QUOTE_EXECUTION_DISCOUNT_BPS`). Returns
    ///      `(0, false)` when the pool is uninitialized so the caller can fall
    ///      back to the aggregator venue.
    function _quoteStandardFill(PoolKey memory standardPoolKey, bool zeroForOne, uint256 notional)
        internal
        view
        returns (uint256 output, bool computable)
    {
        return EswapRouterExtLib.quoteStandardFill(
            address(manager), standardPoolKey, zeroForOne, notional, router.QUOTE_EXECUTION_DISCOUNT_BPS()
        );
    }

    // ─── ERC-7683 ────────────────────────────────────────────────────────────

    function hashOrder(CrossChainOrder calldata order) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                CROSS_CHAIN_ORDER_TYPEHASH,
                order.settlementContract,
                order.swapper,
                order.nonce,
                order.originChainId,
                order.initiateDeadline,
                order.fillDeadline,
                keccak256(order.orderData)
            )
        );
    }

    /// @dev [AUDIT HIGH-01] Signature verification that (a) rejects ECDSA
    ///      malleability via OpenZeppelin ECDSA (canonical low-s, v∈{27,28},
    ///      padded-v normalization), and (b) supports ERC-1271 contract wallets
    ///      through SignatureChecker. `expectedSigner` is always known at the
    ///      call sites (msg.sender for trigger orders, order.swapper for ERC-7683).
    function _isValidSignature(address expectedSigner, bytes32 digest, bytes memory signature)
        internal
        view
        returns (bool)
    {
        return EswapRouterExtLib.isValidSignature(expectedSigner, digest, signature);
    }

    /**
     * @notice ERC-7683 Solver Initiation Gateway.
     * Allows permissionless solvers to fill the trader's off-chain signed
     * CrossChainOrder. The fill itself is forwarded to the CORE router's
     * `swapMultiPoolFor` (same MULTI_POOL_SWAP unlock the single-contract
     * deployment used), so position accounting/settlement still runs inside the
     * router's unlock callback.
     */
    function initiate(CrossChainOrder calldata order, bytes calldata signature, bytes calldata) external {
        require(order.settlementContract == address(router), "Invalid settlement contract");
        require(order.originChainId == block.chainid, "Invalid origin chain");
        require(block.timestamp <= order.initiateDeadline, "Initiate deadline passed");

        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, hashOrder(order)));
        require(_isValidSignature(order.swapper, digest, signature) && order.swapper != address(0), "Invalid signature");

        // M-2 FIX: Consume order nonce to prevent replay
        bytes32 orderHash = keccak256(abi.encode(digest));
        require(!filledOrders[orderHash], "Order already filled");
        filledOrders[orderHash] = true;

        (
            PoolKey memory key,
            PoolKey memory standardPoolKey,
            bool zeroForOne,
            int256 amountSpecified,
            uint8 leverage,
            address solver,
            bytes memory hookData,
            uint256 minAmountOut
        ) = abi.decode(order.orderData, (PoolKey, PoolKey, bool, int256, uint8, address, bytes, uint256));

        address activeSolver = solver;
        if (activeSolver == address(0)) {
            activeSolver = msg.sender;
        }

        EswapRouter.SwapParams memory params = EswapRouter.SwapParams({
            key: key,
            standardPoolKey: standardPoolKey,
            zeroForOne: zeroForOne,
            amountSpecified: amountSpecified,
            leverage: leverage,
            solver: activeSolver,
            hookData: hookData,
            deadline: uint256(order.fillDeadline),
            // [FIX H-3] Signed orders carry an explicit output floor appended to
            // orderData; it is enforced inside the swap callback. Zero is only
            // accepted when the signer deliberately omitted/zeroed it.
            minAmountOut: minAmountOut
        });

        // Aggregator intents fill on the DEEP standard pool (multi-pool mode):
        // execution depth comes from Uniswap's existing liquidity. `initiate` is
        // non-payable (native margins flow via swapMultiPool/swapMultiPoolFor),
        // so ETH attached to the unlock is always 0 here. The router's own
        // unlock callback settles the whole fill; refundRecipient (the relayer)
        // is only ever used for non-zero `msg.value`, which this path never sees.
        router.swapMultiPoolFor(params, order.swapper);
    }

    /**
     * @notice ERC-7683 Order Resolution Interface.
     * Decodes the cross-chain order's custom parameters for solvers/aggregators to inspect inputs/outputs.
     */
    function resolve(CrossChainOrder calldata order, bytes calldata)
        external
        view
        returns (ResolvedCrossChainOrder memory resolved)
    {
        (PoolKey memory key,, bool zeroForOne, int256 amountSpecified, uint8 leverage,,) =
            abi.decode(order.orderData, (PoolKey, PoolKey, bool, int256, uint8, address, bytes));

        resolved.settlementContract = order.settlementContract;
        resolved.swapper = order.swapper;
        resolved.nonce = order.nonce;
        resolved.originChainId = order.originChainId;
        resolved.initiateDeadline = order.initiateDeadline;
        resolved.fillDeadline = order.fillDeadline;

        resolved.swapperInputs = new Input[](1);
        address inputToken = zeroForOne ? Currency.unwrap(key.currency0) : Currency.unwrap(key.currency1);
        uint256 marginAmount = uint256(amountSpecified < 0 ? -amountSpecified : amountSpecified);
        resolved.swapperInputs[0] = Input({token: inputToken, amount: marginAmount});

        resolved.swapperOutputs = new Output[](1);
        address outputToken = zeroForOne ? Currency.unwrap(key.currency1) : Currency.unwrap(key.currency0);
        resolved.swapperOutputs[0] = Output({
            token: outputToken, amount: marginAmount * leverage, chainId: order.originChainId, recipient: order.swapper
        });
    }

    // ─── Atomic margin ───────────────────────────────────────────────────────

    function atomicMarginTrade(AtomicMarginParams calldata params) external returns (uint256 profit) {
        if (msg.sender != owner() && !router.executorWhitelist(msg.sender)) revert NotOwner();
        // [S10-H01] Enforce C-01 hook/pool binding before any unlock.
        address trusted = router.trustedHook();
        if (trusted == address(0) || address(params.key.hooks) != trusted) revert HookMismatch();
        if (address(params.standardPoolKey.hooks) != address(0)) revert HookMismatch();
        require(params.borrowAmount > 0, "Zero borrow amount");

        // Atomic 1-block flash arb: borrow from PM, swap on standard pool, swap back on hook pool
        // using an ext-only plain-swap hookData mode, then repay borrow + pay min-profit-enforced surplus.
        bytes memory result = manager.unlock(abi.encode(CallType.ATOMIC_MARGIN, params, msg.sender));
        profit = abi.decode(result, (uint256));
    }

    // ─── PoolManager unlock callback (this contract only) ────────────────────

    /// @notice Executes the unlock flows THIS contract initiates. PoolManager
    ///      calls back with `msg.sender == address(manager)` for the trigger CLOSE
    ///      (hook settlement), the atomic margin double-swap, and the JIT spot
    ///      swap. Everything else operates through the router.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(manager), "Not manager");

        CallType callType = abi.decode(data, (CallType));

        if (callType == CallType.ATOMIC_MARGIN) {
            (, AtomicMarginParams memory params, address trader) =
                abi.decode(data, (CallType, AtomicMarginParams, address));
            return _atomicMarginCallback(params, trader);
        } else if (callType == CallType.JIT_SPOT) {
            (, JITSpotParams memory params, uint256 ethAttached, bytes memory solverSignature) =
                abi.decode(data, (CallType, JITSpotParams, uint256, bytes));
            return _jitSpotCallback(params, ethAttached, solverSignature);
        } else if (callType == CallType.SPOT_SWAP) {
            (, SpotSwapParams memory p, address payer, address ethRefundTo, uint256 ethAttached) =
                abi.decode(data, (CallType, SpotSwapParams, address, address, uint256));
            return _spotSwapCallback(p, payer, ethRefundTo, ethAttached);
        }
        return "";
    }

    /// @dev [AUDIT MED-01] Native-ETH-aware settle. ERC20 follows the usual
    ///      sync→transfer→settle; native goes sync→settle{value}. The old
    ///      `IERC20(address(0)).safeTransfer` path reverted, making atomic
    ///      margin trades on v4 native pairs impossible (and would silently
    ///      skip settlement if it hadn't).
    function _settleCurrency(Currency currency, uint256 amount) internal {
        manager.sync(currency);
        if (NativeTokens.isNative(currency)) {
            manager.settle{value: amount}();
        } else {
            IERC20(Currency.unwrap(currency)).safeTransfer(address(manager), amount);
            manager.settle();
        }
    }

    /// @dev [AUDIT MED-01] Native-ETH-aware payout to an arbitrary recipient.
    function _payCurrency(Currency currency, address to, uint256 amount) internal {
        if (NativeTokens.isNative(currency)) {
            if (amount > 0) {
                (bool ok,) = payable(to).call{value: amount}("");
                if (!ok) revert NativePayoutFailed();
            }
        } else {
            IERC20(Currency.unwrap(currency)).safeTransfer(to, amount);
        }
    }

    function _atomicMarginCallback(AtomicMarginParams memory params, address trader) internal returns (bytes memory) {
        Currency input = params.zeroForOne ? params.key.currency0 : params.key.currency1;
        Currency output = params.zeroForOne ? params.key.currency1 : params.key.currency0;

        // 1. Borrow input token from PoolManager singleton (0 Capital, 0% Interest)
        manager.take(input, address(this), params.borrowAmount);

        // 2. First leg: swap borrowed input token to output token on high-liquidity standard pool
        _settleCurrency(input, params.borrowAmount);

        BalanceDelta deltaPhysical = manager.swap(
            params.standardPoolKey,
            IPoolManager.SwapParams(
                params.zeroForOne, -int256(params.borrowAmount), EswapMarginLib.sqrtPriceLimit(params.zeroForOne)
            ),
            ""
        );

        int128 receivedOutputDelta = params.zeroForOne ? deltaPhysical.amount1() : deltaPhysical.amount0();
        require(receivedOutputDelta > 0, "Swap output zero");
        uint256 receivedOutputAmount = uint256(int256(receivedOutputDelta));

        manager.take(output, address(this), receivedOutputAmount);

        // 3. Second leg: swap output token back to input token on hook pool
        bool oppositeZeroForOne = !params.zeroForOne;
        _settleCurrency(output, receivedOutputAmount);

        // Plain authorized hook swap (ext-only mode=2). No hook delta/position accounting;
        // full borrow repayment + min-profit are enforced below in this same atomic callback.
        BalanceDelta deltaHook = manager.swap(
            params.key,
            IPoolManager.SwapParams(
                oppositeZeroForOne, -int256(receivedOutputAmount), EswapMarginLib.sqrtPriceLimit(oppositeZeroForOne)
            ),
            abi.encode(false, uint8(2))
        );

        int128 receivedInputDelta = oppositeZeroForOne ? deltaHook.amount1() : deltaHook.amount0();
        require(receivedInputDelta > 0, "Second swap output zero");
        uint256 finalInputAmount = uint256(int256(receivedInputDelta));

        manager.take(input, address(this), finalInputAmount);

        // 4. Verify profitability: final amount must recover borrow amount + minimum profit
        require(finalInputAmount >= params.borrowAmount + params.minProfit, "Atomic margin trade unprofitable");
        uint256 profit = finalInputAmount - params.borrowAmount;

        // 5. Settle original borrow delta to PoolManager
        _settleCurrency(input, params.borrowAmount);

        // 6. Pay profit to trader with 0 capital used
        if (profit > 0) {
            _payCurrency(input, trader, profit);
        }

        return abi.encode(profit);
    }

    function hashJITSpotConsent(JITSpotParams memory params) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                JIT_SPOT_TYPEHASH,
                PoolId.unwrap(params.key.toId()),
                params.zeroForOne,
                params.amountSpecified,
                params.solver,
                params.solverOutput,
                params.minSolverOutput,
                params.swapper,
                params.deadline,
                params.nonce
            )
        );
    }

    function _jitSpotCallback(JITSpotParams memory params, uint256 ethAttached, bytes memory solverSignature) internal returns (bytes memory) {
        // H-4 FIX: Require swapper to be JIT-approved
        require(jitApprovedSwappers[params.swapper], "Swapper not JIT-approved");
        // [AUDIT S9-H01] JIT must only run against the governance-trusted hook;
        // otherwise an approved swapper could route a malicious hook and drain a
        // solver's standing allowance via the settleFor/clearJITDelta flow.
        address trusted = router.trustedHook();
        if (trusted == address(0) || address(params.key.hooks) != trusted) revert HookMismatch();

        // [AUDIT S9-H01] Solver must explicitly consent to this exact fill (no
        // passive allowance drain by an approved swapper at oracle-lag prices).
        if (block.timestamp > params.deadline) revert DeadlineExpired();
        if (usedJitSolverNonce[params.solver][params.nonce]) revert JITNonceUsed();
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, hashJITSpotConsent(params)));
        if (!_isValidSignature(params.solver, digest, solverSignature)) {
            revert InvalidJITSolverSignature();
        }
        usedJitSolverNonce[params.solver][params.nonce] = true;

        Currency input = params.zeroForOne ? params.key.currency0 : params.key.currency1;
        Currency output = params.zeroForOne ? params.key.currency1 : params.key.currency0;

        // [AUDIT HIGH-1] A native OUTPUT leg cannot settle here: the solver
        // would have to supply ETH and `transferFrom` cannot move native. A
        // native INPUT leg is fine — the swapper's ETH arrives on msg.value and
        // is forwarded with `settle{value:}` below, so reject only the output
        // side explicitly rather than failing obscurely on IERC20(address(0)).
        if (NativeTokens.isNative(output)) {
            revert JitNativeCurrencyUnsupported();
        }

        // [FIX H-5] Enforce minimum solver output before executing to protect swapper
        require(params.solverOutput >= params.minSolverOutput, "JIT: solver output below minimum acceptable");

        // [AUDIT HIGH-2 / F-01] Trustless fill-price BAND. The AMM leg is
        // neutralized by the hook (its beforeSwapDelta drives amountToSwap to 0),
        // so there is no pool output to anchor to — the oracle is the only sound
        // reference. Fail-closed: an unavailable oracle reverts inside the bound
        // helper rather than silently disabling the check.
        uint256 jitInputAmount =
            uint256(params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified);
        (uint256 oracleMin, uint256 oracleMax) = _jitOracleBounds(input, output, jitInputAmount);
        if (params.solverOutput < oracleMin) {
            revert JitFillBelowOracleFloor(params.solverOutput, oracleMin);
        }
        if (params.solverOutput > oracleMax) {
            revert JitFillAboveOracleCeiling(params.solverOutput, oracleMax);
        }

        bytes memory hookData = abi.encode(false, params.solver, params.solverOutput);

        // 1. Execute swap on the Hook pool. The Hook's beforeSwap will absorb the delta.
        manager.swap(
            params.key,
            IPoolManager.SwapParams(
                params.zeroForOne, params.amountSpecified, EswapMarginLib.sqrtPriceLimit(params.zeroForOne)
            ),
            hookData
        );

        uint256 inputAmount = uint256(params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified);

        // 2. Swapper pays the input tokens to the Manager (Settles Router's input debt)
        if (NativeTokens.isNative(input)) {
            // ETH arrived on executeJITSpotSwap's msg.value. sync + settle{value}
            // credits this contract's input delta with the forwarded amount.
            if (ethAttached < inputAmount) revert NativeInsufficient();
            manager.sync(input);
            manager.settle{value: inputAmount}();
            // Refund any native the swapper over-sent, so the Ext never custodies ETH.
            if (ethAttached > inputAmount) {
                (bool refunded,) = payable(params.swapper).call{value: ethAttached - inputAmount}("");
                if (!refunded) revert NativePayoutFailed();
            }
        } else {
            // ERC20 input: any attached ETH is accidental and must not be stranded.
            if (ethAttached > 0) {
                (bool refunded,) = payable(params.swapper).call{value: ethAttached}("");
                if (!refunded) revert NativePayoutFailed();
            }
            manager.sync(input);
            IERC20(Currency.unwrap(input)).safeTransferFrom(params.swapper, address(manager), inputAmount);
            manager.settle();
        }

        // 3. Solver pays the output tokens to the Manager FOR the Hook
        manager.sync(output);
        IERC20(Currency.unwrap(output)).safeTransferFrom(params.solver, address(manager), params.solverOutput);
        manager.settleFor(address(params.key.hooks));

        // 4. Router takes the output tokens and sends them to the Swapper
        manager.take(output, params.swapper, params.solverOutput);

        // 5. Hook takes the input tokens and sends them to the Solver (via the
        //    router passthrough so the hook's onlyRouter gate is satisfied)
        router.extClearJITDelta(address(params.key.hooks), input, params.solver, inputAmount);

        return "";
    }

    // --- 1x Spot Swap (plain AMM, no margin) --------------------------------

    struct SpotSwapParams {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        uint256 minAmountOut;
        address recipient;
        uint256 deadline;
    }

    struct SpotIntent {
        PoolKey key;
        bool zeroForOne;
        uint256 amountIn;
        uint256 minAmountOut;
        address payer;
        address recipient;
        uint256 deadline;
        uint256 nonce;
    }

    /// @notice Deterministic on-chain quote for 1x spot swap (aggregators, solvers, AI agents).
    function quoteSpotExactInput(PoolKey calldata key, bool zeroForOne, uint256 amountIn)
        external
        view
        returns (uint256 estimatedAmountOut, uint256 feeAmount)
    {
        if (spotSwapFeeBps > 0 && spotFeeTreasury != address(0)) {
            feeAmount = (amountIn * uint256(spotSwapFeeBps)) / 10_000;
        }
        uint256 swapAmount = amountIn - feeAmount;
        if (swapAmount > 0) {
            (estimatedAmountOut,) = _quoteStandardFill(key, zeroForOne, swapAmount);
        }
    }

    /// @notice Simple 1x spot swap through a trusted Eswap hook pool.
    ///         Charges an explicit router-level fee (spotSwapFeeBps) on input.
    ///         No leverage, no debt, no position accounting.
    function spotSwapExactInput(SpotSwapParams calldata p) external payable returns (uint256 amountOut) {
        return _runSpotSwap(p, msg.sender, msg.sender);
    }

    function hashSpotIntent(SpotIntent memory i) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                SPOT_INTENT_TYPEHASH,
                PoolId.unwrap(i.key.toId()),
                i.zeroForOne,
                i.amountIn,
                i.minAmountOut,
                i.payer,
                i.recipient,
                i.deadline,
                i.nonce
            )
        );
    }

    /// @notice Solver / AI-agent / aggregator-executor fills a signed 1x spot intent (EIP-712 / ERC-1271).
    function fillSpotIntent(SpotIntent calldata i, bytes calldata signature)
        external
        payable
        returns (uint256 amountOut)
    {
        if (msg.sender != i.payer && !router.registeredSolvers(msg.sender) && !router.executorWhitelist(msg.sender)) {
            revert NotOwner();
        }
        Currency input = i.zeroForOne ? i.key.currency0 : i.key.currency1;
        if (msg.sender != i.payer && NativeTokens.isNative(input)) {
            revert SpotNativeIntentDelegationUnsupported();
        }
        if (block.timestamp > i.deadline) revert DeadlineExpired();
        if (usedSpotIntentNonce[i.payer][i.nonce]) revert JITNonceUsed();
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, hashSpotIntent(i)));
        if (!_isValidSignature(i.payer, digest, signature)) revert InvalidJITSolverSignature();
        usedSpotIntentNonce[i.payer][i.nonce] = true;

        return _runSpotSwap(
            SpotSwapParams({
                key: i.key,
                zeroForOne: i.zeroForOne,
                amountIn: i.amountIn,
                minAmountOut: i.minAmountOut,
                recipient: i.recipient,
                deadline: i.deadline
            }),
            i.payer,
            msg.sender
        );
    }

    function _runSpotSwap(SpotSwapParams memory p, address payer, address ethRefundTo)
        internal
        returns (uint256 amountOut)
    {
        if (block.timestamp > p.deadline) revert DeadlineExpired();
        if (p.amountIn == 0) revert SpotZeroAmount();
        address trusted = router.trustedHook();
        if (trusted == address(0) || address(p.key.hooks) != trusted) revert HookMismatch();
        if (p.recipient == address(0)) p.recipient = payer;
        bytes memory result = manager.unlock(abi.encode(CallType.SPOT_SWAP, p, payer, ethRefundTo, msg.value));
        amountOut = abi.decode(result, (uint256));
    }

    function _spotSwapCallback(SpotSwapParams memory p, address payer, address ethRefundTo, uint256 ethAttached)
        internal
        returns (bytes memory)
    {
        address trusted = router.trustedHook();
        if (trusted == address(0) || address(p.key.hooks) != trusted) revert HookMismatch();
        if (block.timestamp > p.deadline) revert DeadlineExpired();

        Currency input = p.zeroForOne ? p.key.currency0 : p.key.currency1;
        Currency output = p.zeroForOne ? p.key.currency1 : p.key.currency0;

        uint256 fee = 0;
        if (spotSwapFeeBps > 0 && spotFeeTreasury != address(0)) {
            fee = (p.amountIn * uint256(spotSwapFeeBps)) / 10_000;
        }
        uint256 swapAmount = p.amountIn - fee;
        if (swapAmount == 0) revert SpotZeroAmount();

        if (NativeTokens.isNative(input)) {
            if (ethAttached < p.amountIn) revert NativeInsufficient();
            manager.sync(input);
            manager.settle{value: swapAmount}();
            if (fee > 0) _payCurrency(input, spotFeeTreasury, fee);
            if (ethAttached > p.amountIn) _payCurrency(input, ethRefundTo, ethAttached - p.amountIn);
        } else {
            if (ethAttached > 0) _payCurrency(Currency.wrap(address(0)), ethRefundTo, ethAttached);
            address tok = Currency.unwrap(input);
            manager.sync(input);
            uint256 balBefore = IERC20(tok).balanceOf(address(manager));
            IERC20(tok).safeTransferFrom(payer, address(manager), swapAmount);
            if (IERC20(tok).balanceOf(address(manager)) - balBefore != swapAmount) revert SpotFoTUnsupported();
            manager.settle();
            if (fee > 0) IERC20(tok).safeTransferFrom(payer, spotFeeTreasury, fee);
        }

        BalanceDelta delta = manager.swap(
            p.key,
            IPoolManager.SwapParams({
                zeroForOne: p.zeroForOne,
                amountSpecified: -int256(swapAmount),
                sqrtPriceLimitX96: EswapMarginLib.sqrtPriceLimit(p.zeroForOne)
            }),
            abi.encode(false, uint8(2))
        );

        int128 outDelta = p.zeroForOne ? delta.amount1() : delta.amount0();
        if (outDelta <= 0) revert SpotSlippage();
        uint256 amountOut = uint256(int256(outDelta));
        if (amountOut < p.minAmountOut) revert SpotSlippage();

        manager.take(output, p.recipient, amountOut);

        emit SpotSwapExecuted(payer, p.recipient, p.key.toId(), p.zeroForOne, p.amountIn, amountOut, fee);
        return abi.encode(amountOut);
    }
}
