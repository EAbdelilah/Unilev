// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IUniswapV3Pool} from "../interfaces/IUniswapV3.sol";
import {V3TwapMath} from "./libraries/V3TwapMath.sol";
import {SequencerGuard} from "./libraries/SequencerGuard.sol";

interface IAggregatorV3 {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/**
 * @title EthTwapFeed
 * @notice Chainlink-AggregatorV3Interface-compatible ETH/USD oracle backed by a
 *         Uniswap V3 WETH/USDC TWAP.
 * @dev Why this exists: `PriceFeed.MAX_ORACLE_AGE` is 3600 (1h), but Chainlink
 *      updates some chains' ETH/USD feeds only on deviation/heartbeat, so they
 *      routinely go over an hour between updates and `_getValidatedPrice`
 *      reverts `StalePrice()`. Rather than loosening the staleness policy, this
 *      supplies a continuously-fresh price.
 *
 *      The USD anchor: the answer is USDC-per-WETH taken as USD, i.e. it assumes
 *      USDC trades at $1. [AUDIT S12-04] That assumption is now BOUNDED twice:
 *
 *      1. When `ethUsdAnchor` is configured (a real Chainlink ETH/USD feed), the
 *         derived price must agree with it to within `MAX_ANCHOR_DEVIATION_BPS`.
 *         A USDC depeg, or manipulation of the single V3 pool, moves the derived
 *         value relative to the anchor and fails closed (returns 0). This is the
 *         independent cross-check the old single-pool design lacked.
 *      2. `PriceFeed.setAnswerBounds(WETH, ...)` remains a hard band; a missing
 *         band on a production deployment is a configuration error.
 *
 *      `updatedAt` is the timestamp of the newest pool observation the TWAP uses
 *      (the last price-moving write), NOT `block.timestamp`, so `PriceFeed`'s
 *      staleness bound can fire on a quiet pool instead of being structurally
 *      disabled.
 *
 *      [AUDIT S12-05] The L2 sequencer-uptime gate is enforced through the shared
 *      `SequencerGuard` (`sequencerUptimeFeed_ == address(0)` skips it).
 *
 *      A 30-minute TWAP window is used: long enough that a single-block flash swap
 *      or a momentary liquidity withdrawal cannot move it, short enough to track
 *      genuine ETH price moves within a liquidation's lifetime.
 *
 *      The feed is independent of the V4 pool the hook circuit-breaks against,
 *      which is what keeps the V4-spot-vs-TWAP comparison meaningful.
 */
contract EthTwapFeed is IAggregatorV3 {
    /// @dev Max allowed |TWAP - Chainlink ETH/USD| in bps of the anchor.
    uint256 internal constant MAX_ANCHOR_DEVIATION_BPS = 200;
    /// @dev An anchor that has not published in this long is treated as dead.
    uint256 internal constant MAX_ANCHOR_AGE = 7 days;

    /// @notice Uniswap V3 WETH/USDC pool used for the TWAP.
    IUniswapV3Pool public immutable pool;
    /// @notice TWAP window in seconds.
    uint32 public immutable window;
    /// @notice USDC (may be token0 or token1 of the pool).
    address public immutable usdc;
    /// @notice WETH (the other pool token).
    address public immutable weth;
    /// @notice [AUDIT S12-04] Independent Chainlink ETH/USD cross-check.
    ///         `address(0)` disables the check (not recommended).
    address public immutable ethUsdAnchor;
    /// @notice [AUDIT S12-05] Chainlink L2 sequencer uptime feed.
    ///         `address(0)` skips the gate.
    address public immutable sequencerUptimeFeed;

    error BadPool();
    error ZeroAnswer();
    error Unsupported();

    /// @param pool_                Uniswap V3 WETH/USDC pool.
    /// @param window_              TWAP window in seconds.
    /// @param usdc_                USDC address, validated against the pool.
    /// @param weth_                WETH address, validated against the pool.
    /// @param ethUsdAnchor_        Chainlink ETH/USD cross-check (0 = disabled).
    /// @param sequencerUptimeFeed_ L2 sequencer uptime feed (0 = disabled).
    constructor(
        address pool_,
        uint32 window_,
        address usdc_,
        address weth_,
        address ethUsdAnchor_,
        address sequencerUptimeFeed_
    ) {
        if (pool_ == address(0) || window_ == 0) revert BadPool();
        IUniswapV3Pool p = IUniswapV3Pool(pool_);
        // Fail loudly at deploy time unless the pool is exactly {USDC, WETH}. Either
        // orientation is accepted so the same adapter serves Unichain (token0=USDC)
        // and Base (token0=WETH), where address sorting flips the pair.
        address t0 = p.token0();
        address t1 = p.token1();
        if (!((t0 == usdc_ && t1 == weth_) || (t0 == weth_ && t1 == usdc_))) revert BadPool();
        pool = p;
        window = window_;
        usdc = usdc_;
        weth = weth_;
        ethUsdAnchor = ethUsdAnchor_;
        sequencerUptimeFeed = sequencerUptimeFeed_;
    }

    // ─── AggregatorV3Interface ────────────────────────────────────────────────

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function description() external pure returns (string memory) {
        return "ETH/USD (Uniswap V3 TWAP, USDC-anchored)";
    }

    function version() external pure returns (uint256) {
        return 1;
    }

    function getRoundData(uint80) external pure returns (uint80, int256, uint256, uint256, uint80) {
        revert Unsupported();
    }

    /// @inheritdoc IAggregatorV3
    /// @dev [AUDIT S12-04] `updatedAt`/`startedAt` are the newest pool observation
    ///      timestamp: the answer is derived from that observation, so it can
    ///      never claim to be fresher than the market data behind it.
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        SequencerGuard.requireSequencerUp(sequencerUptimeFeed);

        (uint256 answer18, uint256 observedAt) = _priceWithTimestamp();
        if (answer18 == 0 || observedAt == 0) revert ZeroAnswer();

        roundId = uint80(block.number);
        answer = int256(answer18);
        startedAt = observedAt;
        updatedAt = observedAt;
        answeredInRound = roundId;
    }

