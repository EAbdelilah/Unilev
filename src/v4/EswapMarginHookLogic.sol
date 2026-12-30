// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseHook} from "./BaseHook.sol";
import {IPoolManager} from "./interfaces/IPoolManager.sol";
import {IHooks} from "./interfaces/IHooks.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "./types/PoolId.sol";
import {Currency} from "./types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "./types/BalanceDelta.sol";
import {HookFlags} from "./libraries/HookFlags.sol";
import {TickMath} from "./libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath as RealTickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC6909} from "./interfaces/IERC6909.sol";
import {IPoolManager as RealIPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId as RealPoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Lock} from "@uniswap/v4-core/src/libraries/Lock.sol";
import {IExttload} from "@uniswap/v4-core/src/interfaces/IExttload.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EswapMarginLib} from "./EswapMarginLib.sol";
import {TransientStorage} from "./libraries/TransientStorage.sol";
import {NativeTokens} from "./libraries/NativeTokens.sol";

import {IPriceFeedLogic, EswapMarginHookLogicStorage} from "./EswapMarginHookLogicStorage.sol";
import {EswapMarginHookLogic2} from "./EswapMarginHookLogic2.sol";
import {EswapMarginHookLogic3} from "./EswapMarginHookLogic3.sol";

/**
 * @title EswapMarginHookLogic
 * @notice Heavy execution logic extracted from EswapMarginHook to keep the hook
 *         within the EIP-170 24,576-byte runtime limit. Called via delegatecall
 *         from the hook's fallback or thin wrappers. Holds the open / deploy /
 *         insurance-staking surface. The close / liquidation / rebalance family
 *         lives in EswapMarginHookLogic2, routed here through this contract's
 *         fallback. Storage layout is inherited from EswapMarginHookLogicStorage
 *         and MUST exactly mirror EswapMarginHook.
 */
interface IPositionNFT {
    function mint(address to, uint256 positionId) external;
}

