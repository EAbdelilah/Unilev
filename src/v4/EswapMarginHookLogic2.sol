// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseHook} from "./BaseHook.sol";
import {IHooks} from "./interfaces/IHooks.sol";
import {IPoolManager} from "./interfaces/IPoolManager.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "./types/PoolId.sol";
import {Currency} from "./types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "./types/BalanceDelta.sol";
import {IPriceFeedLogic, EswapMarginHookLogicStorage} from "./EswapMarginHookLogicStorage.sol";
import {EswapMarginLib} from "./EswapMarginLib.sol";
import {NativeTokens} from "./libraries/NativeTokens.sol";
import {LiquidityAmounts} from "./libraries/LiquidityAmounts.sol";
import {TickMath} from "./libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {IPoolManager as RealIPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId as RealPoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {TransientStorage} from "./libraries/TransientStorage.sol";

/**
 * @title EswapMarginHookLogic2
 * @notice Second half of the EIP-170 split of the hook's heavyweight execution
 *         logic. Holds the close / liquidation / partial-liquidation / rebalance
 *         family (unwind + settle engine) that previously lived in
 *         EswapMarginHookLogic, which was 30,528 bytes ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â over the 24,576-byte
 *         runtime cap and undeployable on a real chain.
 *
 * @dev Storage layout is inherited from EswapMarginHookLogicStorage (identical
 *      to EswapMarginHook and EswapMarginHookLogic). EswapMarginHookLogic's
 *      fallback routes the close/liquidation/rebalance selectors here via
 *      delegatecall. NOT registered as a hook by the PoolManager.
 */
interface IPositionNFT {
    function burn(uint256 positionId) external;
    function mint(address to, uint256 positionId) external;
    function ownerOf(uint256 tokenId) external view returns (address);
}