    // ─── Pricing ──────────────────────────────────────────────────────────────

    /// @notice ETH price in USD, 18 decimals (USDC per WETH, USDC == $1).
    /// @return price18 0 when the TWAP is unavailable or disagrees with the anchor.
    function ethPerUsd18() public view returns (uint256 price18) {
        (price18,) = _priceWithTimestamp();
    }

    /// @notice ETH price in USD plus the timestamp of the observation it uses.
    function ethPerUsd18WithTimestamp() public view returns (uint256 price18, uint256 observedAt) {
        return _priceWithTimestamp();
    }

    function _priceWithTimestamp() internal view returns (uint256 price18, uint256 observedAt) {
        (uint256 price, uint256 lastObsTs) =
            V3TwapMath.consultUsdcPerWeth18WithTimestamp(address(pool), window, usdc, weth);
        if (price == 0 || lastObsTs == 0) return (0, 0);
        if (!_agreesWithAnchor(price)) return (0, 0);
        return (price, lastObsTs);
    }

    /// @dev [AUDIT S12-04] Reject the derived price when the real ETH/USD feed
    ///      disagrees by more than `MAX_ANCHOR_DEVIATION_BPS`. Once configured, a
    ///      missing, dead or incomplete anchor fails closed: the anchor is the only
    ///      independent check on the single V3 pool.
    function _agreesWithAnchor(uint256 derived) internal view returns (bool) {
        address anchor = ethUsdAnchor;
        if (anchor == address(0)) return true;

        (uint80 roundId, int256 answer,, uint256 updatedAt, uint80 answeredIn) =
            IAggregatorV3(anchor).latestRoundData();
        if (answer <= 0) return false;
        if (answeredIn < roundId) return false;
        if (updatedAt == 0 || updatedAt > block.timestamp) return false;
        if (block.timestamp - updatedAt > MAX_ANCHOR_AGE) return false;

        uint256 anchor18 = _to18(anchor, uint256(answer));
        if (anchor18 == 0) return false;
        uint256 diff = derived > anchor18 ? derived - anchor18 : anchor18 - derived;
        return (diff * 10_000) / anchor18 <= MAX_ANCHOR_DEVIATION_BPS;
    }

    /// @dev Normalise a Chainlink answer to 18 decimals (8-dec on Base, 18-dec on
    ///      some other chains), so the comparison is unit-correct.
    function _to18(address feed, uint256 value) internal view returns (uint256) {
        uint8 d = IAggregatorV3(feed).decimals();
        if (d == 18) return value;
        return d < 18 ? value * (10 ** (18 - uint256(d))) : value / (10 ** (uint256(d) - 18));
    }
}
