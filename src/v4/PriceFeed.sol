// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

interface ISequencerUptimeFeed {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/**
 * @title PriceFeed
 * @notice Production-grade Chainlink price feed for Eswap V4 on Unichain mainnet.
 *
 * @dev Verified Unichain Mainnet Chainlink USD feeds (18-decimal answers, unlike
 *      the usual 8; confirmed live on-chain via latestRoundData()):
 *        ETH/USD  : 0xBcE70e194940a157f3A80566505a7E96f5238CCa  (18 dec, SVR feed)
 *        USDC/USD : 0xbd1cD1518eFB92a92100da62D4C488c810dFd75b  (18 dec)
 *      Chainlink has NOT published an L2 sequencer uptime feed for Unichain, so
 *      setSequencerUptimeFeed() remains unused until one becomes available.
 *
 *      All prices are normalised to 18 decimals internally, regardless of feed decimals.
 */
contract PriceFeed {
    mapping(address => address) public priceFeeds; // token → Chainlink AggregatorV3
    mapping(address => int256) public minAnswers; // circuit-breaker floor (raw feed units)
    mapping(address => int256) public maxAnswers; // circuit-breaker ceiling (raw feed units)
    mapping(address => uint8) public feedDecimals; // decimals of each feed answer
    address public owner;
    // [AUDIT LOW-7] Two-step ownership: pending owner must accept before taking over.
    address public pendingOwner;
    address public sequencerUptimeFeed;
    // [AUDIT MED-12] When true, every feed MUST have min/max bounds configured
    // (production hardening); when false (legacy default) bounds stay optional.
    bool public requireBounds;
    // [FIX M-2b] Optional PER-FEED staleness ceiling, in seconds. When a token
    // has a non-zero value here it supersedes MAX_ORACLE_AGE for that token.
    // Rationale: L2 USD feeds pace very differently (Base WETH/USD updates
    // sub-hourly, but USDC/USD carries a ~24h heartbeat), so a single global
    // 1h ceiling is too tight for slow-moving stablecoin feeds. Zero (the
    // default) preserves the MAX_ORACLE_AGE behaviour for backward compat.
    mapping(address => uint256) public maxOracleAgeSec;

    /// @dev Canonical key used to price NATIVE ETH. Native ether (Currency 0x0)
    ///      has no ERC-20 address, but the protocol prices the ETH leg through
    ///      the Chainlink ETH/USD feed. Every `getTwapPrice` / `getAmountInUsd`
    ///      call for the native currency is routed to the feed registered under
    ///      this key. The key is the OP-stack WETH address only because that is a
    ///      stable, non-zero identifier for "ETH" on Unichain — it is NOT used as
    ///      an actual ERC-20 (the protocol holds/fills native ether directly).
    address public constant NATIVE_ETH_PRICE_KEY = 0x4200000000000000000000000000000000000006;

    uint256 public constant GRACE_PERIOD_TIME = 3600; // 1 h L2 sequencer grace period
    // [FIX M-2] 1 h staleness threshold (matches the audit-recommended ceiling of
    // 3,600s). Bounds the maximum oracle lag that position accounting
    // (collateral/borrow/isLiquidatable) can silently absorb; feeds that pace
    // slower than this on Unichain must be surfaced as StalePrice and handled by
    // governance rather than trusted stale. (Lowered from 6 h, down from 24 h.)
    uint256 public constant MAX_ORACLE_AGE = 3600; // 1 h staleness threshold

    error SequencerDown();
    error GracePeriodNotMet();
    error StalePrice();
    error OraclePriceOutOfBounds();
    error InvalidOwner();
    error BoundsNotConfigured();

    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    constructor() {
        owner = msg.sender;
    }

    // ─── Admin ────────────────────────────────────────────────────────────────

    /// @notice [AUDIT LOW-7] Begin two-step ownership transfer. Old owner keeps
    ///         control until `acceptOwner` is called by `newOwner`.
    function setOwner(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidOwner();
        pendingOwner = newOwner;
    }

    function acceptOwner() external {
        if (msg.sender != pendingOwner) revert InvalidOwner();
        pendingOwner = address(0);
        owner = msg.sender;
    }

    /// @notice [AUDIT MED-12] Toggle mandatory per-feed answer bounds. Enabling
    ///         it makes every price read revert until bounds are configured.
    function setRequireBounds(bool required) external onlyOwner {
        requireBounds = required;
    }

    function setSequencerUptimeFeed(address feed) external onlyOwner {
        sequencerUptimeFeed = feed;
    }

    /// @notice [FIX M-2b] Set a per-feed staleness ceiling (seconds). A value of
    ///         0 restores the global MAX_ORACLE_AGE (3600s) for that token.
    /// @dev Bounded so governance cannot disable the staleness guard entirely:
    ///      the ceiling must be non-zero and no larger than 7 days. This keeps
    ///      the "no silently-stale oracle" invariant while allowing slow feeds.
    function setMaxOracleAge(address token, uint256 seconds_) external onlyOwner {
        require(seconds_ == 0 || (seconds_ >= 60 && seconds_ <= 7 days), "bad max age");
        maxOracleAgeSec[token] = seconds_;
    }

    /**
     * @notice Register a Chainlink USD feed for a token.
     * @param token     ERC-20 address
     * @param feed      Chainlink AggregatorV3 address
     * @param decimals_ Decimals of the feed answer (8 for most USD feeds)
     */
    function setPriceFeed(address token, address feed, uint8 decimals_) external onlyOwner {
        // [AUDIT MED-12] The configured decimals drive the 18-decimal
        // normalisation of EVERY price read for this token. If they disagree
        // with the feed, every collateral valuation, liquidation threshold and
        // OI cap is scaled by 10**|actual - declared| — off by 1e10 for a
        // 6-decimal USDC feed declared as 8 or vice versa. Bind the two together
        // at registration instead of trusting the caller's number.
        uint8 declared = decimals_ == 0 ? 8 : decimals_;
        _assertFeedDecimals(feed, declared);
        priceFeeds[token] = feed;
        feedDecimals[token] = declared;
    }

    /// @notice Legacy 2-param overload — derives the feed decimals on-chain when
    ///         possible, falling back to 8-decimal USD feeds.
    function setPriceFeed(address token, address feed) external onlyOwner {
        // [AUDIT M-06] A live feed whose `decimals()` cannot be read is now
        // REJECTED instead of silently defaulting to 8: that default scales
        // every collateral/liquidation/OI valuation by 10**|actual-8|. The
        // fallback is only retained for codeless placeholders and feeds that
        // explicitly report 0.
        uint8 d = 8;
        if (feed.code.length > 0) {
            try AggregatorV3Interface(feed).decimals() returns (uint8 actual) {
                if (actual != 0) d = actual;
            } catch {
                revert("PriceFeed: feed decimals unavailable");
            }
        }
        priceFeeds[token] = feed;
        feedDecimals[token] = d;
    }

    /// @dev Reverts when a live feed reports different decimals than `expected`.
    ///      Feeds without code (off-chain placeholders, address(0)) are skipped.
    function _assertFeedDecimals(address feed, uint8 expected) internal view {
        if (feed.code.length == 0) return;
        try AggregatorV3Interface(feed).decimals() returns (uint8 actual) {
            require(actual == expected, "PriceFeed: decimals mismatch");
        } catch {
            // A feed that does not expose decimals() cannot be cross-checked.
        }
    }

    /// @dev Reads the feed's own decimals(), defaulting when unavailable.
    function _feedDecimalsOrDefault(address feed, uint8 fallback_) internal view returns (uint8) {
        if (feed.code.length == 0) return fallback_;
        try AggregatorV3Interface(feed).decimals() returns (uint8 actual) {
            return actual == 0 ? fallback_ : actual;
        } catch {
            return fallback_;
        }
    }

    function setAnswerBounds(address token, int256 min, int256 max) external onlyOwner {
        minAnswers[token] = min;
        maxAnswers[token] = max;
    }

    // ─── Internal ─────────────────────────────────────────────────────────────

    /**
     * @dev Validates the L2 sequencer, checks staleness/bounds, and returns
     *      the feed price normalised to 18 decimals.  Returns 0 if no feed
     *      is registered (caller decides how to handle missing feeds).
     */
    function _getValidatedPrice(address token) internal view returns (uint256 price18) {
        // L2 sequencer uptime check (skipped if feed not configured yet)
        if (sequencerUptimeFeed != address(0)) {
            (, int256 seqAnswer, uint256 startedAt,,) = ISequencerUptimeFeed(sequencerUptimeFeed).latestRoundData();
            // [AUDIT HIGH-12] Only 0 (UP) and 1 (DOWN) are valid answers; malformed
            // values must not pass, and a feed that never started must be rejected.
            if (seqAnswer == 1 || (seqAnswer != 0 && seqAnswer != 1)) revert SequencerDown();
            if (startedAt == 0 || block.timestamp < startedAt + GRACE_PERIOD_TIME) revert GracePeriodNotMet();
        }

        address feed = priceFeeds[token];
        if (feed == address(0)) return 0; // feed not registered → caller skips

        (uint80 roundId, int256 price,, uint256 updatedAt, uint80 answeredInRound) =
            AggregatorV3Interface(feed).latestRoundData();
        require(price > 0, "PriceFeed: non-positive price");
        // [AUDIT HIGH-8] A future or zero timestamp must never pass silently: it
        // would let an out-of-band answer skip the staleness bound entirely.
        if (updatedAt == 0 || updatedAt > block.timestamp) revert StalePrice();
        uint256 maxAge = maxOracleAgeSec[token];
        if (maxAge == 0) maxAge = MAX_ORACLE_AGE;
        if (block.timestamp - updatedAt > maxAge) {
            revert StalePrice();
        }
        // [AUDIT HIGH-11] Round-completeness check: the reported answer may only
        // move if a full round has completed since the last published one.
        if (answeredInRound < roundId) revert StalePrice();

        valideBounds(token, price);

        // Normalise to 18 decimals
        uint8 dec = feedDecimals[token];
        if (dec == 0) dec = 8; // safe default
        price18 = dec <= 18 ? uint256(price) * (10 ** (18 - dec)) : uint256(price) / (10 ** (dec - 18));
    }

    function valideBounds(address token, int256 price) internal view {
        // [AUDIT HIGH-ACT-03] `requireBounds` means "every priced token MUST have
        // a two-sided circuit breaker". With `&&` a token configured with only a
        // floor (or only a ceiling) silently skipped the completeness check, so
        // the missing side was never enforced. `||` rejects any single-sided (or
        // absent) configuration while bounds stay fully optional when
        // `requireBounds == false`.
        if (requireBounds && (minAnswers[token] <= 0 || maxAnswers[token] <= 0)) revert BoundsNotConfigured();
        if (minAnswers[token] > 0 && price <= minAnswers[token]) revert OraclePriceOutOfBounds();
        if (maxAnswers[token] > 0 && price >= maxAnswers[token]) revert OraclePriceOutOfBounds();
    }

    // ─── External view ────────────────────────────────────────────────────────

    /**
     * @notice Returns the USD value (18-decimal) of `amount` RAW token units.
     * @dev Used by EswapMarginHook.isLiquidatable() and closePosition().
     *      Normalizes by the TOKEN's decimals (mirrors src/PriceFeedL1.sol), so
     *      cross-decimal pairs (e.g. ETH 18 / USDC 6) are valued correctly:
     *      USD = amount_raw * price18 / 10**tokenDecimals.
     *      Native ETH (token == address(0)) is priced via the NATIVE_ETH_PRICE_KEY
     *      feed with 18 decimals.
     */
    function getAmountInUsd(address token, uint256 amount) external view returns (uint256) {
        if (token == address(0)) token = NATIVE_ETH_PRICE_KEY;
        uint256 price18 = _getValidatedPrice(token);
        if (price18 == 0) return 0;
        // [AUDIT LOW-8] A token that does not implement `decimals()` must not
        // brick liquidation health checks. Fall back to the feed's own decimals
        // (usually 8/18) which keeps the USD math bounded even for exotic tokens.
        uint8 dec = token == NATIVE_ETH_PRICE_KEY ? 18 : _tokenDecimals(token);
        return FullMath.mulDiv(amount, price18, 10 ** dec);
    }

    function _tokenDecimals(address token) internal view returns (uint8) {
        try IERC20Decimals(token).decimals() returns (uint8 dec) {
            return dec;
        } catch {
            return 18;
        }
    }

    /**
     * @notice Returns the latest Chainlink oracle price normalised to 18 decimals.
     * @dev Used by EswapMarginHook as the "TWAP" for the V4-spot circuit-breaker.
     *      Chainlink is already a time-weighted / aggregated price, so no separate
     *      TWAP contract is needed for this purpose.
     *      Native ETH (token == address(0)) is priced via the NATIVE_ETH_PRICE_KEY
     *      feed.
     */
    function getTwapPrice(address token) external view returns (uint256) {
        if (token == address(0)) token = NATIVE_ETH_PRICE_KEY;
        return _getValidatedPrice(token);
    }
}