contract EswapMarginHookLogic2 is BaseHook, EswapMarginHookLogicStorage {
    using PoolIdLibrary for PoolKey;
    using PoolIdLibrary for PoolId;
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeERC20 for IERC20;
    using TransientStorage for bytes32;

    modifier onlyRouter() {
        if (msg.sender != router && msg.sender != owner) revert Unauthorized();
        _;
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(manager)) revert NotPoolManager();
        _;
    }

    /// @notice Performance share of a trader's realized net profit on a voluntary
    ///         close (bps). Profit-contingent: losing closes pay nothing. Split
    ///         with the financing solver via `solverFeeShareBps`.
    uint256 internal constant CLOSE_PROFIT_SHARE_BPS = 1000; // 10%
    event CloseProfitFeeTaken(
        uint256 indexed positionId, Currency indexed debtCurrency, uint256 protocolCut, uint256 solverCut
    );

    constructor(IPoolManager _manager, IPriceFeedLogic _priceFeed) BaseHook(_manager) {
        priceFeed = _priceFeed;
    }

    function closePosition(
        uint256 positionId,
        address,
        /* solver */
        uint256 minAmountOut
    ) external onlyRouter {
        Position storage pos = positions[positionId];
        if (pos.collateralAmount == 0) revert NoActivePosition();
        PoolId poolId = pos.poolId;
        PoolKey memory key = _keyForPosition(poolId);
        address trader = pos.trader;

        Currency collateralCurrency = _collateralCurrency(pos, key);
        Currency debtCurrency = _debtCurrency(pos, key);
        uint256 collateralAmount = pos.collateralAmount;

        (uint256 receivedAmount, uint256 bandProceeds,) = _unwindSimple(
            key, collateralCurrency, collateralAmount, type(uint256).max, false
        );

        address actualSolver = positionSolver[positionId];
        SolverDebt storage debt = solverDebts[positionId][actualSolver];
        uint256 totalPayout = debt.principal + debt.accumulatedYield;
        if (totalPayout == 0 && pos.borrowedAmount > 0) totalPayout = pos.borrowedAmount;
        uint256 totalSource = receivedAmount + bandProceeds;
        uint256 netToTrader = totalSource >= totalPayout ? totalSource - totalPayout : 0;
        if (netToTrader < minAmountOut) revert SlippageExceeded(netToTrader, minAmountOut);

        _settle(
            positionId,
            poolId,
            trader,
            collateralCurrency,
            debtCurrency,
            collateralAmount,
            receivedAmount,
            actualSolver,
            address(0),
            0,
            netToTrader,
            minAmountOut,
            pos.borrowedAmount,
            bandProceeds
        );
    }

    /// @dev Resolves the PoolKey a position belongs to: the registered standard
    ///      execution pool when present, else the key the position was opened
    ///      with (accounting-only pools). An unset PoolKey has tickSpacing 0,
    ///      which is invalid for a real Uniswap V4 pool.
    function _keyForPosition(PoolId poolId) internal view returns (PoolKey memory key) {
        key = standardPoolKeys[poolId];
        if (key.tickSpacing == 0) key = positionPoolKeys[poolId];
    }

    function executeLiquidation(uint256 positionId, uint256 minAmountOut, address liquidator)
        external
        onlyRouter
    {
        Position storage pos = positions[positionId];
        if (pos.collateralAmount == 0) revert NoActivePosition();
        PoolId poolId = pos.poolId;
        PoolKey memory key = _keyForPosition(poolId);
        address trader = pos.trader;
        if (!isLiquidatable(pos, key)) revert PositionNotLiquidatable();

        Currency collateralCurrency = _collateralCurrency(pos, key);
        Currency debtCurrency = _debtCurrency(pos, key);
        uint256 collateralAmount = pos.collateralAmount;

        (uint256 receivedAmount, uint256 bandProceeds,) = _unwindSimple(
            key, collateralCurrency, collateralAmount, type(uint256).max, true
        );

        uint256 totalSource = receivedAmount + bandProceeds;
        if (totalSource == 0) revert SlippageExceeded(0, minAmountOut);
        if (totalSource < minAmountOut) revert SlippageExceeded(totalSource, minAmountOut);

        address solver = positionSolver[positionId];
        uint256 afterSolver;
        {
            SolverDebt storage debt = solverDebts[positionId][solver];
            uint256 sp = debt.principal + debt.accumulatedYield;
            if (sp == 0 && pos.borrowedAmount > 0) sp = pos.borrowedAmount;
            afterSolver = totalSource >= sp ? totalSource - sp : 0;
        }
        uint256 liqReward = (afterSolver * LIQUIDATION_REWARD_BPS) / 10000;

        _settle(
            positionId,
            poolId,
            trader,
            collateralCurrency,
            debtCurrency,
            collateralAmount,
            receivedAmount,
            solver,
            liquidator,
            liqReward,
            afterSolver - liqReward,
            0,
            pos.borrowedAmount,
            bandProceeds
        );
    }

    function _settle(
        uint256 positionId,
        PoolId poolId,
        address trader,
        Currency collateralCurrency,
        Currency debtCurrency,
        uint256 collateralAmount,
        uint256 receivedAmount,
        address solver,
        address liquidator,
        uint256 liquidatorReward,
        uint256 traderPayout,
        uint256 minAmountOut,
        uint256 borrowedAmount,
        uint256 extraProceeds
    ) internal {
        // [FIX C-1] extraProceeds (e.g. the debt currency the LP band returned) is
        // already held physically by the hook (_netLiquidityDelta took it), so it
        // joins the payout pool without another PoolManager take.
        if (receivedAmount > 0) {
            manager.take(debtCurrency, address(this), receivedAmount);
        }
        // Close profit share: on a voluntary, profitable close carve a share of
        // the trader's net profit and split it between the protocol (treasury)
        // and the financing solver (or solver vault). Losing closes and
        // liquidations pay nothing.
        uint256 netTraderPayout = traderPayout;
        uint256 profitProtocolCut;
        uint256 profitSolverCut;
        if (liquidator == address(0) && traderPayout > 0) {
            (netTraderPayout, profitProtocolCut, profitSolverCut) =
                _closeProfitShare(positionId, solver, debtCurrency, traderPayout);
            if (netTraderPayout < minAmountOut) revert SlippageExceeded(netTraderPayout, minAmountOut);
        }
        SolverDebt storage debt = solverDebts[positionId][solver];
        uint256 totalPayout = debt.principal + debt.accumulatedYield;
        // [AUDIT HIGH-14] When a position owed a borrow but NO solver debt ledger
        // exists (1x positions legitimately; otherwise an edge / partial-cleared
        // path), fall back to the outstanding borrow so the solver is still paid
        // from proceeds. Record the abnormal path for forensics.
        if (totalPayout == 0 && borrowedAmount > 0) {
            totalPayout = borrowedAmount;
            emit SolverDebtFallbackUsed(poolId, trader, borrowedAmount);
        }
        // [FIX C-7] Physical tokens available to cover the solver/trader claims:
        // the unwind proceeds plus whatever the insurance fund covers from the
        // shortfall. Any gap the insurance fund cannot cover is RECORDED as
        // protocol bad debt instead of reverting ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â a reverted close/liquidation
        // would strand the position (and the trader's collateral) forever.
        uint256 payableAmount = receivedAmount + extraProceeds;
        if (totalPayout > 0) {
            uint256 shortfall = totalPayout > payableAmount ? totalPayout - payableAmount : 0;
            if (shortfall > 0) {
                uint256 claimId = uint256(uint160(Currency.unwrap(debtCurrency)));
                // [INSURANCE POLICY] The fund covers at most `insuranceCoverageBps` of the shortfall.
                uint256 coverable = FullMath.mulDiv(shortfall, insuranceCoverageBps, 10000);
                uint256 covered = coverable > insuranceFund[debtCurrency] ? insuranceFund[debtCurrency] : coverable;
                // [FIX C-2] Insurance coverage is claim-backed: on the real
                // PoolManager a bare take() debits a transient delta against the
                // hook that never nets, reverting the unlock with
                // CurrencyNotSettled. Burn the hook's own ERC-6909 claim (+delta)
                // before the take (-delta) so extraction nets to zero. Coverage is
                // further capped at the burnable claims (held minus fee/insurance
                // reservation) so an under-collateralised insurance ledger books
                // bad debt instead of consuming fee baking or reverting.
                                // [AUDIT S9-C01] Use insurance-burnable claims (excludes protocol fees
                // only). _burnableClaims() excludes insurance too and is meant for
                // transient settlement; using it here would block coverage.
                uint256 claimsHeld = _burnableInsuranceClaims(debtCurrency);
                if (covered > claimsHeld) covered = claimsHeld;
                insuranceFund[debtCurrency] -= covered;
                if (covered > 0) {
                    manager.burn(address(this), claimId, covered);
                    manager.take(debtCurrency, address(this), covered);
                    payableAmount += covered;
                }
                uint256 uncovered = shortfall - covered;
                if (uncovered > 0) {
                    badDebt[debtCurrency] += uncovered;
                    emit BadDebtRecorded(debtCurrency, uncovered);
                }
            }
            if (solver != address(0)) {
                uint256 solverPayout = totalPayout > payableAmount ? payableAmount : totalPayout;
                payableAmount -= solverPayout;
                // [AUDIT F-08] Non-reverting: a blacklisted solver (often the
                // settlement contract) must not freeze every position it funded.
                _payOrCredit(debtCurrency, solver, solverPayout);
                // Financing solver's share of the close profit fee.
                if (profitSolverCut > 0) {
                    if (profitSolverCut <= payableAmount) {
                        payableAmount -= profitSolverCut;
                        _payOrCredit(debtCurrency, solver, profitSolverCut);
                    } else {
                        profitProtocolCut += profitSolverCut;
                        profitSolverCut = 0;
                    }
                }
            }
        }
        // [P2#8] Optional executor incentive: a bps share of the post-solver surplus
        // (= liquidatorReward + traderPayout) paid DIRECTLY to the liquidator in
        // the debt currency BEFORE the insurance credit/trader payout. Close calls
        // with liquidator == address(0) ÃƒÂ¢Ã¢â‚¬Â Ã¢â‚¬â„¢ never paid.
        // [AUDIT F-07] FLOORED at LIQUIDATOR_MIN_INCENTIVE_BPS: leaving
        // `liquidatorIncentiveBps` at 0 used to make every liquidation strictly
        // -EV for a third party, so insolvency (badDebt) was the rational outcome
        // and liveness depended on a permissioned team keeper. The bounty is
        // event-driven (a share of the realised surplus), so 0% carry is
        // preserved ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â nobody is paid for the passage of time.
        if (liquidator != address(0)) {
            uint256 effBps =
                liquidatorIncentiveBps > LIQUIDATOR_MIN_INCENTIVE_BPS ? liquidatorIncentiveBps : LIQUIDATOR_MIN_INCENTIVE_BPS;
            uint256 lpIncentive = liquidatorReward + traderPayout;
            lpIncentive = (lpIncentive * effBps) / 10000;
            if (lpIncentive > payableAmount) lpIncentive = payableAmount;
            if (lpIncentive > 0) {
                payableAmount -= lpIncentive;
                _payOrCredit(debtCurrency, liquidator, lpIncentive);
            }
        }
        // [FIX H-5b] The liquidation reward (300 bps of the post-solver surplus)
        // is credited to the insurance fund, whoever triggers the liquidation and
        // regardless of how it is triggered. The credit is claim-backed exactly
        // like seedInsuranceFund: the physical tokens return to the PoolManager
        // (via _settleToManager) and the hook's ERC-6909 claim is minted to back
        // the ledger, so a later shortfall coverage can burn+take against a real
        // claim. Liveness is provided by the team-operated keeper, the solver
        // (whose claim always takes precedence), and any owner-configured
        // [P2#8] liquidator incentive paid above.
        if (liquidatorReward > 0) {
            uint256 liqCredit = liquidatorReward > payableAmount ? payableAmount : liquidatorReward;
            if (liqCredit > 0) {
                payableAmount -= liqCredit;
                // 100% of liquidation reward goes to insurance fund.
                uint256 claimId = uint256(uint160(Currency.unwrap(debtCurrency)));
                insuranceFund[debtCurrency] += liqCredit;
                _settleToManager(debtCurrency, liqCredit);
                manager.mint(address(this), claimId, liqCredit);
            }
        }
        // Protocol cut of the close profit fee: park it as a PoolManager claim
        // (same backing as every other protocol fee) so withdrawProtocolFee can
        // pull it and sweepableResidue keeps counting it as an obligation.
        if (profitProtocolCut > 0) {
            if (profitProtocolCut > payableAmount) profitProtocolCut = payableAmount;
            if (profitProtocolCut > 0) {
                payableAmount -= profitProtocolCut;
                protocolFees[debtCurrency] += profitProtocolCut;
                _settleToManager(debtCurrency, profitProtocolCut);
                manager.mint(address(this), uint256(uint160(Currency.unwrap(debtCurrency))), profitProtocolCut);
                emit CloseProfitFeeTaken(positionId, debtCurrency, profitProtocolCut, profitSolverCut);
            }
        }
        // [FIX C-7] Never transfer the trader more than the physical tokens still
        // available after the solver claim.
        if (netTraderPayout > 0) {
            uint256 finalTraderPayout = netTraderPayout > payableAmount ? payableAmount : netTraderPayout;
            if (finalTraderPayout > 0) {
                payableAmount -= finalTraderPayout;
                // [AUDIT F-08] Non-reverting: a trader with a reverting `receive()`
                // (or a blacklisted address) can no longer brick its own close or
                // the liquidation that protects the protocol.
                _payOrCredit(debtCurrency, trader, finalTraderPayout);
            }
        }
        _clearCollateralAccounting(trader, collateralCurrency, collateralAmount);
        if (borrowedAmount > 0) {
            // [PHASE-0 FIX] Never-reverting open-interest release. The old
            // `_usdValueOf(...)` call here reverted `StalePrice` /
            // `OraclePriceOutOfBounds`, unwinding the ENTIRE settlement ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â
            // including the payout transfer above ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â and stranding the trader's
            // collateral whenever the feed was unhealthy. A counter decrement
            // must never be able to block a trader's exit.
            _releaseOpenInterest(positionId, Currency.unwrap(debtCurrency), borrowedAmount, borrowedAmount);
            // [FIX] Keep totalBorrowedByToken in sync: it was previously only
            // incremented on open (registerMarginOpen) and never decremented on
            // close/liquidation, so the ledger drifted upward over time.
            totalBorrowedByToken[debtCurrency] =
                EswapMarginLib.saturatingSub(totalBorrowedByToken[debtCurrency], borrowedAmount);
        }
        totalCollateralUSDRunning =
            EswapMarginLib.saturatingSub(totalCollateralUSDRunning, positionCollateralUSD[positionId]);
        delete positionCollateralUSD[positionId];
        delete positionBorrowedUSD[positionId];
        {
            uint256 pendingFee = pendingSolverFee[positionId];
            if (pendingFee > 0) {
                pendingSolverFee[positionId] = 0;
                solverFeesReserved[collateralCurrency] -= pendingFee;
                protocolFees[collateralCurrency] += pendingFee;
            }
        }
        if (positionNft != address(0)) { try IPositionNFT(positionNft).burn(positionId) {} catch {} }
        delete positions[positionId];
        delete solverDebts[positionId][solver];
        delete positionSolver[positionId];
    }




    function rebalancePosition(uint256 positionId) external onlyRouter {
        Position storage pos = positions[positionId];
        if (pos.collateralAmount == 0) revert NoActivePosition();
        // V5: rehypothecation removed; nothing to rebalance.
    }    function _distributeRehypothecation(
        PoolKey memory key,
        BalanceDelta removeDelta,
        Currency collateralCurrency,
        uint256 rehypPrincipal_,
        address recipient
    ) internal {
        if (recipient == address(0)) return;
        int256 recoveredCollateral;
        if (Currency.unwrap(collateralCurrency) == Currency.unwrap(key.currency0)) {
            recoveredCollateral = removeDelta.amount0();
        } else {
            recoveredCollateral = removeDelta.amount1();
        }
        // Yield = what the LP band returned beyond the principal that was
        // actually deployed into it (i.e. the accrued fees), NOT beyond the
        // whole position collateral (which would always be zero here).
        int256 yieldAmount =
            recoveredCollateral > int256(rehypPrincipal_) ? recoveredCollateral - int256(rehypPrincipal_) : int256(0);
        if (yieldAmount > 0) {
            if (NativeTokens.isNative(collateralCurrency)) {
                (bool success,) = recipient.call{value: uint256(yieldAmount)}("");
                if (!success) {
                    _creditStrandedYield(collateralCurrency, uint256(yieldAmount));
                }
            } else {
                // [AUDIT HIGH-3] Raw IERC20.transfer + abi.decode(bool) misrouted
                // non-standard tokens (USDT-style empty returns) into a failure,
                // silently donating the solver's LP yield to the insurance fund.
                // Mirror SafeERC20.safeTransfer semantics with a low-level call:
                // an empty return is treated as SUCCESS (recipient actually paid),
                // while a revert or explicit `false` books the yield as insurance.
                (bool ok, bytes memory ret) = address(Currency.unwrap(collateralCurrency)).call(
                    abi.encodeCall(IERC20.transfer, (recipient, uint256(yieldAmount)))
                );
                if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) {
                    // [AUDIT N-01] Book the failed push as CLAIM-BACKED insurance:
                    // settle the tokens still held by the hook into the
                    // PoolManager and mint the matching ERC-6909 claim. The old
                    // bare `insuranceFund +=` left the ledger claiming coverage
                    // the fund could not burn (`_burnableClaims` reads the PM
                    // balance), so shortfalls booked bad debt and the residue
                    // sweep over-reserved stranded raw tokens.
                    _creditStrandedYield(collateralCurrency, uint256(yieldAmount));
                }
            }
        }
    }

    /// @dev [AUDIT N-01] Converts a yield amount that could not be pushed to its
    ///      recipient into claim-backed insurance. The raw tokens are still in
    ///      the hook's wallet, so they are settled back into the PoolManager and
    ///      the equivalent ERC-6909 claim is minted to the hook BEFORE the ledger
    ///      is credited ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â exactly like the liquidation-reward path in `_settle`
    ///      and `seedInsuranceFund`. This keeps
    ///      `insuranceFund <= manager.balanceOf(hook, claimId)` (minus the fee
    ///      reservation) so coverage can actually be burned and
    ///      `sweepableResidue` never treats the stranded amount as free residue.
    function _creditStrandedYield(Currency currency, uint256 amount) internal {
        if (amount == 0) return;
        insuranceFund[currency] += amount;
        _settleToManager(currency, amount);
        manager.mint(address(this), uint256(uint160(Currency.unwrap(currency))), amount);
    }

    function _clearCollateralAccounting(address trader, Currency currency, uint256 amount) internal {
        uint256 collateralId = uint256(uint160(Currency.unwrap(currency)));
        if (_claimBalances[trader][collateralId] < amount) revert ERC6909InsufficientBalance();
        _claimBalances[trader][collateralId] -= amount;
        if (totalCollateral[currency] < amount) revert UnsupportedFeature();
        totalCollateral[currency] -= amount;
    }

    function _bandConsumed(Position storage pos, int24 currentTick, bool isCurrency0) internal view returns (bool) {
        if (currentTick < pos.tickLower || currentTick >= pos.tickUpper) return true;
        int256 width = int256(uint256(uint24(pos.tickUpper - pos.tickLower)));
        int256 consumed = isCurrency0
            ? int256(uint256(uint24(currentTick - pos.tickLower)))
            : int256(uint256(uint24(pos.tickUpper - currentTick)));
        return uint256(consumed) * 10000 >= uint256(width) * bandConsumptionTriggerBps;
    }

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
        // above currentTick so the LP is single-sided in currency0.
        if (isCurrency0) {
            int24 lowerTick = floorGrid + spacing;
            return (lowerTick, lowerTick + spacing * 10);
        }
        // Token1-only: range sits at/below current tick so current price is above it.
        // [S10-C03] Use floorGrid always (Euclidean floor) so upperTick <= currentTick.
        int24 upperTick = floorGrid;
        return (upperTick - spacing * 10, upperTick);
    }

    function isLiquidatable(Position memory pos, PoolKey memory key) public view returns (bool) {
        if (pos.collateralAmount == 0) return false;

        // [AUDIT F-04 liveness] A token with neither a live oracle read nor a
        // cached mark has NO price. Returning `false` keeps view callers (the
        // keeper's `try`) from reverting/masking the condition; the position is
        // simply not actionable until a price exists. Open paths always cache
        // both legs, so this only affects legacy/unpriced state.
        Currency collateralToken = _collateralCurrency(pos, key);
        if (!_priceAvailable(Currency.unwrap(collateralToken))) return false;
        if (!_priceAvailable(Currency.unwrap(_debtCurrency(pos, key)))) return false;

        // [AUDIT F-06] Value the assets the hook ACTUALLY holds, not the book.
        // `pos.collateralAmount` is only rewritten by `rebalancePosition`, which
        // nobody is obliged to call: between rebalances the LP band may already
        // have sold collateral into the debt currency (and back). Valuing the
        // stale book makes the check both premature (liquidating a physically
        // solvent position) and lagging (under-pricing risk until the next
        // rebalance).
        Currency collateralCurrency = _collateralCurrency(pos, key);
        (uint256 collateralValueUsd, uint256 debtLegUsd, bool cached) = _actualValue(pos, key, collateralCurrency);

        uint256 borrowedValueUsd;
        if (pos.borrowedAmount > 0) {
            (borrowedValueUsd,) = _usdOrCache(Currency.unwrap(_debtCurrency(pos, key)), pos.borrowedAmount);
        }

        // [AUDIT F-05] Circuit-breaker mode: when either leg had to fall back to
        // the cached oracle mark, widen the liquidation band by
        // CIRCUIT_BREAKER_BPS instead of reverting. The previous bare
        // `getAmountInUsd` meant ANY feed fault (sequencer restart grace, stale
        // heartbeat, depeg band) disabled every liquidation while `closePosition`
        // ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â which touches no oracle ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â kept working: a free American option for
        // the trader and pure bad debt for the protocol.
        return EswapMarginLib.isLiquidatable(
            collateralValueUsd + debtLegUsd,
            borrowedValueUsd,
            pos.leverage,
            cached ? CIRCUIT_BREAKER_BPS : 0
        );
    }

    /// @dev V5: no rehypothecation. Collateral stays fully available in hook accounting.
    function _actualValue(Position memory pos, PoolKey memory, Currency collateralCurrency)
        internal
        view
        returns (uint256 collateralValueUsd, uint256 debtLegUsd, bool cached)
    {
        (collateralValueUsd, cached) = _usdOrCache(Currency.unwrap(collateralCurrency), pos.collateralAmount);
        return (collateralValueUsd, 0, cached);
    }

    /// @dev Unpacks the cached oracle mark (price high 224 bits, timestamp low 32).
    function _cachedMark(address token) internal view returns (uint256 price, uint256 at) {
        uint256 mark = cachedOracleMark[token];
        price = mark >> 32;
        at = uint32(mark);
    }

    /// @dev [AUDIT F-04 liveness] True when `token` can be priced: either the
    ///      live feed answers with a non-zero value, or a cached mark exists.
    ///      Used by view/gate paths that must degrade to `false` instead of
    ///      reverting `OraclePriceUnavailable`.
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
    ///      read reverts. `cached == true` tells the caller the protocol is
    ///      running on a stale price. Reverts `OraclePriceUnavailable` only when
    ///      neither a live read nor a cached mark exists (a brand-new token with
    ///      no successful open since deployment).
    function _usdOrCache(address token, uint256 amount) internal view returns (uint256 usd, bool cached) {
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

    /// @dev [AUDIT F-05] Records the current oracle mark for `token` as USD per
    ///      WHOLE token (18 decimals). Uses the hook's registry decimals on both
    ///      write and read, so any registry/oracle scale mismatch cancels. Never
    ///      reverts: a failed read leaves the previous mark in place.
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

    /// @dev [AUDIT F-08] Pays `amount` of `currency` to `to` (or its configured
    ///      redirect). A reverting/failing transfer is CREDITED to
    ///      `payoutCredits` instead of reverting the settlement, so one
    ///      blacklisted or non-receiving recipient can never freeze a position
    ///      (nor every position funded by a blacklisted solver). Pull-claim via
    ///      `EswapMarginHookLogic.claimPayout`.
    function _payOrCredit(Currency currency, address to, uint256 amount) internal {
        if (amount == 0 || to == address(0)) return;
        address dest = payoutRedirect[to];
        if (dest == address(0)) dest = to;

        bool success;
        if (NativeTokens.isNative(currency)) {
            (success,) = dest.call{value: amount}("");
        } else {
            (bool ok, bytes memory ret) = address(Currency.unwrap(currency)).call(
                abi.encodeCall(IERC20.transfer, (dest, amount))
            );
            uint256 word;
            assembly ("memory-safe") {
                word := mload(add(ret, 32))
            }
            // Empty returndata is a success for non-standard (USDT-style) tokens.
            success = ok && (ret.length == 0 || word != 0);
        }
        if (!success) {
            payoutCredits[to][currency] += amount;
            payoutCreditsTotal[currency] += amount;
            emit PayoutDeferred(to, currency, amount);
        }
    }

    function _rehypothecationPool(PoolId poolId, PoolKey memory key) internal view returns (PoolKey memory) {
        PoolKey memory sk = standardPoolKeys[poolId];
        if (Currency.unwrap(sk.currency1) != address(0)) return sk;
        // [FIX M-9] When requireStandardPoolKey is set, a position must
        // have a configured standard (deep) pool ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â no silent fallback to the
        // hook's own accounting pool.
        if (requireStandardPoolKey) revert InvalidStandardPoolKey();
        return key;
    }

    function _resolveUnwindPool(PoolId poolId, PoolKey memory key) internal view returns (PoolKey memory) {
        PoolKey memory sk = standardPoolKeys[poolId];
        if (Currency.unwrap(sk.currency1) != address(0)) return sk;
        if (requireStandardPoolKey) revert InvalidStandardPoolKey();
        return key;
    }

    function _collateralCurrency(Position memory pos, PoolKey memory key) internal view returns (Currency) {
        // Use pos.poolId (hook pool id) - key may be the standard pool key whose id differs.
        Currency base = baseCurrency[pos.poolId];
        if (Currency.unwrap(base) == address(0)) base = key.currency0;
        if (pos.isLong) return base;
        return Currency.unwrap(base) == Currency.unwrap(key.currency0) ? key.currency1 : key.currency0;
    }

    function _debtCurrency(Position memory pos, PoolKey memory key) internal view returns (Currency) {
        Currency collateral = _collateralCurrency(pos, key);
        return Currency.unwrap(collateral) == Currency.unwrap(key.currency0) ? key.currency1 : key.currency0;
    }

    function _baseCurrency(PoolKey memory key) internal view returns (Currency) {
        Currency base = baseCurrency[key.toId()];
        return Currency.unwrap(base) == address(0) ? key.currency0 : base;
    }

    function _isLong(PoolKey memory key, Currency boughtCurrency) internal view returns (bool) {
        return Currency.unwrap(boughtCurrency) == Currency.unwrap(_baseCurrency(key));
    }

    /// @dev Unwind-settle a removed LP band. Swaps back only the collateral the
    ///      hook ACTUALLY holds: the band's collateral-currency return PLUS the
    ///      share that never left the accounting pool
    ///      (`collateralAmount - deployedPrincipal`) ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â never the book
    ///      `collateralAmount`, which drifts with the price (FIX C-14). When no
    ///      band was ever deployed, the full book `collateralAmount` sits in the
    ///      accounting pool and is the correct unwind quantity. Then settles the
    ///      transient delta. Returns (`receivedAmount`, `bandProceeds`): the
    ///      unwind-swap output plus the value the band returned in the DEBT
    ///      currency (FIX C-1 ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â already held physically, so the caller just adds
    ///      it to the payout pool).
    /// @dev V5: no rehypothecation band. Collateral is held by hook; unwind swaps it directly.
    function _unwindSimple(
        PoolKey memory key,
        Currency collateralCurrency,
        uint256 collateralAmount,
        uint256 maxUnwind,
        bool enforceFloor
    ) internal returns (uint256 receivedAmount, uint256 bandProceeds, uint256 actualUnwound) {
        bool zeroForOne = Currency.unwrap(collateralCurrency) == Currency.unwrap(key.currency0);
        actualUnwound = collateralAmount > maxUnwind ? maxUnwind : collateralAmount;
        if (actualUnwound > 0) {
            BalanceDelta delta = manager.swap(
                key,
                IPoolManager.SwapParams(zeroForOne, -int256(actualUnwound), EswapMarginLib.sqrtPriceLimit(zeroForOne)),
                ""
            );
            int128 receivedDelta = zeroForOne ? delta.amount1() : delta.amount0();
            receivedAmount = receivedDelta > 0 ? uint256(uint128(receivedDelta)) : 0;
        }
        bandProceeds = 0;
        if (enforceFloor && actualUnwound > 0) {
            _enforceUnwindFloor(key, collateralCurrency, zeroForOne, receivedAmount, actualUnwound);
        }
        _settleTransientDebt(collateralCurrency, actualUnwound);
    }

    function _enforceUnwindFloor(
        PoolKey memory key,
        Currency collateralCurrency,
        bool zeroForOne,
        uint256 receivedAmount,
        uint256 availableCollateral
    ) internal view {
        Currency debtCurrency = zeroForOne ? key.currency1 : key.currency0;
        if (_priceAvailable(Currency.unwrap(debtCurrency)) && _priceAvailable(Currency.unwrap(collateralCurrency))) {
            (uint256 outUsd,) = _usdOrCache(Currency.unwrap(debtCurrency), receivedAmount);
            (uint256 inUsd,) = _usdOrCache(Currency.unwrap(collateralCurrency), availableCollateral);
            uint256 floorUsd = FullMath.mulDiv(inUsd, 10000 - MAX_UNWIND_SLIPPAGE_BPS, 10000);
            if (inUsd > 0 && outUsd < floorUsd) revert UnwindBelowOracleFloor(outUsd, floorUsd);
        }
    }

    function _unwindBand(
        PoolKey memory key,
        PoolId poolId,
        BalanceDelta removeDelta,
        Currency collateralCurrency,
        uint256 collateralAmount,
        uint256 deployedPrincipal,
        bool hadBand,
        uint256 maxUnwind,
        bool enforceFloor
    ) internal returns (uint256 receivedAmount, uint256 bandProceeds, uint256 actualUnwound) {
        bool zeroForOne = Currency.unwrap(collateralCurrency) == Currency.unwrap(key.currency0);
        uint256 availableCollateral = collateralAmount;
        if (hadBand) {
            int128 recoveredCollatInt = zeroForOne ? removeDelta.amount0() : removeDelta.amount1();
            uint256 recovered = recoveredCollatInt > 0 ? uint256(uint128(recoveredCollatInt)) : 0;
            if (recovered > deployedPrincipal) {
                recovered = deployedPrincipal;
            }
            uint256 retained = collateralAmount > deployedPrincipal ? collateralAmount - deployedPrincipal : 0;
            availableCollateral = recovered + retained;
            if (availableCollateral > collateralAmount) availableCollateral = collateralAmount;
        }
        // [P1#3] Partial liquidation unwinds only a capped slice of the available
        // collateral; full close/liquidation pass maxUnwind = type(uint256).max.
        if (availableCollateral > maxUnwind) availableCollateral = maxUnwind;
        actualUnwound = availableCollateral;

        BalanceDelta delta;
        if (availableCollateral > 0) {
            delta = manager.swap(
                _resolveUnwindPool(poolId, key),
                IPoolManager.SwapParams(
                    zeroForOne, -int256(availableCollateral), EswapMarginLib.sqrtPriceLimit(zeroForOne)
                ),
                ""
            );
        }

        int128 receivedDelta = zeroForOne ? delta.amount1() : delta.amount0();
        receivedAmount = receivedDelta > 0 ? uint256(uint128(receivedDelta)) : 0;

        int128 removedDebtInt = zeroForOne ? removeDelta.amount1() : removeDelta.amount0();
        bandProceeds = removedDebtInt > 0 ? uint256(uint128(removedDebtInt)) : 0;

        // [AUDIT F-03] Oracle floor on the realised unwind value. The swap is
        // executed against whatever liquidity the resolved pool offers, at a
        // limit price of "no limit", so an adversary who controls the block can
        // sell the liquidation's collateral into their own thin liquidity and
        // take the difference. The floor compares USD values (so the two legs
        // need not share decimals) of everything recovered against the oracle
        // value of the collateral sold, with MAX_UNWIND_SLIPPAGE_BPS of slack.
        // `_usdOrCache` keeps an oracle outage from re-breaking liquidation
        // liveness (F-05). This is a HARD revert on liquidation paths: the
        // position owner did not choose the timing, so a materially-below-oracle
        // fill is pure value transfer to whoever steers the swap. `closePosition`
        // passes `enforceFloor = false` so a trader's own exit is never stranded.
        if (enforceFloor && availableCollateral > 0) {
            Currency debtCurrency = zeroForOne ? key.currency1 : key.currency0;
            // A fully-unpriced side cannot be floored; `isLiquidatable` already
            // refuses to classify such a position as liquidatable (see F-04
            // liveness fix), so this only guards the degraded path.
            if (_priceAvailable(Currency.unwrap(debtCurrency)) && _priceAvailable(Currency.unwrap(collateralCurrency))) {
                (uint256 outUsd,) = _usdOrCache(Currency.unwrap(debtCurrency), receivedAmount + bandProceeds);
                (uint256 inUsd,) = _usdOrCache(Currency.unwrap(collateralCurrency), availableCollateral);
                uint256 floorUsd = FullMath.mulDiv(inUsd, 10000 - MAX_UNWIND_SLIPPAGE_BPS, 10000);
                if (inUsd > 0 && outUsd < floorUsd) revert UnwindBelowOracleFloor(outUsd, floorUsd);
            }
        }

        _settleTransientDebt(collateralCurrency, availableCollateral);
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

    function _usdValueOf(address token, uint256 amount) internal view returns (uint256) {
        if (address(priceFeed) == address(0)) return 0;
        return priceFeed.getAmountInUsd(token, amount);
    }

    /// @dev [PHASE-0 FIX] Release `amount` of `token` from the open-interest
    ///      counter WITHOUT ever reverting. `PriceFeed._getValidatedPrice`
    ///      reverts `StalePrice` / `OraclePriceOutOfBounds`, so a bare
    ///      `getAmountInUsd` on the close/liquidation path made an entire
    ///      settlement revert ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â stranding the trader's collateral and blocking
    ///      the exit ÃƒÂ¢Ã¢â€šÂ¬Ã¢â‚¬Â over what is only a counter update. Degrades to no-op when
    ///      the feed is unhealthy, leaving `totalOpenInterestUSD` conservatively
    ///      HIGH and therefore under-allocating OI capacity. Deliberately NOT
    ///      used on the open path, where a stale feed must still hard-block entry.
    function _releaseOpenInterest(uint256 positionId, address token, uint256 amount, uint256 totalBorrowed) internal {
        if (amount == 0) return;
        uint256 stored = positionBorrowedUSD[positionId];
        if (stored > 0) {
            uint256 releaseUsd = totalBorrowed == 0 ? stored : FullMath.mulDiv(stored, amount, totalBorrowed);
            if (releaseUsd > stored) releaseUsd = stored;
            positionBorrowedUSD[positionId] = stored - releaseUsd;
            totalOpenInterestUSD = EswapMarginLib.saturatingSub(totalOpenInterestUSD, releaseUsd);
            return;
        }
        if (address(priceFeed) == address(0)) return;
        try priceFeed.getAmountInUsd(token, amount) returns (uint256 usd) {
            totalOpenInterestUSD = EswapMarginLib.saturatingSub(totalOpenInterestUSD, usd);
        } catch {
            return;
        }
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

    function _protocolFeeFor(address trader) internal view returns (uint256) {
        uint256 custom = addressProtocolFeeBps[trader];
        return custom > 0 ? custom : reserveFactor;
    }

    /// @dev Leverage-tiered open fee: base fee scales with leverage/2 (2x keeps
    ///      the configured reserveFactor; 5x = 2.5x, 10x = 5x, 20x = 10x),
    ///      hard-capped at the 100 bps protocol maximum. Higher-leverage opens
    ///      consume more solver/vault financing capacity, so they carry more fee.
    function _tieredOpenFee(address trader, uint256 leverage) internal view returns (uint256) {
        uint256 base = _protocolFeeFor(trader);
        uint256 mult = leverage > 2 ? leverage : 2;
        uint256 fee = (base * mult) / 2;
        return fee > 100 ? 100 : fee;
    }

    /// @dev Close profit share helper. Returns the trader payout net of the
    ///      performance share plus the protocol and solver cuts. Degrades to
    ///      zero fee (never blocks a close) when no price or basis is available.
    function _closeProfitShare(uint256 positionId, address solver, Currency debtCurrency, uint256 traderPayout)
        internal
        returns (uint256 netTraderPayout, uint256 protocolCut, uint256 solverCut)
    {
        netTraderPayout = traderPayout;
        if (address(priceFeed) == address(0)) return (netTraderPayout, 0, 0);
        uint256 basisUsd = positionCollateralUSD[positionId];
        uint256 leverage = positions[positionId].leverage;
        if (basisUsd == 0 || leverage == 0) return (netTraderPayout, 0, 0);
        uint256 payoutUsd;
        try priceFeed.getAmountInUsd(Currency.unwrap(debtCurrency), traderPayout) returns (uint256 value) {
            payoutUsd = value;
        } catch {
            return (netTraderPayout, 0, 0);
        }
        uint256 marginUsd = basisUsd / leverage;
        if (payoutUsd <= marginUsd) return (netTraderPayout, 0, 0);
        uint256 feeUsd = ((payoutUsd - marginUsd) * CLOSE_PROFIT_SHARE_BPS) / 10000;
        uint256 feeTokens = FullMath.mulDiv(feeUsd, traderPayout, payoutUsd);
        if (feeTokens == 0) return (netTraderPayout, 0, 0);
        if (feeTokens > traderPayout) feeTokens = traderPayout;
        netTraderPayout = traderPayout - feeTokens;
        uint256 share = solverFeeShareBps;
        if (solver != address(0) && share > 0) {
            solverCut = (feeTokens * share) / 10000;
            protocolCut = feeTokens - solverCut;
        } else {
            protocolCut = feeTokens;
        }
    }

    /// @dev [EIP-170 rebalance] Hosted here (instead of EswapMarginHook, which had
    ///       creaked past the 24,576 runtime cap) so the router's unlocks can open
    ///       positions. Mirrors the semantics previously living in the hook: the
    ///       PoolManager invokes this via the hook's fallback ÃƒÂ¢Ã¢â‚¬Â Ã¢â‚¬â„¢ delegatecall, so it
    ///       runs against the hook's shared storage and transient slots.
    function afterSwap(address, PoolKey memory key, IPoolManager.SwapParams calldata params, BalanceDelta delta, bytes calldata data)
        external
        override
        onlyPoolManager
        returns (bytes4, int128)
    {
        // Record last oracle sqrtPriceX96 for oracle price-capping test
        (uint160 sqrtPriceX96,,,) = _slot0(key.toId());
        if (sqrtPriceX96 > 0) lastOraclePrice[key.toId()] = sqrtPriceX96;

        if (data.length == 0) return (IHooks.afterSwap.selector, 0);

        // Decode only the discriminant first: JIT hookData is (bool,address,uint256)
        // while margin hookData is (bool,uint8,address), so decoding the full
        // margin tuple would revert on JIT swaps.
        bool isMargin = abi.decode(data, (bool));
        if (!isMargin) return (IHooks.afterSwap.selector, 0);

        (, , address trader) = abi.decode(data, (bool, uint8, address));
        if (trader != address(0)) {
            // V5: multiple positions per trader/pool allowed.

            uint256 borrow = _getKey(BORROW_BASE, trader).tloadUint();
            // Delta is provided from the swapper's perspective: the received currency
            // is positive (the output of the swap), regardless of zeroForOne direction.
            int128 rawAmount = params.zeroForOne ? delta.amount1() : delta.amount0();
            if (rawAmount <= 0) revert SwapOutputZero();
            uint256 boughtAmount = uint256(int256(rawAmount));
            Currency boughtCurrency = params.zeroForOne ? key.currency1 : key.currency0;

            // STEP 2: Custom Accounting & Hook-Held Collateral (ERC-6909)
            // The Router mints the collateral as ERC-6909 claims held by THIS hook
            // (the custodian) inside the unlock callback. No mint here: minting in
            // afterSwap would create an unpayable -amount delta for the hook against
            // the real PoolManager (CurrencyNotSettled at unlock exit).
            uint256 levRaw = _getKey(LEVERAGE_BASE, trader).tloadUint();
            uint256 protocolReserve = (boughtAmount * _tieredOpenFee(trader, levRaw)) / 10000;
            uint256 positionCollateral = boughtAmount - protocolReserve;

            uint256 positionId = ++nextPositionId;
            latestPositionId[key.toId()][trader] = positionId;
            // See registerMarginOpen: skip the cold SSTORE when a standard
            // execution pool is already registered for this pool.
            if (standardPoolKeys[key.toId()].tickSpacing == 0) positionPoolKeys[key.toId()] = key;

            uint256 solverFee;
            if (borrow > 0 && solverFeeShareBps > 0 && protocolReserve > 0) {
                solverFee = (protocolReserve * solverFeeShareBps) / 10000;
                if (solverFee > 0) {
                    pendingSolverFee[positionId] = solverFee;
                    solverFeesReserved[boughtCurrency] += solverFee;
                    emit SolverFeePendingRecorded(positionId, boughtCurrency, solverFee);
                }
            }
            protocolFees[boughtCurrency] += (protocolReserve - solverFee);
            // Hook-side ledger of trader-held collateral claims (mirrors the
            // ERC-6909 claims the router mints to this hook on the PM singleton).
            _claimBalances[trader][uint256(uint160(Currency.unwrap(boughtCurrency)))] += positionCollateral;
            totalCollateral[boughtCurrency] += positionCollateral;

            if (positionCollateral > 0) {
                uint256 collateralUsd = _usdValueOf(Currency.unwrap(boughtCurrency), positionCollateral);
                totalCollateralUSDRunning += collateralUsd;
                positionCollateralUSD[positionId] = collateralUsd;
            }

            _registerCurrency(boughtCurrency);
            // Track borrow for protocol-wide health view
            Currency borrowedToken = params.zeroForOne ? key.currency0 : key.currency1;
            totalBorrowedByToken[borrowedToken] += borrow;
            _registerCurrency(borrowedToken);

            if (borrow > 0) {
                uint256 tradeOIUsd = _usdValueOf(Currency.unwrap(borrowedToken), borrow);
                totalOpenInterestUSD += tradeOIUsd;
                positionBorrowedUSD[positionId] = tradeOIUsd;
            }

            positions[positionId] = Position({
                poolId: key.toId(),
                trader: trader,
                collateralAmount: positionCollateral,
                borrowedAmount: borrow,
                leverage: uint8(levRaw),
                isLong: _isLong(key, boughtCurrency),
                liquidationSqrtPrice: 0,
                tickLower: 0,
                tickUpper: 0,
                liquidity: 0
            });
            if (positionNft != address(0)) { IPositionNFT(positionNft).mint(trader, positionId); }

            // [AUDIT F-05] Refresh the cached oracle marks from this non-view
            // path. The health check degrades to these when the live feed
            // reverts, so an oracle outage can no longer switch liquidation off.
            _cachePrice(Currency.unwrap(boughtCurrency));
            if (borrow > 0) _cachePrice(Currency.unwrap(borrowedToken));

            // [AUDIT S12-09] Reject a high-leverage (>=10x) open that is already
            // below the 105% maintenance threshold in the block it opens.
            if (borrow > 0) {
                uint8 lev = positions[positionId].leverage;
                if (lev >= 10) {
                    uint256 collUsd = positionCollateralUSD[positionId];
                    uint256 debtUsd = _usdValueOf(Currency.unwrap(borrowedToken), borrow);
                    if (collUsd > 0 && debtUsd > 0 && EswapMarginLib.isLiquidatable(collUsd, debtUsd, lev)) {
                        revert PositionOpensLiquidatable();
                    }
                }
            }

            // [I1] Clear every margin transient slot, not only the reentrancy guard.
            _getKey(TRADER_BASE, trader).tstore(bytes32(0));
            _getKey(BORROW_BASE, trader).tstore(bytes32(0));
            _getKey(LEVERAGE_BASE, trader).tstore(bytes32(0));
            emit HookSwap(key.toId(), trader, delta.amount0(), delta.amount1(), 0);
        }
        return (IHooks.afterSwap.selector, 0);
    }
}