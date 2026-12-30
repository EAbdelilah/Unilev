// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IUniswapV3Pool} from "../interfaces/IUniswapV3.sol";
import {FullMath} from "../../lib/v4-core/src/libraries/FullMath.sol";
import {V3TwapMath} from "./libraries/V3TwapMath.sol";
import {SequencerGuard} from "./libraries/SequencerGuard.sol";

interface IAggregatorV3 {
    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title UsdcTwapFeed
/// @notice Chainlink-AggregatorV3Interface-compatible adapter that prices USDC/USD
///         from a Uniswap V3 USDC/WETH time-weighted average price, scaled by the
///         Chainlink ETH/USD feed.
/// @dev Why this exists: Unichain's native Chainlink USDC/USD feed is a *Reference*
///      product with a ~1 day heartbeat, so it is routinely 20+ hours old.
///      `PriceFeed.MAX_ORACLE_AGE` is 3600 (1h) -- tightened on purpose as a
///      security fix -- so that feed can essentially never satisfy the staleness
///      bound and `getTwapPrice(USDC)` returns 0, which makes the hook revert
///      `TwapNotConfigured()` for every USDC pair. Rather than loosening the
///      staleness policy or disabling `requireTwapOracle`, this adapter supplies a
///      genuinely fresh, *independent* USDC price:
///
///        USDC/USD = (V3 USDC/WETH TWAP) * (Chainlink ETH/USD)
///
///      The ETH/USD leg keeps a Chainlink anchor, so this is not a pure DEX price.
///      It stays independent of the V4 pool the hook is checking, which is what
///      makes the V4-spot-vs-TWAP circuit breaker in `EswapMarginHook` meaningful
///      (feeding it the V4 spot itself would make the check tautological).
///
///      [AUDIT S12-04] Three defences replace the old "one pool + fabricated
///      freshness" design:
///
///      1. TRUTHFUL TIMESTAMPS. `latestRoundData().updatedAt` is the timestamp of
///         the newest pool observation the TWAP leans on (the last price-moving
///         write), not `block.timestamp`. A pool that has not traded for hours
///         now reports that age, so `PriceFeed`'s staleness bound actually fires
///         instead of being structurally unable to.
///      2. INDEPENDENT ANCHOR. When `usdcUsdAnchor` is configured (the real
///         Chainlink USDC/USD feed), every read must agree with it to within
///         `MAX_ANCHOR_DEVIATION_BPS`; otherwise the feed returns "no price"
///         (fail closed). The V3 leg is therefore cross-checked against a source
///         that is not the pool itself, so a manipulated TWAP cannot silently
///         re-price every USDC-margined position.
///      3. HARD PEG BAND. The derived answer must sit inside
///         `MIN_PEG_PRICE..MAX_PEG_PRICE` (0.90..1.10). A genuine USDC depeg
///         moves BOTH the V3 leg and the anchor, so the divergence check alone
///         cannot catch it; the band halts the venue instead of valuing
///         collateral at a broken peg.
///
///      [AUDIT S12-05] The adapter also enforces the L2 sequencer-uptime gate via
///      the shared `SequencerGuard`, so it cannot price anything while the
///      sequencer is down or inside the post-restart grace period. Passing
///      `sequencerUptimeFeed_ == address(0)` skips the gate for chains that do not
///      publish an uptime feed (e.g. Unichain at the time of writing).
///
///      Safety notes:
///      - The TWAP is windowed (default 30 min) and is the arithmetic mean of the
///        pool's cumulative `sqrtPriceX96` at `windowAgo` and at `now`, following
///        Uniswap's own `consult` convention. A time-weighted average cannot be
///        moved by a single-block flash swap, only sustained flow.
///      - `setAnswerBounds` on the `PriceFeed` remains an additional depeg
///        backstop; configure a band (e.g. 0.90 .. 1.10).
///      - The 0.05% V3 tier on Base (0.30% on Unichain) is used because it is the
///        deepest USDC/WETH pool there. Feed the constructor the deepest pool that
///        actually exists on the target chain; a thin pool is manipulable even
///        through a TWAP.
contract UsdcTwapFeed is IAggregatorV3 {
    /// @dev Max allowed |TWAP x ETH/USD - Chainlink USDC/USD| in bps of the anchor.
    ///      200 bps is far wider than normal stablecoin basis (a few bps) but far
    ///      narrower than any manipulation that could move a 30-minute TWAP enough
    ///      to matter, so it fails closed on manipulation without false positives.
    uint256 internal constant MAX_ANCHOR_DEVIATION_BPS = 200;
    /// @dev Hard stablecoin peg band. A real depeg beyond this halts the venue.
    uint256 internal constant MIN_PEG_PRICE = 0.90e18;
    uint256 internal constant MAX_PEG_PRICE = 1.10e18;
    /// @dev An anchor that has not published in this long is treated as dead.
    uint256 internal constant MAX_ANCHOR_AGE = 7 days;

    /// @notice Uniswap V3 USDC/WETH pool used for the TWAP.
    IUniswapV3Pool public immutable pool;
    /// @notice Chainlink ETH/USD feed (fresh; used to anchor the V3 ratio to USD).
    address public immutable ethUsdFeed;
    /// @notice TWAP window in seconds.
    uint32 public immutable window;
    /// @notice USDC (may be token0 or token1 of the pool).
    address public immutable usdc;
    /// @notice WETH (the other pool token).
    address public immutable weth;
    /// @notice Max age (seconds) accepted for the Chainlink ETH/USD answer. Set at
    ///         deploy to at least that feed's heartbeat; a stale answer yields 0.
    uint256 public immutable maxEthFeedAge;
    /// @notice [AUDIT S12-04] Independent Chainlink USDC/USD cross-check.
    ///         `address(0)` disables the check (chains with no USDC/USD feed).
    address public immutable usdcUsdAnchor;
    /// @notice [AUDIT S12-05] Chainlink L2 sequencer uptime feed.
    ///         `address(0)` skips the gate (chains with no uptime feed).
    address public immutable sequencerUptimeFeed;

    error BadPool();
    error ZeroAnswer();
    error Unsupported();

    /// @param pool_               Uniswap V3 USDC/WETH pool.
    /// @param ethUsd_             Chainlink ETH/USD aggregator.
    /// @param window_             TWAP window in seconds (e.g. 1800).
    /// @param usdc_               USDC address, validated against the pool.
    /// @param weth_               WETH address, validated against the pool.
    /// @param maxEthFeedAge_      Max accepted age of the ETH/USD answer, seconds.
    /// @param usdcUsdAnchor_      Chainlink USDC/USD cross-check (0 = disabled).
    /// @param sequencerUptimeFeed_ L2 sequencer uptime feed (0 = disabled).
    constructor(
        address pool_,
        address ethUsd_,
        uint32 window_,
        address usdc_,
        address weth_,
        uint256 maxEthFeedAge_,
        address usdcUsdAnchor_,
        address sequencerUptimeFeed_
    ) {
        if (pool_ == address(0) || ethUsd_ == address(0) || window_ == 0 || maxEthFeedAge_ == 0) revert BadPool();
        maxEthFeedAge = maxEthFeedAge_;
        IUniswapV3Pool p = IUniswapV3Pool(pool_);
        // Fail loudly at deploy time unless the pool is exactly {USDC, WETH}. Either
        // orientation is accepted so the same adapter serves Unichain (token0=USDC)
        // and Base (token0=WETH), where address sorting flips the pair.
        address t0 = p.token0();
        address t1 = p.token1();
        if (!((t0 == usdc_ && t1 == weth_) || (t0 == weth_ && t1 == usdc_))) revert BadPool();
        pool = p;
        ethUsdFeed = ethUsd_;
        window = window_;
        usdc = usdc_;
        weth = weth_;
        usdcUsdAnchor = usdcUsdAnchor_;
        sequencerUptimeFeed = sequencerUptimeFeed_;
    }

    // ─── AggregatorV3Interface ────────────────────────────────────────────────

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function description() external pure returns (string memory) {
        return "USDC/USD (Uniswap V3 TWAP x Chainlink ETH/USD)";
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
    ///      never claim to be fresher than the market data behind it. `roundId`
    ///      stays tied to the block so `answeredInRound >= roundId` holds.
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

    /// @notice USDC price in USD, 18 decimals (0 = no usable price).
    function usdcPerUsd18() public view returns (uint256 price18) {
        (price18,) = _priceWithTimestamp();
    }

    /// @notice USDC price in USD plus the timestamp of the observation it uses.
    function usdcPerUsd18WithTimestamp() public view returns (uint256 price18, uint256 observedAt) {
        return _priceWithTimestamp();
    }

    /// @dev Composes the two legs, then applies the peg band and the independent
    ///      anchor cross-check. Every failure is "no price" (0), never a revert,
    ///      so an unhealthy oracle degrades `PriceFeed` instead of bricking the
    ///      caller.
    function _priceWithTimestamp() internal view returns (uint256 price18, uint256 observedAt) {
        (uint256 usdcPerWeth18, uint256 lastObsTs) =
            V3TwapMath.consultUsdcPerWeth18WithTimestamp(address(pool), window, usdc, weth);
        // Zero price or zero age source => no usable TWAP.
        if (usdcPerWeth18 == 0 || lastObsTs == 0) return (0, 0);

        (uint256 ethUsd18, uint256 ethUpdatedAt) = _ethUsd18();
        if (ethUsd18 == 0 || ethUpdatedAt == 0) return (0, 0);

        // 1 WETH = usdcPerWeth18 USDC and 1 WETH = ethUsd18 USD, therefore
        //     USD per USDC = ethUsd18 / usdcPerWeth18.
        // This is a DIVISION, not a product: multiplying would yield ~7.2e24
        // instead of ~1.0e18. Both legs are 18-dec.
        price18 = FullMath.mulDiv(ethUsd18, 1e18, usdcPerWeth18);

        // Defence 3: hard peg band (catches a genuine depeg that also moves the
        // anchor, which the divergence check below cannot see).
        if (price18 < MIN_PEG_PRICE || price18 > MAX_PEG_PRICE) return (0, 0);

        // Defence 2: independent anchor cross-check.
        if (!_agreesWithAnchor(price18)) return (0, 0);

        // Report the oldest component timestamp so staleness cannot be masked.
        observedAt = lastObsTs < ethUpdatedAt ? lastObsTs : ethUpdatedAt;
        return (price18, observedAt);
    }

    /// @dev Chainlink ETH/USD leg, normalised to 18 decimals; 0 if stale,
    ///      incomplete, non-positive or future-dated.
    function _ethUsd18() internal view returns (uint256, uint256) {
        (uint80 roundId, int256 ethUsd,, uint256 updatedAt, uint80 answeredIn) =
            IAggregatorV3(ethUsdFeed).latestRoundData();
        if (ethUsd <= 0) return (0, 0);
        if (answeredIn < roundId) return (0, 0);
        // A future `updatedAt` must not underflow into "fresh".
        if (updatedAt == 0 || updatedAt > block.timestamp) return (0, 0);
        if (block.timestamp - updatedAt > maxEthFeedAge) return (0, 0);
        return (_to18(ethUsdFeed, uint256(ethUsd)), updatedAt);
    }

    /// @dev [AUDIT S12-04] Reject the derived price when the real USDC/USD feed
    ///      disagrees by more than `MAX_ANCHOR_DEVIATION_BPS`. A missing, dead or
    ///      incomplete anchor fails closed once one is configured, because the
    ///      whole point of the anchor is that the V3 leg is not trusted alone.
    function _agreesWithAnchor(uint256 derived) internal view returns (bool) {
        address anchor = usdcUsdAnchor;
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
        return FullMath.mulDiv(diff, 10_000, anchor18) <= MAX_ANCHOR_DEVIATION_BPS;
    }

    /// @dev Normalise a Chainlink answer to 18 decimals. Base's USDC/USD and
    ///      ETH/USD are 8-dec, Unichain's ETH/USD is 18-dec, so the raw answer
    ///      must never be assumed to be 18-dec.
    function _to18(address feed, uint256 value) internal view returns (uint256) {
        uint8 d = IAggregatorV3(feed).decimals();
        if (d == 18) return value;
        return d < 18 ? value * (10 ** (18 - uint256(d))) : value / (10 ** (uint256(d) - 18));
    }
}
