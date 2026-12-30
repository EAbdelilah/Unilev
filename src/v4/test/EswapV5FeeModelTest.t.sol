// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {V5LegacyCompat} from "./V5LegacyCompat.sol";

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapMarginHookLogic2} from "../EswapMarginHookLogic2.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {BalanceDeltaLibrary} from "../types/BalanceDelta.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

/// @notice V5 revenue-lever unit tests:
///   - leverage-tiered open fee (2x/3x/5x/10x/20x + 100 bps cap)
///   - voluntary close profit share (10% of net trader profit, solver/protocol split)
///   - losing closes and liquidations pay no close profit fee
contract EswapV5FeeModelTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    address public solver = address(0x2BB);
    address public trader = address(0x7EA);

    function setUp() public override {
        manager = new PoolManagerCallbackMock();
        priceFeed = new PriceFeedMock();

        token0 = new ERC20Mock("Token 0", "TK0");
        token1 = new ERC20Mock("Token 1", "TK1");

        address hookAddress = address(uint160((1 << 159) | (1 << 158) | (1 << 153) | (1 << 152) | (1 << 148)));
        (address _hookLogic, address _hookLogic2) = EswapHookDeployLib.deployLogic(address(manager), address(priceFeed));
        deployCodeTo("EswapMarginHook.sol:EswapMarginHook", abi.encode(manager, priceFeed, _hookLogic, _hookLogic2, address(this)), hookAddress);
        hook = EswapMarginHook(payable(hookAddress));

        router = new EswapRouter(manager);
        router.setTrustedHook(address(hook));

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });

        hook.setRouterAndMinCollateralUsd(address(router), 0);
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        manager.setSlot0(key.toId(), 79228162514264337593543950336, 0);
    }

    // --- Tiered open fee ---

    function _openShortFor(address who, uint256 margin, uint8 leverage, uint256 bought) internal returns (uint256 pid) {
        bytes memory data = abi.encode(true, leverage, who);
        vm.prank(address(manager));
        hook.beforeSwap(
            address(router),
            key,
            IPoolManager.SwapParams(true, -int256(margin), 0),
            data
        );
        vm.prank(address(manager));
        hook.afterSwap(
            address(router),
            key,
            IPoolManager.SwapParams(true, -int256(margin * uint256(leverage)), 0),
            BalanceDeltaLibrary.toBalanceDelta(-int128(int256(margin * uint256(leverage))), int128(int256(bought))),
            data
        );
        pid = hook.latestPositionId(key.toId(), who);
    }

    function test_TieredOpenFee_ScalesWithLeverage() public {
        EswapMarginHookLogic(payable(address(hook))).setMaxLeverageForPool(key.toId(), 20);
        uint256 margin = 10 ether;

        uint8[5] memory levs = [2, 3, 5, 10, 20];
        uint256[5] memory expectedFeeBps = [uint256(10), 15, 25, 50, 100];

        for (uint256 i = 0; i < levs.length; i++) {
            address who = address(uint160(0x1000 + i));
            uint256 notional = margin * uint256(levs[i]);
            // 2% venue spread cushion keeps high-leverage opens above maintenance.
            uint256 bought = (notional * 102) / 100;
            uint256 pid = _openShortFor(who, margin, levs[i], bought);

            (, address posTrader, uint256 collateral, uint256 borrowed, uint8 lev,,,,,) = hook.positions(pid);
            uint256 expectedCollateral = bought - (bought * expectedFeeBps[i]) / 10_000;

            assertEq(posTrader, who, "trader");
            assertEq(lev, levs[i], "leverage recorded");
            assertEq(borrowed, notional - margin, "borrow");
            assertEq(collateral, expectedCollateral, "collateral net of tiered fee");
            assertEq(hook.protocolFeeFor(who), 10, "base fee unchanged for backward compat");
        }
    }

    function test_TieredOpenFee_CappedAt100Bps() public {
        // A 60 bps per-address fee at 5x would be 150 bps; the 100 bps cap binds.
        address vip = address(0x6001);
        hook.setAddressProtocolFee(vip, 60);
        uint256 margin = 10 ether;
        uint256 bought = 102 ether;
        uint256 pid = _openShortFor(vip, margin, 5, bought);

        (, , uint256 collateral,,,,,,,) = hook.positions(pid);
        assertEq(collateral, bought - (bought * 100) / 10_000, "open fee hard-capped at 100 bps");

        // 2x keeps the configured base fee (60 bps), untouched by the cap.
        address vip2 = address(0x6002);
        hook.setAddressProtocolFee(vip2, 60);
        uint256 pid2 = _openShortFor(vip2, margin, 2, bought);
        (, , uint256 collateral2,,,,,,,) = hook.positions(pid2);
        assertEq(collateral2, bought - (bought * 60) / 10_000, "2x uses configured base fee");
    }

    // --- Close profit share ---

    /// @dev Opens a 3x short for `trader`: 10 token0 margin -> 28 token1 bought,
    ///      20 token0 borrow. Solver registers the 20 token0 debt.
    function _openShort3xForProfit() internal returns (uint256 pid) {
        priceFeed.setPrice(address(token0), 1e18);
        priceFeed.setPrice(address(token1), 1e18);
        pid = _openShortFor(trader, 10 ether, 3, 28 ether);
        router.setSolverWhitelist(solver, true);
        vm.prank(address(router));
        hook.registerSolverDebt(pid, solver, 20 ether);
    }

    function test_CloseProfit_ChargesShareAndSplitsSolverProtocol() public {
        uint256 pid = _openShort3xForProfit();
        uint256 basisUsd = hook.positionCollateralUSD(pid);
        assertGt(basisUsd, 0, "basis recorded");
        uint256 marginUsd = basisUsd / 3;

        // Fund the hook so mock take() (claim-only) still leaves raw tokens for payouts.
        token0.mint(address(hook), 100 ether);
        token1.mint(address(hook), 100 ether);

        // Closing unwind swaps 27.958 token1 into 40 token0 (profit).
        manager.setNextSwapDelta(40 ether, -27.958 ether);

        uint256 traderPayout = 40 ether - 20 ether; // after solver principal
        uint256 payoutUsd = 20 ether; // 1e18 price
        uint256 feeUsd = ((payoutUsd - marginUsd) * 1000) / 10_000;
        uint256 feeTokens = (feeUsd * traderPayout) / payoutUsd;
        uint256 solverCut = (feeTokens * 5000) / 10_000;
        uint256 protocolCut = feeTokens - solverCut;
        assertGt(feeTokens, 0, "fee must be non-zero in this scenario");

        uint256 solverBefore = token0.balanceOf(solver);
        uint256 traderBefore = token0.balanceOf(trader);
        uint256 protoFeesBefore = hook.protocolFees(key.currency0);
        uint256 claimBefore = manager.balanceOf(address(hook), uint256(uint160(address(token0))));

        vm.expectEmit(true, true, false, true, address(hook));
        emit EswapMarginHookLogic2.CloseProfitFeeTaken(pid, key.currency0, protocolCut, solverCut);

        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, solver, 0);

        // Solver is made whole on principal plus its share of the profit fee.
        assertEq(token0.balanceOf(solver) - solverBefore, 20 ether + solverCut, "solver principal + profit share");
        // Trader receives net profit after the performance share.
        assertEq(token0.balanceOf(trader) - traderBefore, traderPayout - feeTokens, "trader payout net of fee");
        // Protocol cut is ledgered and backed by a PoolManager claim.
        assertEq(hook.protocolFees(key.currency0) - protoFeesBefore, protocolCut, "protocol fee ledger");
        // Mock take() credits ERC-6909 claim balance (no real-token move), so the
        // delta includes the 40 ether unwind take plus the minted protocol-cut claim.
        assertEq(
            manager.balanceOf(address(hook), uint256(uint160(address(token0)))) - claimBefore,
            40 ether + protocolCut,
            "protocol cut parked as PM claim"
        );
        assertEq(solverCut + protocolCut, feeTokens, "fee fully split");
        (, address posTraderAfter,,,,,,,,) = hook.positions(pid);
        assertEq(posTraderAfter, address(0), "position cleared");
    }

    function test_CloseProfit_LosingClosePaysNothing() public {
        uint256 pid = _openShort3xForProfit();
        token0.mint(address(hook), 100 ether);
        token1.mint(address(hook), 100 ether);

        // Default mock unwind returns 96%: 27.958 token1 -> 26.83968 token0.
        uint256 received = (27.958 ether * 96) / 100;
        uint256 traderPayout = received - 20 ether; // 6.83968 < margin basis
        assertLt(traderPayout, hook.positionCollateralUSD(pid) / 3, "loss scenario confirmed");

        uint256 solverBefore = token0.balanceOf(solver);
        uint256 traderBefore = token0.balanceOf(trader);
        uint256 protoFeesBefore = hook.protocolFees(key.currency0);

        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, solver, 0);

        assertEq(token0.balanceOf(solver) - solverBefore, 20 ether, "solver only made whole");
        assertEq(token0.balanceOf(trader) - traderBefore, traderPayout, "trader keeps full payout");
        assertEq(hook.protocolFees(key.currency0), protoFeesBefore, "no profit fee on a loss");
    }

    function test_CloseProfit_NoSolverRoutesWholeFeeToProtocol() public {
        priceFeed.setPrice(address(token0), 1e18);
        priceFeed.setPrice(address(token1), 1e18);

        // 1x position, no solver debt ledger -> solver is address(0).
        uint256 pid = _openShortFor(trader, 10 ether, 1, 10 ether);
        uint256 marginUsd = hook.positionCollateralUSD(pid); // leverage 1
        assertEq(marginUsd, 9.99 ether, "1x basis net of 10 bps open fee");

        token0.mint(address(hook), 100 ether);
        token1.mint(address(hook), 100 ether);
        manager.setNextSwapDelta(20 ether, -9.99 ether);

        uint256 traderPayout = 20 ether; // no borrow to repay
        uint256 feeUsd = ((traderPayout - marginUsd) * 1000) / 10_000;
        uint256 feeTokens = (feeUsd * traderPayout) / traderPayout; // payoutUsd == payout at 1e18

        uint256 traderBefore = token0.balanceOf(trader);
        uint256 protoFeesBefore = hook.protocolFees(key.currency0);

        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, address(0), 0);

        assertEq(token0.balanceOf(trader) - traderBefore, traderPayout - feeTokens, "trader net of full fee");
        assertEq(hook.protocolFees(key.currency0) - protoFeesBefore, feeTokens, "no solver => protocol gets all");
    }

    function test_CloseProfit_LiquidationPaysNoProfitFee() public {
        _openShort3xForProfit();
        // Make the 3x short liquidatable: token1 price drops.
        priceFeed.setPrice(address(token1), 0.5e18);
        priceFeed.setPrice(address(token0), 1e18);
        token0.mint(address(hook), 100 ether);
        token1.mint(address(hook), 100 ether);
        manager.setNextSwapDelta(30 ether, -27.958 ether);

        uint256 traderBefore = token0.balanceOf(trader);
        uint256 protoFeesBefore = hook.protocolFees(key.currency0);

        vm.prank(address(0x1AA));
        V5LegacyCompat.routerLiquidate(address(router), address(hook), key, trader, 0);

        // Only the 10% liquidation-reward cut (3% of 10 ether surplus = 0.3 -> 0.03) hits protocol fees.
        assertEq(hook.protocolFees(key.currency0) - protoFeesBefore, 0.03 ether, "no close profit fee on liquidation");
        assertEq(token0.balanceOf(trader) - traderBefore, 9.65 ether, "trader gets liquidation remainder only");
    }
}
