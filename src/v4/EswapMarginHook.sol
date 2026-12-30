// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {BaseHook} from "./BaseHook.sol";
import {IPoolManager} from "./interfaces/IPoolManager.sol";
import {IHooks} from "./interfaces/IHooks.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "./types/PoolId.sol";
import {Currency} from "./types/Currency.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "./types/BeforeSwapDelta.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "./types/BalanceDelta.sol";
import {TransientStorage} from "./libraries/TransientStorage.sol";
import {HookFlags} from "./libraries/HookFlags.sol";
import {EswapMarginLib} from "./EswapMarginLib.sol";
import {EswapMarginHookLogic} from "./EswapMarginHookLogic.sol";
import {IPriceFeedLogic} from "./EswapMarginHookLogicStorage.sol";
import {EswapMarginHookLogic2} from "./EswapMarginHookLogic2.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {NativeTokens} from "./libraries/NativeTokens.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {IURC2} from "./interfaces/IURC2.sol";
import {IURC3} from "./interfaces/IURC3.sol";
import {IURC4} from "./interfaces/IURC4.sol";
import {IERC6909} from "./interfaces/IERC6909.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IPriceFeed {
    function getAmountInUsd(address token, uint256 amount) external view returns (uint256);
    function getTwapPrice(address token) external view returns (uint256);
}

/**
 * @title EswapMarginHook
 * @notice The "End-Game" V4 hook addressing TVL and User Acquisition via:
 * 1. EIP-1153 Flash Borrowing (Solves TVL bottleneck by utilizing AMM reserves)
 * 2. Treasury-Assisted Settlement (Enables multi-day 0% interest positions)
 * 3. Standardized URC Compliance (Solves User Acquisition via Solver/Aggregator routing)
 *
 * @dev SDIM execution model: the hook is a registry + ERC-6909 collateral
 *      custodian. No protocol vaults exist. An off-chain Solver physically
 *      settles the borrowed leg (margin x (leverage-1)) inside the router's
 *      unlock callback; the hook guarantees Solver repayment (principal + yield)
 *      via the on-chain `solverDebts` registry before the trader can withdraw.
 *      The PoolManager API is the REAL lib/v4-core ABI: extsload for the packed
 *      slot0, exttload for transient currency deltas, no-arg settle().
 */
