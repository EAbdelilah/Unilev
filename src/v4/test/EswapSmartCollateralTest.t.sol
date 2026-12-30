// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {V5LegacyCompat} from "./V5LegacyCompat.sol";

import {BaseV4Test} from "./BaseV4Test.t.sol";
import {BeforeSwapDelta} from "../types/BeforeSwapDelta.sol";
import {Currency} from "../types/Currency.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {BalanceDeltaLibrary} from "../types/BalanceDelta.sol";

/// @notice V5 semantics: collateral stays in the hook (no rehypothecation, no
///         LP band), so `deployCollateral` is a no-op and no band yield exists.
///         These tests pin that removal and keep the settlement accounting
///         (solver principal repayment, unwind-swap take) covered.
contract EswapSmartCollateralTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    function setUp() public override {
        super.setUp();
        hook.setRouterAndMinCollateralUsd(address(this), 0);
    }

    /// @dev Opens a short position through the hook's before/after swap path and
    ///      mints the ERC-6909 collateral claims the router would mint.
    function _openShort(uint8 leverage, uint256 margin, uint256 borrow, uint256 bought, bool doubleClaims)
        internal
    {
        bytes memory data = abi.encode(true, leverage, address(this));
        vm.startPrank(address(manager));
        hook.beforeSwap(address(this), key, IPoolManager.SwapParams(true, -int128(int256(margin)), 0), data);
        hook.afterSwap(
            address(this),
            key,
            IPoolManager.SwapParams(true, -int128(int256(margin + borrow)), 0),
            BalanceDeltaLibrary.toBalanceDelta(-int128(int256(margin + borrow)), int128(uint128(bought))),
            data
        );
        vm.stopPrank();
        manager.mint(
            address(hook),
            uint256(uint160(address(token1))),
            doubleClaims ? bought * 2 : bought
        );
    }

    function test_SmartCollateral_Rehypothecation() public {
        _openShort(5, 100 ether, 400 ether, 480 ether, false);

        hook.deployCollateral(key, address(this));

        (
            address trader,
            uint256 collateral,
            uint256 borrow,
            uint8 lev,
            bool isLong,,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity
        ) = V5LegacyCompat.positions(address(hook), key.toId(), address(this));

        assertEq(trader, address(this));
        // positionCollateral = 480 ether * 9975/10000 (25 bps tiered fee at 5x)
        assertEq(collateral, (480 ether * 9975) / 10000);
        assertEq(borrow, 400 ether); // 100 * (5-1)
        assertEq(lev, 5);
        assertFalse(isLong);
        // V5: no rehypothecation band is deployed.
        assertEq(tickLower, 0, "V5: no band ticks");
        assertEq(tickUpper, 0, "V5: no band ticks");
        assertEq(liquidity, 0, "V5: no band liquidity");
    }

    function test_ModifyLiquidityDelta_Netting_NegativeSettledOnDeploy() public {
        _openShort(5, 100 ether, 400 ether, 480 ether, false);

        // A negative modify-liquidity delta would have required the hook to settle.
        manager.setNextModifyLiquidityDelta(-int128(200 ether), 0);

        uint256 settleBefore = manager.settleCount();
        uint256 takeBefore = manager.takeCount();
        token0.mint(address(hook), 200 ether);
        hook.deployCollateral(key, address(this));

        // V5: deployCollateral is a no-op, so no liquidity delta is settled/taken.
        assertEq(manager.settleCount(), settleBefore, "V5 deployCollateral settles nothing");
        assertEq(manager.takeCount(), takeBefore, "V5 deployCollateral takes nothing");
        (,,,,,,,, uint128 deployedLiquidity) = V5LegacyCompat.positions(address(hook), key.toId(), address(this));
        assertEq(deployedLiquidity, 0);
    }

    function test_ModifyLiquidityDelta_Netting_PositiveTakenOnClose() public {
        _openShort(5, 100 ether, 400 ether, 480 ether, true);

        hook.deployCollateral(key, address(this));

        // A positive modify-liquidity delta would have been taken on close.
        manager.setCurrencyDelta(address(hook), key.currency0, 0);
        manager.setNextModifyLiquidityDelta(int128(300 ether), int128(100 ether));

        uint256 takeBefore = manager.takeCount();
        token0.mint(address(hook), 500 ether);
        token1.mint(address(hook), 500 ether);
        V5LegacyCompat.closePosition(address(hook), key, address(this), address(0), 0);

        // V5: no band removal takes; only the settlement take for the unwind output.
        assertEq(manager.takeCount(), takeBefore + 1, "only the unwind-settlement take in V5");
    }

    function test_RehypothecationYield_PaidToSolverOnClose() public {
        // SHORT (zeroForOne=true): collateral = currency1 (token1), debt = currency0 (token0)
        address solver = address(0xBEEF);
        _openShort(5, 100 ether, 400 ether, 480 ether, true);

        V5LegacyCompat.registerSolverDebt(address(hook), key.toId(), address(this), solver, 400 ether);
        hook.deployCollateral(key, address(this));

        assertEq(
            V5LegacyCompat.positionSolver(address(hook), key.toId(), address(this)),
            solver,
            "solver must back the leveraged position"
        );

        token1.mint(address(hook), 500 ether);
        token0.mint(address(hook), 500 ether);

        uint256 solverToken1Before = token1.balanceOf(solver);
        uint256 solverToken0Before = token0.balanceOf(solver);

        V5LegacyCompat.closePosition(address(hook), key, address(this), solver, 0);

        // V5: no band yield exists; the solver is repaid its principal only.
        assertEq(token1.balanceOf(solver) - solverToken1Before, 0, "V5: no rehypothecation yield");
        assertEq(token0.balanceOf(solver) - solverToken0Before, 400 ether, "solver principal repayment");
    }

    function test_RehypothecationYield_NoSolver_ReturnsToTrader() public {
        // Leverage = 1 (no solver).
        _openShort(1, 100 ether, 0, 99.9 ether, true);

        hook.deployCollateral(key, address(this));

        token1.mint(address(hook), 110 ether);
        token0.mint(address(hook), 100 ether);

        uint256 traderToken0Before = token0.balanceOf(address(this));
        V5LegacyCompat.closePosition(address(hook), key, address(this), address(0), 0);

        // No solver registered -> the unwind proceeds go to the trader.
        assertGt(token0.balanceOf(address(this)) - traderToken0Before, 0, "trader keeps the close proceeds");
    }

    function test_RehypothecationYield_OutOfRange_NoLeakToSolver() public {
        address solver = address(0xBEEF);
        _openShort(5, 100 ether, 400 ether, 480 ether, true);

        V5LegacyCompat.registerSolverDebt(address(hook), key.toId(), address(this), solver, 400 ether);
        hook.deployCollateral(key, address(this));

        token0.mint(address(hook), 800 ether);
        token1.mint(address(hook), 479.52 ether);

        uint256 solverToken0Before = token0.balanceOf(solver);
        uint256 solverToken1Before = token1.balanceOf(solver);

        V5LegacyCompat.closePosition(address(hook), key, address(this), solver, 0);

        assertEq(
            token0.balanceOf(solver) - solverToken0Before,
            400 ether,
            "solver gets principal only, no other-currency leak"
        );
        // No collateral surplus exists, so no collateral-currency yield either.
        assertEq(token1.balanceOf(solver) - solverToken1Before, 0, "no collateral yield when out of range");
    }
}