contract EswapMarginHookLogic is BaseHook, EswapMarginHookLogicStorage {
    using PoolIdLibrary for PoolKey;
    using PoolIdLibrary for PoolId;
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeERC20 for IERC20;

    // ─── Types, errors, events, storage, constants ───────────────────────────
    // All inherited from EswapMarginHookLogicStorage (single source of truth).

    modifier onlyRouter() {
        if (msg.sender != router && msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyRouterOrManager() {
        if (msg.sender != router && msg.sender != address(manager)) revert Unauthorized();
        _;
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(manager)) revert NotPoolManager();
        _;
    }

    constructor(IPoolManager _manager, IPriceFeedLogic _priceFeed, address _logic2, address _logic3)
        BaseHook(_manager)
    {
        // A zero logic address would make the fallback delegatecall to an empty
        // account "succeed" with empty returndata, silently no-oping settlement.
        require(_logic2 != address(0) && _logic3 != address(0), "logic zero");
        priceFeed = _priceFeed;
        logic2 = _logic2;
        logic3 = _logic3;
    }

    /// @dev [AUDIT F-08] Owner of the partial-liquidation family (see `fallback`).
    ///      Immutable, so it is a code constant and cannot be repointed at runtime.
    address internal immutable logic3;

    // ─── External functions (called via delegatecall from hook) ────────────────
    // Close / liquidation / partial-liquidation / rebalance now live in
    // EswapMarginHookLogic2, routed via this contract's fallback.

    /// @dev Tagged payload for self-wrapped `deployCollateral` calls. Mixed into

    function deployCollateral(PoolKey calldata, address) external onlyRouterOrManager {
        // V5: rehypothecation removed. Collateral remains fully available in-hook.
        return;
    }

    function registerMarginOpen(
        PoolKey calldata key,
        address trader,
        uint8 leverage,
        uint256 marginAmount,
        uint256 borrowedAmount,
        Currency boughtCurrency,
        uint256 boughtAmount
    ) external onlyRouter returns (uint256 positionId) {
        _checkEmergencyPause();
        PoolId poolId = key.toId();
        if (!isAuthorizedPool[poolId]) revert NotAuthorizedPool();
        // Only needed for accounting-only pools: when a standard execution
        // pool is registered _keyForPosition already resolves it, so skipping
        // the write saves a cold SSTORE (~20k gas) on every production open.
        if (standardPoolKeys[poolId].tickSpacing == 0) positionPoolKeys[poolId] = key;
        if (
            Currency.unwrap(boughtCurrency) != Currency.unwrap(key.currency0)
                && Currency.unwrap(boughtCurrency) != Currency.unwrap(key.currency1)
        ) revert InvalidBoughtCurrency();
        if (boughtAmount == 0) revert SwapOutputZero();

        Currency inputCurrency =
            Currency.unwrap(boughtCurrency) == Currency.unwrap(key.currency0) ? key.currency1 : key.currency0;
        _validateOpen(key, trader, leverage, inputCurrency, marginAmount, borrowedAmount);

        uint256 protocolReserve = (boughtAmount * _tieredOpenFee(trader, leverage)) / 10000;
        uint256 positionCollateral = boughtAmount - protocolReserve;

        positionId = ++nextPositionId;

        uint256 solverFee;
        if (borrowedAmount > 0 && solverFeeShareBps > 0 && protocolReserve > 0) {
            solverFee = (protocolReserve * solverFeeShareBps) / 10000;
            if (solverFee > 0) {
                pendingSolverFee[positionId] = solverFee;
                solverFeesReserved[boughtCurrency] += solverFee;
                emit SolverFeePendingRecorded(positionId, boughtCurrency, solverFee);
            }
        }
        protocolFees[boughtCurrency] += (protocolReserve - solverFee);
        _claimBalances[trader][uint256(uint160(Currency.unwrap(boughtCurrency)))] += positionCollateral;
        totalCollateral[boughtCurrency] += positionCollateral;

        if (positionCollateral > 0) {
            uint256 collateralUsd = _usdValueOf(Currency.unwrap(boughtCurrency), positionCollateral);
            totalCollateralUSDRunning += collateralUsd;
            positionCollateralUSD[positionId] = collateralUsd;
        }

        _registerCurrency(boughtCurrency);
        totalBorrowedByToken[inputCurrency] += borrowedAmount;
        _registerCurrency(inputCurrency);

        if (borrowedAmount > 0) {
            uint256 tradeOIUsd = _usdValueOf(Currency.unwrap(inputCurrency), borrowedAmount);
            totalOpenInterestUSD += tradeOIUsd;
            positionBorrowedUSD[positionId] = tradeOIUsd;
        }

        latestPositionId[poolId][trader] = positionId;
        _recordMarginOpen(key, trader, leverage, borrowedAmount, boughtCurrency, positionCollateral, inputCurrency, positionId);

        if (positionNft != address(0)) {
            IPositionNFT(positionNft).mint(trader, positionId);
        }

        emit MultiPoolMarginOpened(poolId, trader, leverage, marginAmount, boughtAmount);
    }

    /// @dev Stores the position record and refreshes the [AUDIT F-05] cached
    ///      oracle marks. Split out of `registerMarginOpen` purely to keep that
    ///      function's live-variable count under the via-ir stack limit.
    function _recordMarginOpen(
        PoolKey calldata key,
        address trader,
        uint8 leverage,
        uint256 borrowedAmount,
        Currency boughtCurrency,
        uint256 positionCollateral,
        Currency inputCurrency,
        uint256 positionId
    ) internal {
        PoolId poolId = key.toId();
        positions[positionId] = Position({
            poolId: poolId,
            trader: trader,
            collateralAmount: positionCollateral,
            borrowedAmount: borrowedAmount,
            leverage: leverage,
            isLong: _isLong(key, boughtCurrency),
            liquidationSqrtPrice: 0,
            tickLower: 0,
            tickUpper: 0,
            liquidity: 0
        });

        // [AUDIT F-05] Refresh the cached oracle marks from this non-view path.
        // The health check degrades to these when the live feed reverts, so an
        // outage can no longer switch liquidation off.
        _cachePrice(Currency.unwrap(boughtCurrency));
        if (borrowedAmount > 0) _cachePrice(Currency.unwrap(inputCurrency));

        // [AUDIT S12-09] At high leverage (>=10x, where maintenance is clamped
        // at 105% and initial C/D before fees is L/(L-1) <= 1.111), swap spread +
        // opening fee can leave the freshly opened position already below
        // maintenance and liquidatable in the very same block. Fail the open
        // instead of creating an instant-liquidation trap when both legs are priced.
        if (leverage >= 10 && borrowedAmount > 0) {
            uint256 collUsd = _usdValueOf(Currency.unwrap(boughtCurrency), positionCollateral);
            uint256 debtUsd = _usdValueOf(Currency.unwrap(inputCurrency), borrowedAmount);
            if (collUsd > 0 && debtUsd > 0 && EswapMarginLib.isLiquidatable(collUsd, debtUsd, leverage)) {
                revert PositionOpensLiquidatable();
            }
        }
    }

    // ─── [AUDIT F-08] Non-reverting payout surface ────────────────────────────

    /**
     * @notice Claims a payout that settlement could not deliver because the
     *         recipient's transfer reverted (blacklisted token recipient, a
     *         contract wallet whose `receive()` reverts, ...). [AUDIT F-08]
     * @dev `_settle`/`_settlePartial` credit instead of reverting, so a single
     *      bad recipient can no longer freeze a position (and, when the solver is
     *      the bad recipient, every position it funded). Deliberately a separate
     *      pull step: the claim itself may revert for a blacklisted claimant
     *      without affecting anybody else's settlement.
     */
    bytes32 private constant _HOOK_ENTERED_SLOT = keccak256("EswapMarginHook.reentrancy.guard");

    function claimPayout(Currency currency) external returns (uint256 amount) {
        if (TransientStorage.tload(_HOOK_ENTERED_SLOT) != bytes32(0)) revert UnsupportedFeature();
        TransientStorage.tstore(_HOOK_ENTERED_SLOT, bytes32(uint256(1)));

        amount = payoutCredits[msg.sender][currency];
        if (amount == 0) {
            TransientStorage.tstore(_HOOK_ENTERED_SLOT, bytes32(0));
            revert NoPayoutCredit();
        }
        payoutCredits[msg.sender][currency] = 0;
        // [AUDIT S9-C01] Release the raw-token reserve backing this credit.
        uint256 total = payoutCreditsTotal[currency];
        payoutCreditsTotal[currency] = total > amount ? total - amount : 0;
        // [AUDIT N-03] Honour the configured redirect for ALREADY-CREDITED
        // balances, exactly as `_payOrCredit` does for fresh payouts and as
        // `setPayoutRedirect` documents. Otherwise a blacklisted account could
        // never pull its credit to the clean address it designated.
        address dest = payoutRedirect[msg.sender];
        if (dest == address(0)) dest = msg.sender;
        NativeTokens.transfer(currency, dest, amount);
        emit PayoutClaimed(msg.sender, currency, amount);

        TransientStorage.tstore(_HOOK_ENTERED_SLOT, bytes32(0));
    }

    /**
     * @notice Routes every future payout credited to `msg.sender` to `redirect`.
     *         [AUDIT F-08] Lets a compromised or blacklisted account hand its
     *         proceeds to a clean address without moving the position itself.
     *         Pass `address(0)` to clear. Already-credited balances follow the
     *         redirect too, so clearing it is the only way to pull them locally.
     */
    function setPayoutRedirect(address redirect) external {
        payoutRedirect[msg.sender] = redirect;
        emit PayoutRedirectSet(msg.sender, redirect);
    }

    /// @dev [AUDIT F-05] Records the current oracle mark for `token` as USD per
    ///      WHOLE token (18 decimals). Uses the hook's registry decimals on both
    ///      the write and the read so any registry/oracle scale mismatch cancels
    ///      exactly. Never reverts: a failed read simply leaves the previous mark.
    function _cachePrice(address token) internal {
        if (address(priceFeed) == address(0)) return;
        uint8 d = tokenDecimals[token];
        if (d == 0) d = 18;
        try priceFeed.getAmountInUsd(token, 10 ** uint256(d)) returns (uint256 price18) {
            if (price18 != 0) {
                cachedOracleMark[token] = (price18 << 32) | uint32(block.timestamp);
                emit PriceCached(token, price18);
            }
        } catch {}
    }

    // ─── Internal helpers (same logic as EswapMarginHook) ─────────────────────
    // _settle / _settlePartial / _unwindBand / _distributeRehypothecation /
    // _clearCollateralAccounting / _bandConsumed / _resolveUnwindPool and the
    // close/liquidation/rebalance engine now live in EswapMarginHookLogic2.

    function _deploymentTicks(int24 currentTick, int24 spacing, bool isCurrency0)
        internal
        pure
        returns (int24 lower, int24 upper)
    {
        int24 q = currentTick / spacing;
        int24 r = currentTick % spacing;
        if (r != 0 && currentTick < 0) q -= 1;
        int24 floorGrid = q * spacing;
        // [AUDIT S9-H02] For token0-only deployment the range must sit strictly
        // above currentTick so the LP is single-sided in currency0. Using
        // floorGrid when r==0 placed tickLower == currentTick, which makes PM
        // demand a token1 contribution.
        if (isCurrency0) {
            int24 lowerTick = floorGrid + spacing;
            return (lowerTick, lowerTick + spacing * 10);
        }
        // Token1-only: range sits at/below current tick so current price is above it.
        // [S10-C03] Use floorGrid always (Euclidean floor) so upperTick <= currentTick.
        int24 upperTick = floorGrid;
        return (upperTick - spacing * 10, upperTick);
    }

    function _rehypothecationPool(PoolId poolId, PoolKey calldata key) internal view returns (PoolKey memory) {
        PoolKey memory sk = standardPoolKeys[poolId];
        if (Currency.unwrap(sk.currency1) != address(0)) return sk;
        // [FIX M-9] When requireStandardPoolKey is set, a position must
        // have a configured standard (deep) pool — no silent fallback to the
        // hook's own accounting pool.
        if (requireStandardPoolKey) revert InvalidStandardPoolKey();
        return key;
    }

    function _collateralCurrency(Position memory pos, PoolKey calldata key) internal view returns (Currency) {
        // Use pos.poolId (hook pool id) when available; key.toId() fallback for open-path calls.
        PoolId pid = PoolId.unwrap(pos.poolId) == bytes32(0) ? key.toId() : pos.poolId;
        Currency base = baseCurrency[pid];
        if (Currency.unwrap(base) == address(0)) base = key.currency0;
        if (pos.isLong) return base;
        return Currency.unwrap(base) == Currency.unwrap(key.currency0) ? key.currency1 : key.currency0;
    }

    function _debtCurrency(Position memory pos, PoolKey calldata key) internal view returns (Currency) {
        Currency collateral = _collateralCurrency(pos, key);
        return Currency.unwrap(collateral) == Currency.unwrap(key.currency0) ? key.currency1 : key.currency0;
    }

    function _baseCurrency(PoolKey calldata key) internal view returns (Currency) {
        Currency base = baseCurrency[key.toId()];
        return Currency.unwrap(base) == address(0) ? key.currency0 : base;
    }

function _isLong(PoolKey calldata key, Currency boughtCurrency) internal view returns (bool) {
        return Currency.unwrap(boughtCurrency) == Currency.unwrap(_baseCurrency(key));
    }

    function _netLiquidityDelta(PoolKey memory key, BalanceDelta delta) internal {
        _netCurrencyDelta(key.currency0, delta.amount0());
        _netCurrencyDelta(key.currency1, delta.amount1());
    }

    function _netCurrencyDelta(Currency currency, int128 amount) internal {
        if (amount > 0) {
            manager.take(currency, address(this), uint256(int256(amount)));
        } else if (amount < 0) {
            _settleTransientDebt(currency, uint256(int256(-amount)));
        }
    }

    function _settleTransientDebt(Currency currency, uint256 amount) internal {
        uint256 claimId = uint256(uint160(Currency.unwrap(currency)));
        // [AUDIT S9-C01] Prefer free raw tokens (e.g. PM-take proceeds from an
        // LP unwind) so we do not strand them, but NEVER spend raw tokens that
        // back F-08 payout credits. Burn claims only as a fallback, and never
        // burn insurance/protocol-fee backing.
        uint256 rawBal = NativeTokens.isNative(currency)
            ? address(this).balance
            : IERC20(Currency.unwrap(currency)).balanceOf(address(this));
        uint256 rawReserved = payoutCreditsTotal[currency];
        uint256 fromRaw = rawBal > rawReserved ? rawBal - rawReserved : 0;
        if (fromRaw > amount) fromRaw = amount;

        uint256 remaining = amount - fromRaw;
        uint256 fromClaims = 0;
        if (remaining > 0) {
            fromClaims = _burnableClaims(currency);
            if (fromClaims > remaining) fromClaims = remaining;
            if (fromClaims > 0) {
                manager.burn(address(this), claimId, fromClaims);
            }
        }
        uint256 rawToSettle = fromRaw + (remaining - fromClaims);
        if (rawToSettle > 0) {
            _settleToManager(currency, rawToSettle);
        }
    }

    /// @dev Claims the hook may legitimately burn during transient settlement:
    ///      ERC-6909 balance minus protocol-fee and insurance-fund reservations.
    ///      [AUDIT S9-C01] Insurance is excluded (it must only move via explicit
    ///      insurance flows/shortfall coverage), preventing LP unwind/rebalance
    ///      from consuming insurance backing and stranding raw tokens.
    function _burnableClaims(Currency currency) internal view returns (uint256) {
        uint256 held = manager.balanceOf(address(this), uint256(uint160(Currency.unwrap(currency))));
        uint256 reserved = protocolFees[currency] + insuranceFund[currency];
        return held > reserved ? held - reserved : 0;
    }

    /// @dev Claims burnable for explicit insurance shortfall coverage. Excludes
    ///      protocol fees only; insurance claims are intentionally burnable here.
    function _burnableInsuranceClaims(Currency currency) internal view returns (uint256) {
        uint256 held = manager.balanceOf(address(this), uint256(uint160(Currency.unwrap(currency))));
        uint256 reserved = protocolFees[currency];
        return held > reserved ? held - reserved : 0;
    }

    /// @dev Settles a netting delta owed to the PoolManager. Native: settle via
    ///      msg.value (ETH already held by the hook); ERC20: sync+transfer+settle.
    function _settleToManager(Currency currency, uint256 amount) internal {
        manager.sync(currency);
        if (NativeTokens.isNative(currency)) {
            manager.settle{value: amount}();
        } else {
            IERC20(Currency.unwrap(currency)).safeTransfer(address(manager), amount);
            manager.settle();
        }
    }

    function _slot0(PoolId id)
        internal
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint16 protocolFee, uint24 lpFee)
    {
        (uint160 price, int24 t, uint24 pFee, uint24 lFee) =
            StateLibrary.getSlot0(RealIPoolManager(address(manager)), RealPoolId.wrap(PoolId.unwrap(id)));
        return (price, t, uint16(pFee), lFee);
    }

    function _getKey(bytes32 base, address trader) internal pure returns (bytes32) {
        return keccak256(abi.encode(base, trader));
    }

    function _registerCurrency(Currency currency) internal {
        if (!isCurrencyRegistered[currency]) {
            isCurrencyRegistered[currency] = true;
            registeredCurrencies.push(currency);
        }
    }

    function _checkEmergencyPause() internal {
        if (!emergencyPaused) return;
        if (block.timestamp >= pauseExpiry) {
            emergencyPaused = false;
            pauseExpiry = 0;
            return;
        }
        revert EmergencyPaused();
    }

    function _collateralOk(address token, uint256 marginAmount) internal view returns (bool) {
        return EswapMarginLib.collateralOk(
            address(priceFeed), token, marginAmount, minCollateralUsd, MIN_COLLATERAL, tokenDecimals[token]
        );
    }

    function _maxLeverageForPool(PoolId poolId) internal view returns (uint8) {
        uint8 override_ = maxLeverageByPool[poolId];
        return override_ > 0 ? override_ : defaultMaxLeverage;
    }

    function _tokenDecimalsSafe(address token) internal view returns (uint8 d) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("decimals()"));
        d = (ok && ret.length >= 32) ? uint8(uint256(abi.decode(ret, (uint256)))) : 18;
    }

    function _usdValueOf(address token, uint256 amount) internal view returns (uint256) {
        if (address(priceFeed) == address(0)) return 0;
        return priceFeed.getAmountInUsd(token, amount);
    }

    function protocolFeeFor(address trader) public view returns (uint256) {
        uint256 custom = addressProtocolFeeBps[trader];
        return custom > 0 ? custom : reserveFactor;
    }

    /// @dev Leverage-tiered open fee: base fee scales with leverage/2 (2x keeps
    ///      the configured reserveFactor; 5x = 2.5x, 10x = 5x, 20x = 10x),
    ///      hard-capped at the 100 bps protocol maximum.
    function _tieredOpenFee(address trader, uint256 leverage) internal view returns (uint256) {
        uint256 base = protocolFeeFor(trader);
        uint256 mult = leverage > 2 ? leverage : 2;
        uint256 fee = (base * mult) / 2;
        return fee > 100 ? 100 : fee;
    }

    function _validateOpen(
        PoolKey calldata key,
        address, /* trader */
        uint8 leverage,
        Currency inputCurrency,
        uint256 marginAmount,
        uint256 borrowedAmount
    ) internal view {
        PoolId poolId = key.toId();
        if (leverage == 0 || leverage > _maxLeverageForPool(poolId)) revert MaxLeverageExceeded();
        // V5: multiple positions per trader/pool allowed (ERC-721 positionId model).
        if (!_collateralOk(Currency.unwrap(inputCurrency), marginAmount)) revert CollateralTooLow();
        _checkV4SpotAgainstV3Twap(key);
        if (leverage > 1) {
            (bool capsActive, uint256 maxSingleOI, uint256 remainingOI) = _oiCapacity();
            if (capsActive) {
                uint256 tradeOIUsd = _usdValueOf(Currency.unwrap(inputCurrency), borrowedAmount);
                if (tradeOIUsd > maxSingleOI) {
                    revert PositionExceedsSingleCap(tradeOIUsd, maxSingleOI);
                }
                if (tradeOIUsd > remainingOI) {
                    revert OpenInterestExceedsCapacity(
                        totalOpenInterestUSD + tradeOIUsd, totalOpenInterestUSD + remainingOI
                    );
                }
            }
        }
    }

    function _oiCapacity() internal view returns (bool active, uint256 maxSingleUsd, uint256 remainingUsd) {
        uint256 poolTVL = totalCollateralUSDRunning;
        if (poolTVL <= oiCapTvlFloorUsd) return (false, 0, 0);
        maxSingleUsd = FullMath.mulDiv(poolTVL, maxSingleOIBps, 10000);
        uint256 maxTotalUsd = FullMath.mulDiv(poolTVL, maxTotalOIBps, 10000);
        remainingUsd = maxTotalUsd > totalOpenInterestUSD ? maxTotalUsd - totalOpenInterestUSD : 0;
        active = true;
    }

    function _checkV4SpotAgainstV3Twap(PoolKey calldata key) internal view {
        // LIVE-MARKET GUARD (REDEPLOY-3, [FIX H-2]): compare the REAL V4 spot
        // price of the EXECUTION venue — the configured standard (deep fill) pool
        // — against the Chainlink-anchored TWAP ratio. The accounting (hook) pool
        // is empty by design (slot0 frozen at init, never tracks the market), so
        // it carries no honest spot: for accounting-only pairs the guard degrades
        // to verifying the oracle is configured (requireTwapOracle) and otherwise
        // passes — the accounting/liquidation path is oracle-anchored anyway via
        // getAmountInUsd(). When a standard pool IS configured, its live slot0 is a
        // genuine independent market read, so deviation > maxPriceSwingBps from the
        // oracle TWAP (e.g. a flash-manipulated or stale fill venue) reverts the
        // trade instead of silently executing against a bad price.
        // [REDEPLOY-3b] The hook is deployable WITHOUT a price feed
        // (priceFeed == address(0), e.g. a testnet with no Chainlink feeds and
        // requireTwapOracle=false). A low-level call to address(0) returns EMPTY
        // returndata, so an unguarded interface call would revert on ABI decode
        // even though an absent oracle is tolerated when requireTwapOracle=false.
        // _tryTwap treats the missing feed exactly like a zero TWAP: skipped when
        // the oracle is not required, TwapNotConfigured when it is.
        uint256 twap0 = _tryTwap(Currency.unwrap(key.currency0));
        uint256 twap1 = _tryTwap(Currency.unwrap(key.currency1));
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

    /// @dev Safe oracle read for _checkV4SpotAgainstV3Twap: returns 0 when the
    ///      feed is unset (address(0)) or the call fails, so an optional oracle
    ///      can never brick position opens when requireTwapOracle=false.
    function _tryTwap(address token) internal view returns (uint256) {
        if (address(priceFeed) == address(0)) return 0;
        try priceFeed.getTwapPrice(token) returns (uint256 value) {
            return value;
        } catch {
            return 0;
        }
    }

    // ─── [EIP-170] Owner setters relocated from the hook to stay under the cap ──
    //      These run via delegatecall (shared storage), so `msg.sender`/`owner`
    //      resolve against the hook's storage. Re-declared events keep the same
    //      signature so `vm.expectEmit` against the hook still matches.

    event MaxLeverageForPoolSet(PoolId indexed poolId, uint8 leverage);
    event StandardPoolRequirementSet(bool required);
    event StandardPoolKeySet(PoolId indexed poolId);
    event BandConsumptionTriggerSet(uint256 oldBps, uint256 newBps);
    event OpenInterestCapsSet(uint256 maxSingleBps, uint256 maxTotalBps, uint256 tvlFloorUsd);
    event InsuranceCoverageBpsSet(uint256 bps);
    event LiquidatorIncentiveSet(uint256 oldBps, uint256 newBps);

    function setMaxLeverageForPool(PoolId poolId, uint8 leverage) external {
        if (msg.sender != owner) revert NotOwner();
        if (leverage != 0 && (leverage < 2 || leverage > 20)) revert InvalidLeverageRange();
        emit MaxLeverageForPoolSet(poolId, leverage);
        maxLeverageByPool[poolId] = leverage;
    }

    function setAuthorizedPool(PoolId poolId, bool authorized) external {
        if (msg.sender != owner) revert NotOwner();
        isAuthorizedPool[poolId] = authorized;
    }

    function setStandardPoolKey(PoolId poolId, PoolKey calldata key) external {
        // [AUDIT FIX] The unwind venue is security-critical: redirecting it lets
        // whoever can write this mapping route close/liquidation swaps through
        // an attacker-controlled pool. The router must not be able to rewrite it
        // (a compromised/upgraded router would otherwise own the unwind price);
        // only the governance owner (timelock/multisig) may change it, and any
        // addition of a delay belongs in that timelock's proposal flow.
        if (msg.sender != owner) revert NotOwner();
        standardPoolKeys[poolId] = key;
        emit StandardPoolKeySet(poolId);
    }

    function setRequireStandardPoolKey(bool required) external {
        if (msg.sender != owner) revert NotOwner();
        requireStandardPoolKey = required;
        emit StandardPoolRequirementSet(required);
    }

    function setTokenDecimals(address token, uint8 decimals) external {
        if (msg.sender != owner) revert NotOwner();
        tokenDecimals[token] = decimals;
    }

    function setBandConsumptionTriggerBps(uint256 bps) external {
        if (msg.sender != owner) revert NotOwner();
        require(bps > 0 && bps < 10000, "trigger out of range");
        emit BandConsumptionTriggerSet(bandConsumptionTriggerBps, bps);
        bandConsumptionTriggerBps = bps;
    }

    function setOpenInterestCaps(uint256 _maxSingleBps, uint256 _maxTotalBps, uint256 _tvlFloorUsd) external {
        if (msg.sender != owner) revert NotOwner();
        require(_maxSingleBps > 0 && _maxSingleBps < 10000, "single cap out of range");
        require(_maxTotalBps >= _maxSingleBps && _maxTotalBps < 10000, "total cap out of range");
        emit OpenInterestCapsSet(_maxSingleBps, _maxTotalBps, _tvlFloorUsd);
        maxSingleOIBps = _maxSingleBps;
        maxTotalOIBps = _maxTotalBps;
        oiCapTvlFloorUsd = _tvlFloorUsd;
    }

    function toggleEmergencyPause() external {
        if (msg.sender != owner) revert NotOwner();
        setEmergencyPause(!emergencyPaused);
    }

    function setEmergencyPause(bool paused) public {
        if (msg.sender != owner) revert NotOwner();
        if (paused) {
            emergencyPaused = true;
            // Track the first pause in this 72h window so unpause/re-pause
            // cannot reset the expiry clock indefinitely. [HIGH-03]
            if (firstPauseTimestamp == 0 || block.timestamp >= firstPauseTimestamp + MAX_PAUSE_DURATION) {
                firstPauseTimestamp = block.timestamp;
            }
            if (pauseExpiry == 0 || block.timestamp >= pauseExpiry) {
                uint256 proposed = block.timestamp + MAX_PAUSE_DURATION;
                uint256 cap = firstPauseTimestamp + MAX_PAUSE_DURATION;
                pauseExpiry = proposed < cap ? proposed : cap;
            }
            if (pauseExpiry > firstPauseTimestamp + MAX_PAUSE_DURATION) {
                pauseExpiry = firstPauseTimestamp + MAX_PAUSE_DURATION;
            }
        } else {
            emergencyPaused = false;
            pauseExpiry = 0;
            // Keep firstPauseTimestamp until the 72h window elapses so an
            // immediate re-pause cannot extend the original deadline.
        }
        emit EmergencyPauseToggled(paused);
    }

    function setBaseCurrency(PoolId poolId, Currency currency) external {
        if (msg.sender != owner) revert NotOwner();
        baseCurrency[poolId] = currency;
        emit BaseCurrencySet(poolId, currency);
    }

    /// @dev [AUDIT M-01] Two-step handoff: this only names the successor; the
    ///      successor must call `acceptOwnership`. A typo or a phished call no
    ///      longer gives the hook away irreversibly.
    function transferOwnership(address newOwner) external {
        if (msg.sender != owner) revert NotOwner();
        if (newOwner == address(0)) revert ZeroAddress();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @dev [AUDIT M-01] Completes a previously started ownership transfer.
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        address oldOwner = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnershipTransferred(oldOwner, msg.sender);
    }

    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    function setLiquidatorIncentiveBps(uint256 bps) external {
        if (msg.sender != owner) revert NotOwner();
        require(bps < 10000, "incentive out of range");
        emit LiquidatorIncentiveSet(liquidatorIncentiveBps, bps);
        liquidatorIncentiveBps = bps;
    }

    /// @dev The close / liquidation / partial-liquidation / rebalance surface was
    ///      split into EswapMarginHookLogic2 (TWO logic contracts each under the
    ///      EIP-170 24,576-byte cap instead of one 30,528-byte undeployable
    ///      contract). Those selectors are forwarded here via delegatecall; the
    ///      target address is written by EswapMarginHook's constructor into the
    ///      shared `logic2` storage slot (this call stack's host storage).
    fallback() external payable {
        if (msg.data.length < 4) revert UnsupportedFeature();
        bytes4 sig = bytes4(msg.data[0:4]);
        address target;
        if (sig == EswapMarginHookLogic3.partialLiquidation.selector) {
            // [EIP-170] The partial-liquidation engine moved to a THIRD logic
            // contract so EswapMarginHookLogic2 could take on the F-03/F-05/F-06/
            // F-07/F-08 settlement work without crossing the 24,576-byte cap.
            target = logic3;
        } else if (
            sig == EswapMarginHookLogic2.closePosition.selector
                || sig == EswapMarginHookLogic2.executeLiquidation.selector
                || sig == EswapMarginHookLogic2.rebalancePosition.selector
                || sig == EswapMarginHookLogic2.isLiquidatable.selector
        ) {
            target = logic2;
        } else {
            revert UnsupportedFeature();
        }
        assembly {
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}