contract EswapMarginHook is BaseHook, IURC2, IURC3, IURC4, IERC6909 {
    using PoolIdLibrary for PoolKey;
    using PoolIdLibrary for PoolId;
    using TransientStorage for bytes32;
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeERC20 for IERC20; // [FIX C-2]

    error NotPoolManager();
    error LeverageTooHigh();
    error NotAuthorizedPool();
    error InvalidHookAddress();
    error InsufficientInsuranceFund();
    error SlippageExceeded(uint256 received, uint256 minAmountOut);
    error InsufficientInsuranceFundForShortfall(uint256 shortfall, uint256 available);
    error MaxLeverageExceeded();
    error CollateralTooLow();
    error SwapOutputZero();
    error RouterNotSet();
    error PositionExceedsSingleCap(uint256 tradeOI, uint256 maxSingleOI);
    error OpenInterestExceedsCapacity(uint256 newTotalOI, uint256 maxTotalOI);
    error NotOwner();
    error ZeroAddress();
    /// @dev [EIP-3860] A logic contract address was supplied with no runtime
    ///      code (EOA, undeployed, or self-destructed). Deploying the logic
    ///      contracts inline used to make this structurally impossible.
    error LogicNotDeployed();
    /// @dev [EIP-3860] A supplied logic contract is bound to a different
    ///      PoolManager than this hook. Its delegatecall'd logic reads
    ///      `manager` from ITS OWN immutable, so a mismatch would silently
    ///      route every settlement through the wrong PoolManager.
    error LogicManagerMismatch();
    error PositionAlreadyOpen();
    error PositionAlreadyHasSolver(address existing);
    error ReentrantSwap();
    error NoActivePosition();
    error FeeTooHigh();
    error BpsTooHigh();
    error InvalidLeverageRange();
    error Unauthorized();
    error ExtttloadFailed();
    error TwapManipulated();
    error TwapNotConfigured();
    error TreasuryNotSet();
    error InsufficientProtocolFees(uint256 requested, uint256 available);
    error ERC6909InsufficientBalance();
    error ERC6909InsufficientAllowance();
    error UnsupportedFeature();
    error InvalidStandardPoolKey();
    // [AUDIT CRIT-04] Mirrors EswapMarginHookLogicStorage: a partial liquidation
    // whose surviving position would still be liquidatable is rejected.
    error PartialLiquidationLeavesUnhealthyPosition();
    error InvalidBoughtCurrency();
    error InsufficientResidue(uint256 requested, uint256 available);
    error ZeroSweepRecipient();
    error ZeroAmount();
    error NoBadDebt();
    error EmergencyPaused();
    // [AUDIT F-05] Neither a live oracle read nor a cached mark is available.
    error OraclePriceUnavailable();

    /// @dev First-word tag of self-wrapped `deployCollateral` unlock payloads.
    ///      Must match the constant in EswapMarginHookLogic.
    uint256 private constant DEPLOY_TAG = uint256(keccak256("DEPLOY_COLLATERAL"));
    // [P1#6] Self-wrapped unlock tags for insurance LP staking. Must match the
    //      constants in EswapMarginHookLogic.

    event BaseCurrencySet(PoolId indexed poolId, Currency currency);
    event TradingPairRegistered(PoolId indexed poolId, Currency base, PoolKey standardKey);
    event AddressProtocolFeeSet(address indexed account, uint256 bps);
    event MultiPoolMarginOpened(
        PoolId indexed poolId, address indexed trader, uint8 leverage, uint256 marginAmount, uint256 boughtAmount
    );
    event ResidueSwept(Currency indexed currency, address indexed to, uint256 amount);
    event EmergencyPauseToggled(bool indexed paused);
    event BadDebtRecorded(Currency indexed currency, uint256 amount);
    event SolverFeeShareSet(uint256 bps);
    event SolverFeePendingRecorded(uint256 indexed positionId, Currency indexed currency, uint256 amount);
    event SolverFeeCredited(uint256 indexed positionId, address indexed solver, Currency indexed currency, uint256 amount);
    event SolverFeeClaimed(address indexed solver, Currency indexed currency, address indexed to, uint256 amount);
    event BadDebtRepaid(Currency indexed currency, uint256 amount);
    // [AUDIT HIGH-14] Emitted (via the delegatecall'd settlement logic) when a
    // close/liquidation settles with no solver-debt ledger but an outstanding
    // `pos.borrowedAmount`. Mirrored here so the hook's ABI exposes it.
    event SolverDebtFallbackUsed(PoolId indexed poolId, address indexed trader, uint256 borrowedAmount);
    event ConfigSet(ConfigParams params);
    event StandardPoolRequirementSet(bool required);

    modifier onlyPoolManager() {
        if (msg.sender != address(manager)) revert NotPoolManager();
        _;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyRouter() {
        if (msg.sender != router && msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyRouterOrManager() {
        if (msg.sender != router && msg.sender != address(manager)) revert Unauthorized();
        _;
    }

    struct Position {
        PoolId poolId;
        address trader;
        uint256 collateralAmount;
        uint256 borrowedAmount;
        uint8 leverage;
        bool isLong;
        uint160 liquidationSqrtPrice;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    mapping(PoolId => bool) public isAuthorizedPool;
    // V5: positionId-keyed (ERC-721 ownership). Rehypothecation removed.
    mapping(uint256 => Position) public positions;
    uint256 public nextPositionId;
    address public positionNft;
    mapping(PoolId => mapping(address => uint256)) public latestPositionId; // convenience
    mapping(PoolId => PoolKey) public standardPoolKeys;

    // Dynamic tracking of registered currencies for USD aggregate valuations
    mapping(Currency => bool) public isCurrencyRegistered;
    Currency[] public registeredCurrencies;

    mapping(address => mapping(uint256 => uint256)) public _claimBalances;
    mapping(address => mapping(address => mapping(uint256 => uint256))) public _allowances;
    mapping(address => mapping(address => bool)) public _isOperator;
    mapping(Currency => uint256) public totalCollateral;
    // Running USD-denominated aggregates for invariant/health views
    mapping(Currency => uint256) public totalBorrowedByToken;
    mapping(PoolId => uint160) public lastOraclePrice;
    // ERC-20 decimals per pool token. Unconfigured tokens default to 18.
    // Required by _checkV4SpotAgainstV3Twap to compare the V4 spot price against
    // the 18-decimal TWAP ratio for pools with non-18-decimal tokens (e.g. USDC).
    mapping(address => uint8) public tokenDecimals;

    // Base token ("what the trader is long/short") per authorized pool. Anchors the
    // `isLong` flag reported to consumers: `isLong == (collateral == baseCurrency)`.
    // When unset, defaults to currency0 to preserve the legacy convention where
    // zeroForOne=false (buying currency0) is a LONG. Uniswap V4 orders currencies
    // ascending by address, so on Unichain currency0=USDC and currency1=WETH; a
    // trader "long WETH" therefore buys currency1 and must have baseCurrency=WETH.
    mapping(PoolId => Currency) public baseCurrency;

    struct SolverDebt {
        address solver;
        uint256 principal;
        uint256 accumulatedYield;
    }

    // V5: positionId-keyed
    mapping(uint256 => mapping(address => SolverDebt)) public solverDebts;
    mapping(uint256 => address) public positionSolver;

    address public owner;
    address public router;
    IPriceFeed public immutable priceFeed;
    address public immutable hookLogic;

    // Insurance Fund for bad debt coverage during liquidations
    mapping(Currency => uint256) public insuranceFund;
    // Protocol fee revenue (separate from insurance fund)
    mapping(Currency => uint256) public protocolFees;
    address public treasury;
    uint256 public reserveFactor = 10; // 0.10% Protocol Fee (Mutable, default 10 basis points)
    // Per-trader protocol fee override in basis points. 0 = use the global
    // `reserveFactor` ("one fee for everyone"); a non-zero value gives that
    // specific address its own fee (VIP/partner/tiered pricing).
    mapping(address => uint256) public addressProtocolFeeBps;
    uint256 public totalOpenInterestUSD; // Dynamic tracker of total on-chain Open Interest in USD
    // [FIX M-1] Running USD-value tracker ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â avoids the O(n) currency-loop in beforeSwap on every trade
    uint256 public totalCollateralUSDRunning;
    // V5: positionId-keyed
    mapping(uint256 => uint256) public positionCollateralUSD;
    mapping(uint256 => uint256) public positionBorrowedUSD; // open-time borrowed USD for OI release
    // [FIX H-1] When true, revert if the TWAP oracle is not configured for the pool (set true in production)
    bool public requireTwapOracle;
    // Emergency pause: when true, all new position opens are blocked (close/liquidate/rebalance unaffected)
    bool public emergencyPaused;
    // Auto-unpause: emergency pause auto-expires after this timestamp (max 72h per toggle)
    uint256 public pauseExpiry;
    // [HIGH-03] Timestamp of the first pause in the current 72h window. Retained
    // across unpause/re-pause so the deadline cannot be reset indefinitely.
    uint256 public firstPauseTimestamp;
    uint256 public constant MAX_PAUSE_DURATION = 72 hours;

    // Mutable by owner ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â start at 800 bps (8%) to tolerate genuine market volatility
    // without false-tripping the TWAP circuit breaker and hurting aggregator success rate.
    uint160 public maxPriceSwingBps = 800;
    // Default maximum leverage. Can be overridden per-pool via setMaxLeverageForPool()
    // to offer higher leverage on deeper, more liquid pools.
    uint8 public defaultMaxLeverage = 5;

    struct ConfigParams {
        address treasury;
        address router;
        uint256 reserveFactor;
        uint160 maxPriceSwingBps;
        uint8 defaultMaxLeverage;
        bool requireTwapOracle;
    }
    // Per-pool leverage cap (0 = use defaultMaxLeverage)
    mapping(PoolId => uint8) public maxLeverageByPool;

    event MaxLeverageForPoolSet(PoolId indexed poolId, uint8 leverage);

    /// @notice Owner-only per-pool leverage override. `0` clears the override so
    ///         the pool falls back to `defaultMaxLeverage`. Bounds mirror the
    ///         default (2..20) validated in `configure`. [P2#9] provides the
    ///         setter the storage comment promised; read via `_maxLeverageForPool`.
    uint256 public constant LIQUIDATION_REWARD_BPS = 300; // 3% of recovered output routed to insurance fund
    uint256 public constant MIN_COLLATERAL = 0.01 ether;
    // USD-denominated collateral floor override (18-decimals, e.g. 200000 = $0.20).
    // When zero (default), the legacy raw-token MIN_COLLATERAL floor applies so all
    // existing tests and 1x flows behave identically. When set, beforeSwap and
    // getIndicativeQuote compare the margin's oracle USD value against this floor,
    // enabling micro-margin ($1-scale) solver test positions on live networks.
    uint256 public minCollateralUsd;

    bytes32 constant TRADER_BASE = keccak256("TRADER");
    bytes32 constant BORROW_BASE = keccak256("BORROW");
    bytes32 constant LEVERAGE_BASE = keccak256("LEVERAGE");

    function _getKey(bytes32 base, address trader) internal pure returns (bytes32) {
        return keccak256(abi.encode(base, trader));
    }

    /// @dev [EIP-3860 split] `_hookLogic` / `_hookLogic2` are DEPLOYED SEPARATELY
    ///      and passed in, rather than `new`-ed inline. Deploying them inline
    ///      put both children's initcode in this contract's initcode: 19,728 +
    ///      24,662 = 44,390 bytes on top of the hook's own code, producing a
    ///      68,676-byte initcode against the EIP-3860 49,152-byte limit, so the
    ///      hook was undeployable on any EVM enforcing initcode limits.
    ///
    ///      Wiring them as constructor arguments instead drops the initcode to
    ///      roughly the runtime size (~24 KB) and keeps `hookLogic` `immutable`
    ///      (a code constant read, not an SLOAD).
    ///
    ///      Deployment order is therefore: `EswapMarginHookLogic2` first, then
    ///      `EswapMarginHookLogic` (which takes the logic2 address), then this
    ///      hook.
    ///
    ///      The alternative considered ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â a one-time `initializeLogic()` owner
    ///      setter ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â was rejected because `logic2` lives in a storage layout
    ///      deliberately kept in lockstep with the delegatecall'd settlement
    ///      (see `logic2` below), and because it would leave a window in which a
    ///      live hook has null logic. Constructor arguments are atomic.
    constructor(
        IPoolManager _manager,
        IPriceFeed _priceFeed,
        address _hookLogic,
        address _hookLogic2,
        address initialOwner
    ) BaseHook(_manager) {
        if (initialOwner == address(0)) revert ZeroAddress();
        if (_hookLogic == address(0) || _hookLogic2 == address(0)) revert ZeroAddress();
        if (_hookLogic == _hookLogic2) revert ZeroAddress();
        if (_hookLogic.code.length == 0 || _hookLogic2.code.length == 0) revert LogicNotDeployed();
        // The delegatecall'd logic reads `manager` from its own immutable, so a
        // mismatch would route every settlement through a foreign PoolManager.
        if (address(EswapMarginHookLogic(payable(_hookLogic)).manager()) != address(_manager)) {
            revert LogicManagerMismatch();
        }
        if (address(EswapMarginHookLogic2(payable(_hookLogic2)).manager()) != address(_manager)) {
            revert LogicManagerMismatch();
        }
        priceFeed = _priceFeed;
        owner = initialOwner;
        insuranceCoverageBps = 10_000;
        solverFeeShareBps = 5000; // V5 default: 50% of protocol fee earned on open goes to financing solver (pull-claim)
        if (uint160(address(this)) & getHookFlags() != getHookFlags()) revert InvalidHookAddress();
        hookLogic = _hookLogic;
        logic2 = _hookLogic2;
    }

    /**
     * @notice Reads the REAL packed slot0 of a pool from the PoolManager via
     *         extsload. `_pools[id].slot0` lives at the mapping slot
     *         keccak256(abi.encode(id, uint256(0))) and packs
     *         sqrtPriceX96 (low 160) | tick (160..184) | protocolFee (184..200)
     *         | lpFee (200..224) ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â exactly as Pool.State.slot0 in lib/v4-core.
     */
    function _slot0(PoolId id)
        internal
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint16 protocolFee, uint24 lpFee)
    {
        bytes32 slot0Slot = keccak256(abi.encode(PoolId.unwrap(id), uint256(0)));
        (bool success, bytes memory data) =
            address(manager).staticcall(abi.encodeWithSignature("extsload(bytes32)", slot0Slot));
        if (!success) revert ExtttloadFailed();
        bytes32 raw = abi.decode(data, (bytes32));
        sqrtPriceX96 = uint160(uint256(raw));
        tick = int24(int256(uint256(raw) >> 160));
        protocolFee = uint16(uint256(raw) >> 184);
        lpFee = uint24(uint256(raw) >> 200);
    }

    /**
     * @notice Reads a transient currency delta via exttload. Mirrors the REAL
     *         CurrencyDelta._computeSlot: keccak256(abi.encodePacked(target, currency)).
     */
    function _currencyDelta(address locker, Currency currency) internal view returns (int256) {
        bytes32 slot = keccak256(abi.encodePacked(locker, Currency.unwrap(currency)));
        // Low-level call: solc 0.8.28 via-ir fails to resolve the `extttload` member
        // on IPoolManager when the contract name matches the source file name, so
        // route around it. Selector matches IExttload.extttload(bytes32).
        (bool success, bytes memory data) =
            address(manager).staticcall(abi.encodeWithSignature("extttload(bytes32)", slot));
        if (!success) revert ExtttloadFailed();
        return int256(uint256(abi.decode(data, (bytes32))));
    }


    /// @notice [FIX M-9] When true, close/liquidation/rebalance unwind swaps may
    ///         only run against a configured standard (deep) pool.
    /**
     * @notice Configures the ERC-20 decimals for a pool token.
     * @dev Required for pools containing non-18-decimal tokens (e.g. 6-decimal USDC)
     *      so the V4-spot vs V3-TWAP circuit breaker compares like-for-like prices.
     *      Unconfigured tokens are assumed to be 18 decimals.
     */
    /// @notice Fraction of a collateral band's width that price may consume from
    ///         the collateral side before rebalancePosition re-centers an
    ///         IN-RANGE band, in bps of band width. 2500 = 25%. Prevents the
    ///         stuck window where a sweep converts most of the collateral into
    ///         the debt currency while rebalance waits for full band exit.
    uint256 public bandConsumptionTriggerBps = 2500;

    event BandConsumptionTriggerSet(uint256 oldBps, uint256 newBps);

    // --- Open-interest risk caps (aggregator-friendly sizing) --------------
    // Per-trade and aggregate OI limits as fractions of tracked collateral
    // TVL, applied to leveraged (>1x) opens. Defaults preserve the original
    // hardcoded 2% / 15% / $100k-floor behavior. The preview views below
    // expose live capacity so routers can size orders BEFORE routing instead
    // of discovering the caps by revert.

    uint256 public maxSingleOIBps = 200;
    uint256 public maxTotalOIBps = 1500;
    uint256 public oiCapTvlFloorUsd = 100000 ether;

    event OpenInterestCapsSet(uint256 maxSingleBps, uint256 maxTotalBps, uint256 tvlFloorUsd);

    /// @notice Toggles the emergency pause. When active, all new position opens
    ///         (beforeSwap margin mode + registerMarginOpen) are blocked.
    ///         Close, liquidate, and rebalance remain operational so existing
    ///         positions can be safely wound down.
    /// @dev [AUDIT MED-03] The 72 h auto-expiry is a hard cap on each continuous
    ///      pause: re-toggling `true` while ALREADY paused must NOT reset the
    ///      expiry clock, otherwise a compromised owner could extend the pause
    ///      forever one toggle at a time.
    /// @dev Checks emergency pause with auto-expiry. If paused but expired, auto-unpauses.
    function _checkEmergencyPause() internal {
        if (!emergencyPaused) return;
        if (block.timestamp >= pauseExpiry) {
            emergencyPaused = false;
            pauseExpiry = 0;
            return;
        }
        revert EmergencyPaused();
    }

    /// @notice Transfers hook ownership to a new address. Only callable by current owner.
    ///         Use with TimelockController for time-gated governance.
    /**
     * @notice Configures the base (underlying) token for a pool.
     * @dev Determines the meaning of the reported `isLong` flag: a position whose
     *      collateral is the base token is LONG, otherwise SHORT. Defaults to
     *      currency0 when unset. On Unichain (currency0=USDC, currency1=WETH) set
     *      this to WETH so "long WETH" positions report isLong=true.
     */
    /**
     * @notice Withdraws physically settled tokens from the Insurance Fund.
     */
    uint256 public insuranceWithdrawalCapBps = 5000; // 50% max per call
    uint256 public constant INSURANCE_WITHDRAWAL_COOLDOWN = 1 days;
    // [FIX C-7] Uncovered liquidation/close shortfall (insurance insufficient) is
    // recorded as protocol bad debt instead of bricking the position forever.
    // Declared AFTER insuranceWithdrawalCapBps to keep the storage layout in
    // lockstep with EswapMarginHookLogic (C-6).
    mapping(Currency => uint256) public badDebt;
    // [FIX M-9] When true, close/liquidation/rebalance unwind swaps require a
    // configured standard (deep) pool ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â no silent fallback to the accounting pool.
    bool public requireStandardPoolKey;
    // [FIX C-9] Per-currency cooldown for withdrawInsuranceFund (1 withdrawal/day).
    mapping(Currency => uint256) public lastInsuranceWithdrawal;

    // V5: solver fee share (percentage of protocol fee earned on open, pull-claim)
    uint256 public solverFeeShareBps; // default set in initialize/config; cap 10000
    mapping(address => mapping(uint256 => uint256)) internal solverFeeClaimable; // solver => currencyId => amount
    mapping(uint256 => uint256) public pendingSolverFee; // positionId => amount
    // [P2#8] Optional direct liquidator incentive: bps of the post-solver
    // liquidation surplus paid DIRECTLY to the liquidator (debt currency) before
    // the insurance credit/trader payout. Default 0 = insurance-only routing
    // (H-5b). [AUDIT HIGH-10] The 0 default is a DELIBERATE economics decision,
    // not an omission: the 3% LIQUIDATION_REWARD_BPS is always credited to the
    // insurance fund and liquidation liveness is provided by the team-operated
    // keeper, the solver (whose claim takes precedence over any payout), and ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â
    // when the owner opts in via setLiquidatorIncentiveBps ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â a direct bounty
    // that makes liquidations permissionless for external MEV/keeper bots.
    // Raising the default would transfer surplus out of the insurance fund /
    // trader payouts; owners deploying the protocol are expected to set a
    // non-zero value if they lack a first-party keeper.
    // Declared AFTER everything mirrored so the storage layout stays in lockstep
    // with EswapMarginHookLogic (read by the delegatecall'd settlement).
    uint256 public liquidatorIncentiveBps;
    // [EIP-170 split] Second logic contract (close/liquidation/rebalance family).
    // Written here in the constructor at the SAME relative slot appended to
    // EswapMarginHookLogicStorage, so EswapMarginHookLogic's fallback (running
    // against THIS hook's storage via delegatecall) reads the right address.
    address private logic2;
    // Mirrors EswapMarginHookLogicStorage (appended after `logic2`, same order).
    uint256 public insuranceCoverageBps;
    // V5: positionId-keyed
    // [AUDIT F-05/F-08] Mirror of EswapMarginHookLogicStorage's appended state.
    // `internal` on purpose: only the delegatecall'd logic reads/writes these, so
    // the hook needs the slots but not the auto-generated getters (byte budget).
    // [F-05] Cached oracle mark: price in the high 224 bits, timestamp in the
    // low 32 - one slot (one SSTORE/SLOAD) instead of two.
    mapping(address => uint256) internal cachedOracleMark;
    uint256 internal constant MAX_CACHED_PRICE_AGE = 4 hours;
    bytes32 private constant _HOOK_ENTERED_SLOT = keccak256("EswapMarginHook.reentrancy.guard");

    modifier nonReentrantHook() {
        if (_HOOK_ENTERED_SLOT.tload() != bytes32(0)) revert ReentrantSwap();
        _HOOK_ENTERED_SLOT.tstore(bytes32(uint256(1)));
        _;
        _HOOK_ENTERED_SLOT.tstore(bytes32(0));
    }
    mapping(address => mapping(Currency => uint256)) internal payoutCredits;
    mapping(address => address) internal payoutRedirect;
    /// @dev [AUDIT M-01] Mirror of EswapMarginHookLogicStorage's `pendingOwner`.
    ///      Appended last so the shared layout stays identical.
    address public pendingOwner;

    /// @dev [AUDIT S9-C01] Mirror of EswapMarginHookLogicStorage.payoutCreditsTotal.
    mapping(Currency => uint256) internal payoutCreditsTotal;
    // V5: monotonic source so a reopened position never reuses an epoch.
    // V5: the ACTUAL pool key a position was opened with, so accounting-only
    // pools (no standard execution pool registered) can still be valued,
    // closed and liquidated by positionId.
    mapping(PoolId => PoolKey) internal positionPoolKeys;
    // Solver-earned protocol-fee share (pending + claimable). Reserved out of
    // sweepable residue so the owner can never sweep what the solver is owed.
    mapping(Currency => uint256) internal solverFeesReserved;

    event InsuranceCoverageBpsSet(uint256 bps);

    /// @notice Share of an uncovered shortfall the insurance fund may cover (bps).
    /// @dev Arbitrary placeholder default of 10000 (full coverage, the prior behaviour).
    ///      Lower it to make the insurance fund cover only part of a shortfall.
    function setInsuranceCoverageBps(uint256 bps) external onlyOwner {
        if (bps > 10_000) revert BpsTooHigh();
        insuranceCoverageBps = bps;
        emit InsuranceCoverageBpsSet(bps);
    }

    event LiquidatorIncentiveSet(uint256 oldBps, uint256 newBps);


    function withdrawInsuranceFund(Currency currency, address to, uint256 amount) external onlyOwner nonReentrantHook {
        // [FIX C-9] Cooldown prevents repeated 50%-cap drains that could gut the
        // insurance backing between liquidations.
        if (block.timestamp < lastInsuranceWithdrawal[currency] + INSURANCE_WITHDRAWAL_COOLDOWN) {
            revert UnsupportedFeature();
        }
        lastInsuranceWithdrawal[currency] = block.timestamp;
        uint256 cap = (insuranceFund[currency] * insuranceWithdrawalCapBps) / 10000;
        if (amount > cap) revert UnsupportedFeature();
        insuranceFund[currency] -= amount;
        manager.unlock(abi.encode(currency, -SafeCast.toInt128(int256(amount)), true)); // Take from PM
        NativeTokens.transfer(currency, to, amount); // [FIX C-2] [FIX H-1] native-aware
    }

    /**
     * @notice Withdraws accumulated protocol fee revenue (reserve factor on each trade)
     *         to the configured treasury. Reverts until a treasury is set via setConfig.
     */
    function setPositionNft(address nft) external onlyOwner {
        if (nft == address(0)) revert ZeroAddress();
        positionNft = nft;
    }

    function setSolverFeeShareBps(uint256 bps) external onlyOwner {
        if (bps > 10000) revert BpsTooHigh();
        solverFeeShareBps = bps;
        emit SolverFeeShareSet(bps);
    }

    function solverFeeClaimableOf(address solver, Currency currency) external view returns (uint256) {
        return solverFeeClaimable[solver][uint256(uint160(Currency.unwrap(currency)))];
    }

    /// @notice Pull-claim solver protocol-fee share credited on position open.
    function claimSolverFee(Currency currency, uint256 amount, address to) external nonReentrantHook {
        if (to == address(0)) revert ZeroAddress();
        uint256 id = uint256(uint160(Currency.unwrap(currency)));
        uint256 available = solverFeeClaimable[msg.sender][id];
        if (amount > available) revert InsufficientProtocolFees(amount, available);
        solverFeeClaimable[msg.sender][id] = available - amount;
        solverFeesReserved[currency] -= amount;
        manager.unlock(abi.encode(currency, -SafeCast.toInt128(int256(amount)), true)); // Take from PM
        NativeTokens.transfer(currency, to, amount);
        emit SolverFeeClaimed(msg.sender, currency, to, amount);
    }

    function withdrawProtocolFee(Currency currency, uint256 amount) external onlyOwner nonReentrantHook {
        if (treasury == address(0)) revert TreasuryNotSet();
        if (protocolFees[currency] < amount) revert InsufficientProtocolFees(amount, protocolFees[currency]);
        protocolFees[currency] -= amount;
        manager.unlock(abi.encode(currency, -SafeCast.toInt128(int256(amount)), true)); // Take from PM
        NativeTokens.transfer(currency, treasury, amount); // [FIX C-2] [FIX H-1] native-aware
    }

    // ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ Protocol-Owned Residue Sweep ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬

    /**
     * @notice ERC6909 claim balance the hook physically holds inside the PoolManager.
     */
    function heldReserve(Currency currency) external view returns (uint256) {
        return manager.balanceOf(address(this), uint256(uint160(Currency.unwrap(currency))));
    }

    /**
     * @notice Tokens held beyond every ledgered obligation ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â the only amount
     *         `sweepResidue` may move.
     * @dev Obligation floor = trader collateral claims (`totalCollateral`) +
     *      insurance fund + accrued protocol fees. Registered solver debts are
     *      senior claims against position collateral already counted inside
     *      `totalCollateral`, so they need no separate reservation. Sources of
     *      residue: the open fee retained on collateral (50bps default),
     *      settlement rounding dust, and direct donations.
     */
    function sweepableResidue(Currency currency) public view returns (uint256) {
        uint256 obligations = totalCollateral[currency] + insuranceFund[currency] + protocolFees[currency]
            + solverFeesReserved[currency];
        uint256 held = manager.balanceOf(address(this), uint256(uint160(Currency.unwrap(currency))));
        return held > obligations ? held - obligations : 0;
    }

    /**
     * @notice Owner sweep of protocol-owned residue to an arbitrary recipient
     *         (normally the treasury). Hard-capped at `sweepableResidue` so a
     *         compromised owner key can never strand trader collateral,
     *         insurance backing or accrued fees.
     */
    function sweepResidue(Currency currency, address to, uint256 amount) external onlyOwner nonReentrantHook {
        if (to == address(0)) revert ZeroSweepRecipient();
        uint256 sweepable = sweepableResidue(currency);
        if (amount > sweepable) revert InsufficientResidue(amount, sweepable);
        manager.unlock(abi.encode(currency, -SafeCast.toInt128(int256(amount)), true)); // Take from PM
        NativeTokens.transfer(currency, to, amount); // [FIX H-1] native-aware
        emit ResidueSwept(currency, to, amount);
    }

    function setConfig(EswapMarginHook.ConfigParams calldata params) external onlyOwner {
        if (params.reserveFactor > 100) revert FeeTooHigh();
        if (params.maxPriceSwingBps > 2000) revert BpsTooHigh();
        if (params.defaultMaxLeverage < 2 || params.defaultMaxLeverage > 20) revert InvalidLeverageRange();
        // [AUDIT MED-1] A zero router would brick every onlyRouter path
        // (position management, settlement, liquidation). Reject it.
        if (params.router == address(0)) revert ZeroAddress();
        // A zero treasury makes withdrawProtocolFee revert with TreasuryNotSet,
        // silently stalling fee collection until someone sets it again.
        if (params.treasury == address(0)) revert ZeroAddress();

        treasury = params.treasury;
        router = params.router;
        reserveFactor = params.reserveFactor;
        maxPriceSwingBps = params.maxPriceSwingBps;
        defaultMaxLeverage = params.defaultMaxLeverage;
        requireTwapOracle = params.requireTwapOracle;
        emit ConfigSet(params);
    }

    /**
     * @notice Sets a protocol-fee override (basis points of position collateral)
     *         for ONE specific address. Everyone else keeps paying the global
     *         `reserveFactor`. Set bps = 0 to fall back to the default fee.
     */
    function setAddressProtocolFee(address account, uint256 bps) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        if (bps > 100) revert FeeTooHigh();
        addressProtocolFeeBps[account] = bps;
        emit AddressProtocolFeeSet(account, bps);
    }

    /// @notice Effective protocol fee (bps) charged to `trader`: the per-address
    ///         override when set, otherwise the global `reserveFactor`.
    function protocolFeeFor(address trader) public view returns (uint256) {
        uint256 custom = addressProtocolFeeBps[trader];
        return custom > 0 ? custom : reserveFactor;
    }

    /**
     * @notice Adds a NEW trading pair at runtime ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â no protocol redeploy needed.
     * @dev One owner transaction authorizes the hook pool, pins the deep standard
     *      pool used by close/liquidation unwind swaps, anchors the base currency
     *      (what "long" means for this pair), and records both tokens' decimals
     *      for the TWAP circuit breaker. The pool itself must already be
     *      initialized on the PoolManager with this hook (permissionless via
     *      pm.initialize), and oracle feeds must be registered on the PriceFeed
     *      via setPriceFeed(). See scripts/v4/AddPair.s.sol for the full flow.
     */
    function registerTradingPair(
        PoolKey memory key,
        PoolKey calldata standardKey,
        Currency base,
        uint8 currency0Decimals,
        uint8 currency1Decimals
    ) external onlyOwner {
        if (key.hooks != address(this)) revert InvalidHookAddress();
        if (
            Currency.unwrap(standardKey.currency0) != Currency.unwrap(key.currency0)
                || Currency.unwrap(standardKey.currency1) != Currency.unwrap(key.currency1)
        ) revert InvalidStandardPoolKey();
        PoolId poolId = key.toId();
        isAuthorizedPool[poolId] = true;
        standardPoolKeys[poolId] = standardKey;
        baseCurrency[poolId] = base;
        tokenDecimals[Currency.unwrap(key.currency0)] = currency0Decimals;
        tokenDecimals[Currency.unwrap(key.currency1)] = currency1Decimals;
        _registerCurrency(key.currency0);
        _registerCurrency(key.currency1);
        emit TradingPairRegistered(poolId, base, standardKey);
    }

    /**
     * @notice Sets the router and the USD-denominated collateral floor together.
     * @dev Combining both one-time prod configs saves a dispatch (~gas + bytes).
     *      `minCollateralUsd` is 18-decimals: position margins are valued via the
     *      oracle and must meet this USD threshold; 0 restores the legacy raw-token
     *      MIN_COLLATERAL floor.
     */
    function setRouterAndMinCollateralUsd(address _router, uint256 _usdFloor) external onlyOwner {
        // [AUDIT MED-1] Zero router bricks all onlyRouter paths; reject it.
        if (_router == address(0)) revert ZeroAddress();
        router = _router;
        minCollateralUsd = _usdFloor;
    }

    /// @dev Decides whether a raw `marginAmount` of `token` clears the collateral
    ///      floor. The lib distinguishes a USD override (`minCollateralUsd > 0`,
    ///      oracle-valued margin meets a USD floor) from the legacy raw-token
    ///      `MIN_COLLATERAL` floor via the `minCollateralUsd`-as-usdFloor signal.
    ///      The math is delegatecall'd from EswapMarginLib to keep the hook within
    ///      the 24KB EIP-170 bound.
    function _collateralOk(address token, uint256 marginAmount) internal view returns (bool) {
        return EswapMarginLib.collateralOk(
            address(priceFeed), token, marginAmount, minCollateralUsd, MIN_COLLATERAL, tokenDecimals[token]
        );
    }

    /// @dev Resolves the effective max leverage for a pool (per-pool override or global default).
    function _maxLeverageForPool(PoolId poolId) internal view returns (uint8) {
        uint8 override_ = maxLeverageByPool[poolId];
        return override_ > 0 ? override_ : defaultMaxLeverage;
    }

    /**
     * @notice Seed the insurance fund using physical ERC20s, converting them to 6909s.
     */
    function seedInsuranceFund(Currency currency, uint256 amount) external {
        // [FIX H-2] Pull tokens first with safeTransferFrom, then settle inside the unlock context.
        // The old approve() left a dangling approval window exploitable via reentrancy.
        IERC20(Currency.unwrap(currency)).safeTransferFrom(msg.sender, address(this), amount);
        manager.unlock(abi.encode(currency, SafeCast.toInt128(int256(amount)), false)); // Settle to PM to get 6909s
        insuranceFund[currency] += amount;
    }

    /**
     * @notice Recapitalizes bad debt with fresh tokens (PM-claim backed).
     * @dev Pulls tokens, settles to PoolManager, mints hook claim, credits insuranceFund,
     *      then reduces badDebt. Safe: no loose/sweepable claims, no PM-claim desync.
     */
    function repayBadDebt(Currency currency, uint256 amount) external onlyOwner {
        uint256 debt = badDebt[currency];
        if (debt == 0) revert NoBadDebt();
        if (amount == 0) revert ZeroAmount();
        if (amount > debt) amount = debt;
        IERC20(Currency.unwrap(currency)).safeTransferFrom(msg.sender, address(this), amount);
        manager.unlock(abi.encode(currency, SafeCast.toInt128(int256(amount)), false));
        insuranceFund[currency] += amount;
        badDebt[currency] = debt - amount;
        emit BadDebtRepaid(currency, amount);
    }

    function getHookFlags() public pure returns (uint160) {
        return HookFlags.AFTER_INITIALIZE_FLAG | HookFlags.BEFORE_SWAP_FLAG | HookFlags.AFTER_SWAP_FLAG
            | HookFlags.BEFORE_SWAP_RETURNS_DELTA_FLAG;
    }

    function _registerCurrency(Currency currency) internal {
        if (!isCurrencyRegistered[currency]) {
            isCurrencyRegistered[currency] = true;
            registeredCurrencies.push(currency);
        }
    }

    function afterInitialize(address, PoolKey memory key, uint160 sqrtPriceX96, int24)
        external
        override
        onlyPoolManager
        returns (bytes4)
    {
        // [FIX L-4] Removed auto-authorization: permissionless pool init would have granted
        // trading rights to any pool using this hook, including malicious fake-token pools.
        // Pools must be explicitly authorized via setAuthorizedPool() by the owner.
        if (isAuthorizedPool[key.toId()]) {
            lastOraclePrice[key.toId()] = sqrtPriceX96;
            _registerCurrency(key.currency0);
            _registerCurrency(key.currency1);
        }
        return IHooks.afterInitialize.selector;
    }

    function beforeSwap(address sender, PoolKey memory key, IPoolManager.SwapParams calldata params, bytes calldata data)
        external
        override
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (router == address(0)) revert RouterNotSet();
        PoolId poolId = key.toId();
        if (!isAuthorizedPool[poolId]) revert NotAuthorizedPool();

        // [I6] Empty-hookData swaps skip every fee path, so external callers may
        // not use them. Only the hook's own internal unwind swaps (issued by the
        // hook through the PoolManager, so sender == this) may run without data.
        if (data.length == 0) {
            if (sender != address(this)) revert UnsupportedFeature();
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.toBeforeSwapDelta(0, 0), 0);
        }

        bool isMargin = abi.decode(data, (bool));

        if (!isMargin) {
            // JIT Spot Swap Mode - only the configured router extension may initiate.
            address ext;
            (bool ok, bytes memory ret) = router.staticcall(abi.encodeWithSelector(bytes4(keccak256("routerExt()"))));
            if (ok && ret.length >= 32) ext = abi.decode(ret, (address));
            if (ext == address(0) || sender != ext) revert Unauthorized();

            (,, uint256 solverOutput) = abi.decode(data, (bool, address, uint256));

            // JIT Solver absorbs the entire trade, bypassing the AMM.
            int128 deltaSpecified = int128(-params.amountSpecified);
            // [AUDIT S9-H01] Unspecified delta must be negative (hook owes output to
            // swapper side) so routerExt can settleFor hook and take output to swapper
            // without double-crediting the hook on the real PoolManager.
            int128 deltaUnspecified = -SafeCast.toInt128(int256(solverOutput));

            // Note: Router's unlockCallback will pull solverOutput from the Solver
            // and give the input tokens to the Solver.
            return
                (
                    IHooks.beforeSwap.selector,
                    BeforeSwapDeltaLibrary.toBeforeSwapDelta(deltaSpecified, deltaUnspecified),
                    0
                );
        }

        // Margin Mode
        if (sender != router) revert Unauthorized();
        (, uint8 leverage, address trader) = abi.decode(data, (bool, uint8, address));
        // [I1] Trader zero would make the TRADER guard inert and skip afterSwap's record.
        if (trader == address(0)) revert ZeroAddress();

        _checkEmergencyPause();

        uint256 marginAmount =
            uint256(int256(params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified));
        Currency inputCurrency = params.zeroForOne ? key.currency0 : key.currency1;
        uint256 borrowedAmount = marginAmount * (leverage - 1);
        _validateOpen(key, trader, leverage, inputCurrency, marginAmount, borrowedAmount);

        bytes32 traderKey = _getKey(TRADER_BASE, trader);
        if (traderKey.tload() != bytes32(0)) revert ReentrantSwap();

        traderKey.tstore(trader);
        _getKey(BORROW_BASE, trader).tstore(borrowedAmount);
        _getKey(LEVERAGE_BASE, trader).tstore(uint256(leverage));

        // TECHNICAL BREAKTHROUGH: Unlimited TVL Scaling (Flash Accounting)
        // We return a negative delta to the PoolManager, signaling that the Hook
        // is providing the borrowed portion. This allows us to utilize the AMM's
        // depth for the swap execution without an external lending vault.
        //
        // Real v4-core packs BeforeSwapDelta as (specified, unspecified): the
        // SPECIFIED leg is the swap input (currency0 for zeroForOne, currency1
        // otherwise). The hook flash-provides the borrowed amount on the input
        // leg, so the specified delta is always the (negative) borrow and the
        // unspecified delta is zero. Mapping by zeroForOne here would break the
        // short direction against the real PoolManager (the borrow would land on
        // the output leg and never be added to amountToSwap).
        int128 deltaInput = -SafeCast.toInt128(int256(borrowedAmount));

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.toBeforeSwapDelta(deltaInput, 0), 0);
    }

    /// @dev Shared open-position validation used by BOTH execution modes:
    ///      the single-pool AMM path (beforeSwap) and the multi-pool deep-fill
    ///      path (registerMarginOpen). Keeps risk gates identical regardless of
    ///      where the physical swap fills.
    /// @dev Single source of truth for open-interest capacity math, shared by
    ///      _validateOpen and the aggregator-facing preview views so the
    ///      enforcement and the advertised limits can never drift.
    ///      @return active True when caps bind at current tracked TVL.
    ///      @return maxSingleUsd Largest single-trade OI allowed (USD 1e18).
    ///      @return remainingUsd Headroom under the aggregate cap (USD 1e18).
    function _oiCapacity() internal view returns (bool active, uint256 maxSingleUsd, uint256 remainingUsd) {
        uint256 poolTVL = totalCollateralUSDRunning;
        if (poolTVL <= oiCapTvlFloorUsd) return (false, 0, 0);
        maxSingleUsd = FullMath.mulDiv(poolTVL, maxSingleOIBps, 10000);
        uint256 maxTotalUsd = FullMath.mulDiv(poolTVL, maxTotalOIBps, 10000);
        remainingUsd = maxTotalUsd > totalOpenInterestUSD ? maxTotalUsd - totalOpenInterestUSD : 0;
        active = true;
    }

    function _validateOpen(
        PoolKey memory key,
        address trader,
        uint8 leverage,
        Currency inputCurrency,
        uint256 marginAmount,
        uint256 borrowedAmount
    ) internal view {
        PoolId poolId = key.toId();
        if (leverage == 0 || leverage > _maxLeverageForPool(poolId)) revert MaxLeverageExceeded();

        // V5: multiple positions per trader/pool allowed (ERC-721 positionId model).

        // [FIX] Decimals-aware collateral floor: when the USD override is unset, the
        // raw margin is normalized to 18 decimals before comparing against
        // MIN_COLLATERAL. Otherwise a 6-decimal token like USDC would require 1e16
        // raw units ($10B) to open a position. When set, the oracle USD value of the
        // margin is compared against the configured USD floor.
        if (!_collateralOk(Currency.unwrap(inputCurrency), marginAmount)) revert CollateralTooLow();

        // V3 TWAP Circuit Breaker ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â delegated to EswapMarginLib to reduce hook bytecode
        _checkV4SpotAgainstV3Twap(key);

        // Aggregator-facing risk gates: per-trade and aggregate open-interest
        // caps as fractions of tracked collateral TVL. 1x trades are exempt
        // (margin self-collateralizes). quoteOpenFit() mirrors these checks
        // without reverting so orders can be pre-sized off-chain.
        if (leverage > 1) {
            (bool capsActive, uint256 maxSingleOI, uint256 remainingOI) = _oiCapacity();
            if (capsActive) {
                uint256 tradeOIUsd = _usdValueOf(Currency.unwrap(inputCurrency), borrowedAmount);
                if (tradeOIUsd > maxSingleOI) {
                    revert PositionExceedsSingleCap(tradeOIUsd, maxSingleOI);
                }
                if (tradeOIUsd > remainingOI) {
                    // Arg2 reconstructs the absolute aggregate cap:
                    // totalOI + remaining == maxTotal.
                    revert OpenInterestExceedsCapacity(
                        totalOpenInterestUSD + tradeOIUsd, totalOpenInterestUSD + remainingOI
                    );
                }
            }
        }
    }

    // --- Aggregator-facing preview views -----------------------------------
    // Routers should eth_call these BEFORE quoting so oversized orders get
    // sized to capacity (or routed elsewhere) instead of reverting at
    // execution time. All three share _oiCapacity() with _validateOpen.

    /// @notice Live open-interest capacity snapshot.
    /// @return capsActive False when tracked TVL is below the floor (uncapped regime).
    function openInterestCapacity()
        external
        view
        returns (
            bool capsActive,
            uint256 poolTvlUsd,
            uint256 totalOiUsd,
            uint256 maxSingleTradeUsd,
            uint256 remainingOiUsd
        )
    {
        poolTvlUsd = totalCollateralUSDRunning;
        totalOiUsd = totalOpenInterestUSD;
        (capsActive, maxSingleTradeUsd, remainingOiUsd) = _oiCapacity();
    }

    /// @notice Largest borrow (raw units of `inputCurrency`) a NEW leveraged
    ///         (>1x) position may take right now without hitting an OI cap.
    ///         Returns 0 when the caps are inactive ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â that means "no protocol
    ///         ceiling", not "no capacity".
    function maxOpenBorrowRaw(Currency inputCurrency) external view returns (uint256) {
        (bool active, uint256 maxSingleUsd, uint256 remainingUsd) = _oiCapacity();
        if (!active) return 0;
        uint256 effectiveUsd = maxSingleUsd < remainingUsd ? maxSingleUsd : remainingUsd;
        if (effectiveUsd == 0) return 0;
        address token = Currency.unwrap(inputCurrency);
        uint8 dec = _tokenDecimalsSafe(token);
        uint256 price18;
        try priceFeed.getAmountInUsd(token, 10 ** dec) returns (uint256 p) {
            price18 = p;
        } catch {
            return 0;
        }
        if (price18 == 0) return 0;
        return FullMath.mulDiv(effectiveUsd, 10 ** dec, price18);
    }

    /// @notice Non-reverting dry-run of every size gate applied on open:
    ///         leverage bounds, duplicate position, collateral floor and the
    ///         OI caps. The TWAP circuit breaker is state-dependent and is
    ///         only evaluated at execution time.
    /// @return fits True when the order would pass every size gate.
    /// @return reason Empty string when fits; otherwise a stable machine code
    ///         aggregators can map to their own error taxonomy.
    function quoteOpenFit(
        PoolKey memory key,
        address trader,
        Currency inputCurrency,
        uint8 leverage,
        uint256 marginAmount,
        uint256 borrowedAmount
    ) external view returns (bool fits, string memory reason) {
        if (leverage == 0 || leverage > _maxLeverageForPool(key.toId())) {
            return (false, "LEVERAGE_EXCEEDED");
        }
        // V5: multiple positions per trader/pool allowed.
        if (!_collateralOk(Currency.unwrap(inputCurrency), marginAmount)) {
            return (false, "COLLATERAL_TOO_LOW");
        }
        if (leverage > 1) {
            (bool capsActive, uint256 maxSingleOI, uint256 remainingOI) = _oiCapacity();
            if (capsActive) {
                uint256 tradeOIUsd;
                try priceFeed.getAmountInUsd(Currency.unwrap(inputCurrency), borrowedAmount) returns (uint256 usd) {
                    tradeOIUsd = usd;
                } catch {
                    return (false, "ORACLE_UNAVAILABLE");
                }
                if (tradeOIUsd > maxSingleOI) return (false, "SINGLE_TRADE_CAP");
                if (tradeOIUsd > remainingOI) return (false, "OPEN_INTEREST_CAP");
            }
        }
        return (true, "");
    }

    /// @dev Token decimals with fallback to 18 for non-standard tokens.
    function _tokenDecimalsSafe(address token) internal view returns (uint8 d) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("decimals()"));
        d = (ok && ret.length >= 32) ? uint8(uint256(abi.decode(ret, (uint256)))) : 18;
    }

    /// @dev Decimal-normalized USD value, or 0 when no oracle is configured.
    ///      [REDEPLOY-3b] Mirror of the TWAP-guard policy: a feed-less hook
    ///      (priceFeed == address(0)) skips USD tracking/reverts instead of
    ///      making an unguarded low-level call to address(0).
    function _usdValueOf(address token, uint256 amount) internal view returns (uint256) {
        if (address(priceFeed) == address(0)) return 0;
        return priceFeed.getAmountInUsd(token, amount);
    }

    /// @dev Effective base currency for a pool (defaults to currency0 when unset).
    function _baseCurrency(PoolKey memory key) internal view returns (Currency) {
        Currency base = baseCurrency[key.toId()];
        return Currency.unwrap(base) == address(0) ? key.currency0 : base;
    }

    function _baseCurrencyForPool(PoolId poolId, PoolKey memory key) internal view returns (Currency) {
        Currency base = baseCurrency[poolId];
        return Currency.unwrap(base) == address(0) ? key.currency0 : base;
    }

    /// @dev Whether buying `boughtCurrency` in this pool is a LONG position.
    function _isLong(PoolKey memory key, Currency boughtCurrency) internal view returns (bool) {
        return Currency.unwrap(boughtCurrency) == Currency.unwrap(_baseCurrency(key));
    }

    /// @dev The currency actually held as collateral (the one bought by the opening swap).
    function _collateralCurrency(Position memory pos, PoolKey memory key) internal view returns (Currency) {
        Currency base = _baseCurrencyForPool(pos.poolId, key);
        if (pos.isLong) return base;
        return Currency.unwrap(base) == Currency.unwrap(key.currency0) ? key.currency1 : key.currency0;
    }

    /// @dev The currency originally borrowed (the counterpart of the collateral).
    function _debtCurrency(Position memory pos, PoolKey memory key) internal view returns (Currency) {
        Currency collateral = _collateralCurrency(pos, key);
        return Currency.unwrap(collateral) == Currency.unwrap(key.currency0) ? key.currency1 : key.currency0;
    }

    // ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ EIP-170: `afterSwap` body lives in EswapMarginHookLogic2 ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬
    // The ~900-byte margin-open accounting body was 24,613 ÃƒÂ¢Ã¢â‚¬Â Ã¢â‚¬â„¢ over the 24,576
    // runtime cap, so it moved to EswapMarginHookLogic, logic2. This thin stub
    // must remain DEFINED (a v4 callback can't ride the fallback ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â BaseHook's
    // virtual stub would match first) and keeps the path a single call under
    // the PoolManager's lock via delegatecall. `lastOraclePrice`/HookSwap are
    // shared storage, so the moved body reads/writes the same slots.
    function afterSwap(
        address,
        PoolKey memory key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata data
    ) external override onlyPoolManager returns (bytes4, int128) {
        (bool ok, bytes memory ret) =
            logic2.delegatecall(abi.encodeCall(EswapMarginHookLogic2.afterSwap, (msg.sender, key, params, delta, data)));
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
        return abi.decode(ret, (bytes4, int128));
    }

    function _checkV4SpotAgainstV3Twap(PoolKey memory key) internal view {
        // LIVE-MARKET GUARD (REDEPLOY-3, [FIX H-2]): compare the REAL V4 spot
        // price of the EXECUTION venue ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â the configured standard (deep fill) pool
        // ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â against the Chainlink-anchored TWAP ratio. The accounting (hook) pool
        // is empty by design (slot0 frozen at init, never tracks the market), so
        // it carries no honest spot: for accounting-only pairs the guard degrades
        // to verifying the oracle is configured (requireTwapOracle) and otherwise
        // passes ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â the accounting/liquidation path is oracle-anchored anyway via
        // getAmountInUsd(). When a standard pool IS configured, its live slot0 is a
        // genuine independent market read, so deviation > maxPriceSwingBps from the
        // oracle TWAP (e.g. a flash-manipulated or stale fill venue) reverts the
        // trade instead of silently executing against a bad price.
        uint256 twap0 = priceFeed.getTwapPrice(Currency.unwrap(key.currency0));
        uint256 twap1 = priceFeed.getTwapPrice(Currency.unwrap(key.currency1));
        if (twap0 == 0 || twap1 == 0) {
            if (requireTwapOracle) revert TwapNotConfigured();
            return;
        }

        PoolKey memory execKey = standardPoolKeys[key.toId()];
        if (Currency.unwrap(execKey.currency1) == address(0)) {
            // Accounting-only pool: no execution venue to protect; the frozen
            // slot0 would false-positive on any real market move.
            return;
        }

        (uint160 sqrtPriceX96,,,) = _slot0(execKey.toId());
        if (sqrtPriceX96 == 0) {
            if (requireTwapOracle) revert TwapNotConfigured();
            return;
        }
        EswapMarginLib.checkTwap(
            address(priceFeed),
            key,
            sqrtPriceX96,
            tokenDecimals[Currency.unwrap(key.currency0)],
            tokenDecimals[Currency.unwrap(key.currency1)],
            maxPriceSwingBps,
            requireTwapOracle
        );
    }

    /**
     * @notice Returns the dynamic liquidation threshold for a position in basis points of collateralization.
     * @dev Threshold decreases as leverage increases, giving higher-leverage positions more
     *      breathing room before liquidation ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â improving UX and margin aggregator risk scores.
     *      Formula: 120% - (leverage ÃƒÆ’Ã¢â‚¬â€ 2%), so higher leverage is more forgiving:
     *        2x ÃƒÂ¢Ã¢â‚¬Â Ã¢â‚¬â„¢ 116%,  3x ÃƒÂ¢Ã¢â‚¬Â Ã¢â‚¬â„¢ 114%,  5x ÃƒÂ¢Ã¢â‚¬Â Ã¢â‚¬â„¢ 110%,  9x ÃƒÂ¢Ã¢â‚¬Â Ã¢â‚¬â„¢ 102%.
     *      From 10x up the result is clamped to a 10500 bps (105%) floor so the
     *      collateral is still worth more than the borrow at the first
     *      liquidation tick (a 100% floor would open already-bad-debt).
     */
    function isLiquidatable(Position memory pos, PoolKey memory key) public view returns (bool) {
        if (pos.collateralAmount == 0) return false;

        // [AUDIT F-04 liveness] No live price and no cached mark => not
        // actionable, not a revert. A revert here (previously
        // `OraclePriceUnavailable`) disabled every keeper view call for the
        // token; returning false lets the keeper skip cleanly and alert.
        if (!_priceAvailable(Currency.unwrap(_collateralCurrency(pos, key)))) return false;
        if (!_priceAvailable(Currency.unwrap(_debtCurrency(pos, key)))) return false;

        // [AUDIT F-05/F-06] This MUST stay a real function of the hook: keepers
        // read it through a STATICCALL, and a delegatecall inside a static context
        // is an exceptional halt. So the improved formula (cached-oracle fallback
        // + actual-holdings valuation) is mirrored here from
        // EswapMarginHookLogic2, which is the same formula the on-chain gates use.
        Currency collateral = _collateralCurrency(pos, key);
        uint256 collateralAmount = pos.collateralAmount;

        // V5: rehypothecation removed - the position's whole collateral stays
        // in the hook, so the book value IS the physical backing.
        (uint256 collateralValueUsd, bool breaker) = _usdOrCached(Currency.unwrap(collateral), collateralAmount);

        uint256 borrowedValueUsd;
        if (pos.borrowedAmount > 0) {
            bool breaker3;
            (borrowedValueUsd, breaker3) = _usdOrCached(Currency.unwrap(_debtCurrency(pos, key)), pos.borrowedAmount);
            breaker = breaker || breaker3;
        }

        // [AUDIT F-05] Circuit breaker: a stale cached mark widens the band
        // (CIRCUIT_BREAKER_BPS) instead of disabling liquidation entirely.
        return EswapMarginLib.isLiquidatable(
            collateralValueUsd, borrowedValueUsd, pos.leverage, breaker ? 500 : 0
        );
    }

    /// @dev Unpacks the cached oracle mark (price high 224 bits, timestamp low 32).
    function _cachedMark(address token) internal view returns (uint256 price, uint256 at) {
        uint256 mark = cachedOracleMark[token];
        price = mark >> 32;
        at = uint32(mark);
    }

    /// @dev [AUDIT F-04 liveness] True when `token` can be priced: either the
    ///      live feed answers with a non-zero value, or a cached mark exists.
    function _priceAvailable(address token) internal view returns (bool) {
        if (address(priceFeed) != address(0)) {
            uint8 d = tokenDecimals[token];
            if (d == 0) d = 18;
            try priceFeed.getAmountInUsd(token, 10 ** uint256(d)) returns (uint256 value) {
                if (value != 0) return true;
            } catch {}
        }
        (uint256 markPrice, uint256 markAt) = _cachedMark(token);
        return markPrice != 0 && (block.timestamp - markAt <= MAX_CACHED_PRICE_AGE);
    }

    /// @dev [AUDIT F-05] Live oracle value, or the last cached mark when the live
    ///      read reverts (see EswapMarginHookLogic2._usdOrCache). `cached == true`
    ///      signals circuit-breaker mode.
    function _usdOrCached(address token, uint256 amount) internal view returns (uint256 usd, bool cached) {
        if (address(priceFeed) != address(0)) {
            try priceFeed.getAmountInUsd(token, amount) returns (uint256 value) {
                return (value, false);
            } catch {}
        }
        (uint256 perWhole, uint256 markAt) = _cachedMark(token);
        if (perWhole == 0 || block.timestamp - markAt > MAX_CACHED_PRICE_AGE) revert OraclePriceUnavailable();
        uint8 d = tokenDecimals[token];
        if (d == 0) d = 18;
        usd = FullMath.mulDiv(amount, perWhole, 10 ** uint256(d));
        cached = true;
    }

    /// @notice [P0#2] Storage-backed convenience for external trigger-order
    ///         keepers: resolves collateral/debt currencies internally and reports
    ///         whether the trader's position is CURRENTLY liquidatable. False also
    ///         when no position exists (callers read `positions()` separately to
    ///         distinguish "no position" from "healthy").
    /// @dev Resolves the PoolKey a position belongs to: the registered standard
    ///      execution pool when present, else the key the position was opened
    ///      with (accounting-only pools). An unset PoolKey has tickSpacing 0,
    ///      which is invalid for a real Uniswap V4 pool.
    function _keyForPosition(PoolId poolId) internal view returns (PoolKey memory key) {
        key = standardPoolKeys[poolId];
        if (key.tickSpacing == 0) key = positionPoolKeys[poolId];
    }

    function isPositionLiquidatable(uint256 positionId) external view returns (bool) {
        Position memory pos = positions[positionId];
        if (pos.collateralAmount == 0) return false;
        PoolKey memory key = _keyForPosition(pos.poolId);
        return isLiquidatable(pos, key);
    }

    /// @notice [AUDIT F-04] Whether both legs of a live position can currently be priced.
    function isPositionPriced(uint256 positionId) external view returns (bool) {
        Position memory pos = positions[positionId];
        if (pos.collateralAmount == 0) return false;
        PoolKey memory key = _keyForPosition(pos.poolId);
        Currency collateralToken = _collateralCurrency(pos, key);
        return _priceAvailable(Currency.unwrap(collateralToken)) && _priceAvailable(Currency.unwrap(_debtCurrency(pos, key)));
    }

    function rebalancePosition(uint256 positionId) external onlyRouter {
        _delegateToLogic();
    }

    // ------------------------------------------------------------------------
    // --- JIT Spot RFQ ---
    // ------------------------------------------------------------------------
    function clearJITDelta(Currency token, address to, uint256 amount) external onlyRouter {
        manager.take(token, to, amount);
    }

    function executeLiquidation(uint256 positionId, uint256 minAmountOut, address liquidator)
        external
        onlyRouter
    {
        _delegateToLogic();
    }

    /// @notice [P1#3] Liquidates a proportional slice (`liquidationBps`, 1-9999)
    ///         of an underwater position while keeping the remainder open.
    function partialLiquidation(
        uint256 positionId,
        uint256 minAmountOut,
        address liquidator,
        uint256 liquidationBps
    ) external {
        // Keeper-only path: the owner override that keeps other legacy entry
        // points usable must NOT apply here.
        if (msg.sender != router) revert Unauthorized();
        _delegateToLogic();
    }

    function swapToPrice(PoolKey calldata, uint160, bytes calldata) external pure override returns (int128, int128) {
        revert UnsupportedFeature();
    }

    function getHookTVL(Currency currency) external view override returns (uint256) {
        return totalCollateral[currency];
    }

    function getSwappableCapacity(Currency currency) external view override returns (uint256) {
        // Physical execution routes through Unichain's existing deep standard pool,
        // so capacity is not capped by hook reserves. Return hook-held collateral
        // as a conservative, verifiable floor for aggregator routing graphs.
        return totalCollateral[currency];
    }

    function getIndicativeQuote(PoolKey memory key, bool zeroForOne, int128 amountSpecified, bytes calldata data)
        external
        view
        override
        returns (IndicativeQuote memory quote)
    {
        // Signal not live for sub-minimum orders: routing them here fails Solver economics
        // and would hurt the protocol's aggregator success-rate score.
        int256 absAmount = amountSpecified < 0 ? -int256(amountSpecified) : int256(amountSpecified);
        // [FIX] Decimals-aware collateral floor (mirrors beforeSwap): the margin's
        // oracle USD value is checked against the configured USD floor when set,
        // otherwise the raw amount is normalized to 18 decimals before the
        // MIN_COLLATERAL comparison.
        Currency input = zeroForOne ? key.currency0 : key.currency1;
        if (!_collateralOk(Currency.unwrap(input), uint256(absAmount))) {
            quote.liveness = false;
            return quote;
        }

        uint8 lev = 1;
        if (data.length > 0) {
            try this.decodeHookData(data) returns (bool isM, uint8 l, address) {
                if (isM) {
                    lev = l;
                } else {
                    // Spot swaps should route directly to the standard pool where our TVL is deployed
                    quote.liveness = false;
                    return quote;
                }
            } catch {
                quote.liveness = false;
                return quote;
            }
        } else {
            // No hook data provided -> standard spot swap -> reject
            quote.liveness = false;
            return quote;
        }

        quote.liveness = true;

        // Leverage-adjusted output with a conservative 1% slippage discount so
        // the indicative quote never over-promises relative to actual execution
        // on the standard pool (fee + price impact already cost ~0.3-0.5%).
        int128 leveragedAmount = amountSpecified * int128(uint128(lev));
        quote.amountOut = (leveragedAmount * 9900) / 10000;
        return quote;
    }

    function decodeHookData(bytes calldata data) external pure returns (bool, uint8, address) {
        return abi.decode(data, (bool, uint8, address));
    }

    function deployCollateral(PoolKey memory key, address trader) external onlyRouterOrManager {
        _delegateToLogic();
    }
    // as full-range LP liquidity in the deep standard pool (see logic) and

    // --- IERC6909 ---
    function balanceOf(address _owner, uint256 id) public view override returns (uint256) {
        return _claimBalances[_owner][id];
    }

    function allowance(address _owner, address spender, uint256 id) public view override returns (uint256) {
        return _allowances[_owner][spender][id];
    }

    function isOperator(address _owner, address operator) public view override returns (bool) {
        return _isOperator[_owner][operator];
    }

    function transfer(address receiver, uint256 id, uint256 amount) public override returns (bool) {
        if (receiver == address(0)) revert ZeroAddress(); // [FIX H-6]
        if (_isCollateralTokenId(id)) revert UnsupportedFeature();
        if (_claimBalances[msg.sender][id] < amount) revert ERC6909InsufficientBalance();
        _claimBalances[msg.sender][id] -= amount;
        _claimBalances[receiver][id] += amount;
        return true;
    }

    function transferFrom(address sender, address receiver, uint256 id, uint256 amount) public override returns (bool) {
        if (receiver == address(0)) revert ZeroAddress(); // [FIX H-6]
        if (_isCollateralTokenId(id)) revert UnsupportedFeature();
        if (msg.sender != sender && !_isOperator[sender][msg.sender]) {
            if (_allowances[sender][msg.sender][id] < amount) revert ERC6909InsufficientAllowance();
            _allowances[sender][msg.sender][id] -= amount;
        }
        if (_claimBalances[sender][id] < amount) revert ERC6909InsufficientBalance();
        _claimBalances[sender][id] -= amount;
        _claimBalances[receiver][id] += amount;
        return true;
    }

    function _isCollateralTokenId(uint256 id) internal view returns (bool) {
        // [FIX H-7] O(1) lookup instead of scanning registeredCurrencies.
        // [AUDIT HIGH-2] Additionally lock ANY id whose currency has live
        // collateral ledgered (trader claims minted before/without the lazy
        // `_registerCurrency` on some path), so no collateral claim id is ever
        // freely transferable.
        Currency c = Currency.wrap(address(uint160(id)));
        return isCurrencyRegistered[c] || totalCollateral[c] > 0;
    }

    function approve(address spender, uint256 id, uint256 amount) public override returns (bool) {
        _allowances[msg.sender][spender][id] = amount;
        return true;
    }

    function setOperator(address operator, bool approved) public override returns (bool) {
        _isOperator[msg.sender][operator] = approved;
        return true;
    }

    /**
     * @notice Registers solver debt when a leveraged margin position is opened.
     * The solver physically settled the borrowed leg inside the router's unlock
     * callback; this registry guarantees its repayment (principal + yield)
     * before the trader can withdraw on close/liquidation.
     */
    /**
     * @notice Multi-pool deep-fill open: records a position whose physical swap
     *         executed on the standard (no-hook) pool. The router calls this
     *         inside the same unlock AFTER funding both input legs and BEFORE
     *         minting the collateral ERC-6909 claim to this hook.
     * @dev Accounting mirrors afterSwap's margin block exactly: protocol-fee
     *      split, claim-balance mirror of the minted 6909, TVL/OI trackers and
     *      the Position record. Risk gates come from the same _validateOpen used
     *      by beforeSwap, so both execution modes enforce identical limits.
     */
    function registerMarginOpen(
        PoolKey memory key,
        address trader,
        uint8 leverage,
        uint256 marginAmount,
        uint256 borrowedAmount,
        Currency boughtCurrency,
        uint256 boughtAmount
    ) external onlyRouter returns (uint256 positionId) {
        _delegateToLogic();
    }

    function registerSolverDebt(uint256 positionId, address solver, uint256 principal) external onlyRouter {
        if (solver == address(0)) revert ZeroAddress();
        address existing = positionSolver[positionId];
        if (existing != address(0) && existing != solver) revert PositionAlreadyHasSolver(existing);
        Position storage pos = positions[positionId];
        if (pos.collateralAmount == 0) revert NoActivePosition();
        if (principal > pos.borrowedAmount) revert UnsupportedFeature();
        solverDebts[positionId][solver] = SolverDebt({solver: solver, principal: principal, accumulatedYield: 0});
        positionSolver[positionId] = solver;

        uint256 pending = pendingSolverFee[positionId];
        if (pending > 0) {
            pendingSolverFee[positionId] = 0;
            // The pending share is denominated in the position's collateral
            // currency; derive it instead of storing a second mapping (one cold
            // SSTORE saved on every open).
            Currency feeCurrency = _collateralCurrency(pos, _keyForPosition(pos.poolId));
            solverFeeClaimable[solver][uint256(uint160(Currency.unwrap(feeCurrency)))] += pending;
            emit SolverFeeCredited(positionId, solver, feeCurrency, pending);
        }
    }

    /**
     * @notice Closes a leveraged margin position, settling solver debt and returning profit.
     */
    function closePosition(uint256 positionId, address solver, uint256 minAmountOut)
        external
        onlyRouter
    {
        _delegateToLogic();
    }

    // --- Invariant & Health View Helpers ---
    function getTransientLockState() external view returns (uint256) {
        return uint256(_getKey(TRADER_BASE, msg.sender).tloadUint());
    }

    /// @notice Test-only view of every transient margin slot for `trader`. Must be
    ///         read in the same transaction as the swap (transient storage is
    ///         cleared at transaction end). Used by the I1 residue assertions.
    function getTransientMarginState(address trader)
        external
        view
        returns (bytes32 traderSlot, bytes32 borrowSlot, bytes32 leverageSlot)
    {
        traderSlot = _getKey(TRADER_BASE, trader).tload();
        borrowSlot = _getKey(BORROW_BASE, trader).tload();
        leverageSlot = _getKey(LEVERAGE_BASE, trader).tload();
    }

    /**
     * @notice Resolves the collateral and debt currencies for a trader's position.
     * @dev Needed by off-chain/keeper consumers because `isLong` is anchored to the
     *      pool's configured base currency (see setBaseCurrency) and therefore no
     *      longer maps 1:1 to currency0.
     */
    function positionCurrencies(uint256 positionId)
        external
        view
        returns (Currency collateral, Currency debt)
    {
        Position storage pos = positions[positionId];
        PoolKey memory key = _keyForPosition(pos.poolId);
        collateral = _collateralCurrency(pos, key);
        debt = _debtCurrency(pos, key);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(manager)) revert NotPoolManager();
        // [FIX SELF-CLOSE] Disambiguate the self-wrapped deployCollateral payload
        // from the legacy (Currency, int128, bool) unpause/seed encoding. The tag
        // has nonzero high bytes so it can never collide with a left-aligned
        // Currency (address) first word.
        bytes32 firstWord;
        assembly ("memory-safe") {
            firstWord := calldataload(data.offset)
        }
        if (uint256(firstWord) == DEPLOY_TAG) {
            (, PoolKey memory key, address trader) = abi.decode(data, (uint256, PoolKey, address));
            (bool ok, bytes memory ret) =
                address(hookLogic).delegatecall(abi.encodeCall(EswapMarginHookLogic.deployCollateral, (key, trader)));
            if (!ok) {
                assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
            }
            return "";
        }
        (Currency currency, int128 delta, bool isTake) = abi.decode(data, (Currency, int128, bool));
        if (isTake) {
            // [FIX C-3] On the real PoolManager, take() alone records a negative
            // transient delta against the hook that never nets to zero, so the
            // unlock reverts CurrencyNotSettled. Because the extracted value is
            // claim-backed (insurance/fees/residue were settled and minted as
            // ERC-6909 claims held by this hook), net the extraction the canonical
            // V4 way: burn the claim (+delta) then take (-delta) => zero residual.
            uint256 claimId = uint256(uint160(Currency.unwrap(currency)));
            uint256 amount = uint256(int256(-delta));
            manager.burn(address(this), claimId, amount);
            manager.take(currency, address(this), amount);
        } else {
            uint256 amount = uint256(int256(delta));
            manager.sync(currency);
            if (NativeTokens.isNative(currency)) {
                manager.settle{value: amount}();
            } else {
                IERC20(Currency.unwrap(currency)).safeTransfer(address(manager), amount);
                manager.settle();
            }
            manager.mint(address(this), uint256(uint160(Currency.unwrap(currency))), amount);
        }
        return "";
    }

    // ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ Delegatecall to Logic Contract ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬ÃƒÂ¢Ã¢â‚¬ÂÃ¢â€šÂ¬

    /// @dev Delegates the current call to the logic contract. Used by thin
    ///      wrappers for heavy execution functions to keep the hook's runtime
    ///      bytecode within the EIP-170 24,576-byte limit.
    function _delegateToLogic() internal {
        address logic = hookLogic;
        assembly {
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), logic, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    /// @dev Plain ETH receiver for PoolManager.take() / settle calls.
    receive() external payable {}

    function ownerOfPosition(uint256 positionId) external view returns (address) {
        return positions[positionId].trader;
    }

    function poolKeyOfPosition(uint256 positionId) external view returns (PoolKey memory) {
        return _keyForPosition(positions[positionId].poolId);
    }

    /// @dev V5 nonce for a position. Bumped on open, cleared on close/liquidation.
    function positionEpoch(bytes32 poolId, address trader) external view returns (uint256) {
        // The positionId is the epoch: it is monotonic and never reused, and a
        // closed position reads zero because its record is deleted.
        uint256 pid = latestPositionId[PoolId.wrap(poolId)][trader];
        return positions[pid].collateralAmount == 0 ? 0 : pid;
    }

    /// @dev Fallback delegates any selector not matching a function on this
    ///      contract to the logic contract (defense-in-depth for future additions).
    /// [FIX M-7] Restrict delegation to known logic selectors and reject empty
    /// calldata so the hook never proxies arbitrary calldata to a foreign call.
    fallback() external payable {
        if (msg.data.length < 4) revert UnsupportedFeature();
        bytes4 sig = bytes4(msg.data[0:4]);
        if (
            sig != this.closePosition.selector && sig != this.executeLiquidation.selector
                && sig != this.rebalancePosition.selector && sig != this.deployCollateral.selector
                && sig != this.registerMarginOpen.selector && sig != this.partialLiquidation.selector
                // [AUDIT F-08] Pull-claim surface for payouts that could not be
                // delivered at settlement time. Literal selectors because these
                // are functions of EswapMarginHookLogic, reachable only through
                // this fallback, so `this.x.selector` cannot be used.
                && sig != bytes4(keccak256("claimPayout(address)"))
                && sig != bytes4(keccak256("setPayoutRedirect(address)"))
                // [EIP-170] Owner setters relocated to Logic1.
                && sig != EswapMarginHookLogic.setMaxLeverageForPool.selector
                && sig != EswapMarginHookLogic.setAuthorizedPool.selector
                && sig != EswapMarginHookLogic.setStandardPoolKey.selector
                && sig != EswapMarginHookLogic.setRequireStandardPoolKey.selector
                && sig != EswapMarginHookLogic.setTokenDecimals.selector
                && sig != EswapMarginHookLogic.setBandConsumptionTriggerBps.selector
                && sig != EswapMarginHookLogic.setOpenInterestCaps.selector
                && sig != EswapMarginHookLogic.setEmergencyPause.selector
                && sig != EswapMarginHookLogic.toggleEmergencyPause.selector
                && sig != EswapMarginHookLogic.setBaseCurrency.selector
                && sig != EswapMarginHookLogic.transferOwnership.selector
                && sig != EswapMarginHookLogic.acceptOwnership.selector
                && sig != EswapMarginHookLogic.setLiquidatorIncentiveBps.selector
        ) {
            revert UnsupportedFeature();
        }
        _delegateToLogic();
    }
}
