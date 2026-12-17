// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;

import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";

/// @title V5LegacyCompat
/// @notice Test-only adapter mapping the legacy V4 (PoolId,trader)-keyed
///         position surface onto the V5 positionId/ERC-721 API. It lets the
///         pre-V5 test corpus compile while call sites are progressively
///         migrated to positionId.
interface IEswapHookV5Compat {
    function latestPositionId(PoolId poolId, address trader) external view returns (uint256);
    function positions(uint256 positionId)
        external
        view
        returns (
            PoolId,
            address,
            uint256,
            uint256,
            uint8,
            bool,
            uint160,
            int24,
            int24,
            uint128
        );
    function positionSolver(uint256 positionId) external view returns (address);
    function solverDebts(uint256 positionId, address solver)
        external
        view
        returns (address, uint256, uint256);
    function isPositionLiquidatable(uint256 positionId) external view returns (bool);
    function isPositionPriced(uint256 positionId) external view returns (bool);
    function positionCurrencies(uint256 positionId) external view returns (Currency, Currency);
    function positionCollateralUSD(uint256 positionId) external view returns (uint256);
    function positionEpoch(bytes32 poolId, address trader) external view returns (uint256);
    function closePosition(uint256 positionId, address solver, uint256 minAmountOut) external;
    function executeLiquidation(uint256 positionId, uint256 minAmountOut, address liquidator) external;
    function partialLiquidation(
        uint256 positionId,
        uint256 minAmountOut,
        address liquidator,
        uint256 liquidationBps
    ) external;
    function registerSolverDebt(uint256 positionId, address solver, uint256 principal) external;
    function rebalancePosition(uint256 positionId) external;
}

interface IEswapRouterV5Compat {
    function closePosition(address hook, uint256 positionId, address solver, uint256 minAmountOut) external;
    function closePosition(address hook, PoolId poolId, address trader, address solver, uint256 minAmountOut) external;
    function liquidate(address hook, uint256 positionId, uint256 minAmountOut) external;
    function liquidate(address hook, PoolId poolId, address trader, uint256 minAmountOut) external;
    function partialLiquidate(address hook, uint256 positionId, uint256 minAmountOut, uint256 liquidationBps)
        external;
    function partialLiquidate(
        address hook,
        PoolId poolId,
        address trader,
        uint256 minAmountOut,
        uint256 liquidationBps
    ) external;
    function rebalance(address hook, uint256 positionId) external;
    function rebalance(address hook, PoolId poolId, address trader) external;
}

library V5LegacyCompat {
    using PoolIdLibrary for PoolKey;

    function positionId(address hook, PoolId poolId, address trader) internal view returns (uint256) {
        return IEswapHookV5Compat(hook).latestPositionId(poolId, trader);
    }

    function positionId(address hook, PoolKey memory key, address trader) internal view returns (uint256) {
        return IEswapHookV5Compat(hook).latestPositionId(key.toId(), trader);
    }

    function positions(address hook, PoolId poolId, address trader)
        internal
        view
        returns (address, uint256, uint256, uint8, bool, uint160, int24, int24, uint128)
    {
        (, address t, uint256 c, uint256 b, uint8 l, bool lng, uint160 lsp, int24 tl, int24 tu, uint128 liq) =
            IEswapHookV5Compat(hook).positions(positionId(hook, poolId, trader));
        return (t, c, b, l, lng, lsp, tl, tu, liq);
    }

    function positions(address hook, PoolKey memory key, address trader)
        internal
        view
        returns (address, uint256, uint256, uint8, bool, uint160, int24, int24, uint128)
    {
        return positions(hook, key.toId(), trader);
    }

    function positionSolver(address hook, PoolId poolId, address trader) internal view returns (address) {
        return IEswapHookV5Compat(hook).positionSolver(positionId(hook, poolId, trader));
    }

    function positionSolver(address hook, PoolKey memory key, address trader) internal view returns (address) {
        return positionSolver(hook, key.toId(), trader);
    }

    function solverDebts(address hook, PoolId poolId, address trader, address solver)
        internal
        view
        returns (address, uint256, uint256)
    {
        return IEswapHookV5Compat(hook).solverDebts(positionId(hook, poolId, trader), solver);
    }

    function solverDebts(address hook, PoolKey memory key, address trader, address solver)
        internal
        view
        returns (address, uint256, uint256)
    {
        return solverDebts(hook, key.toId(), trader, solver);
    }

    function isPositionLiquidatable(address hook, PoolKey memory key, address trader) internal view returns (bool) {
        return IEswapHookV5Compat(hook).isPositionLiquidatable(positionId(hook, key, trader));
    }

    function isPositionPriced(address hook, PoolKey memory key, address trader) internal view returns (bool) {
        return IEswapHookV5Compat(hook).isPositionPriced(positionId(hook, key, trader));
    }

    function positionCurrencies(address hook, PoolKey memory key, address trader)
        internal
        view
        returns (Currency, Currency)
    {
        return IEswapHookV5Compat(hook).positionCurrencies(positionId(hook, key, trader));
    }

    function positionCollateralUSD(address hook, PoolId poolId, address trader) internal view returns (uint256) {
        return IEswapHookV5Compat(hook).positionCollateralUSD(positionId(hook, poolId, trader));
    }

    function positionEpoch(address hook, PoolId poolId, address trader) internal view returns (uint256) {
        return IEswapHookV5Compat(hook).positionEpoch(PoolId.unwrap(poolId), trader);
    }

    function closePosition(address hook, PoolKey memory key, address trader, address solver, uint256 minAmountOut)
        internal
    {
        IEswapHookV5Compat(hook).closePosition(positionId(hook, key, trader), solver, minAmountOut);
    }

    function executeLiquidation(
        address hook,
        PoolKey memory key,
        address trader,
        uint256 minAmountOut,
        address liquidator
    ) internal {
        IEswapHookV5Compat(hook).executeLiquidation(positionId(hook, key, trader), minAmountOut, liquidator);
    }

    function partialLiquidation(
        address hook,
        PoolKey memory key,
        address trader,
        uint256 minAmountOut,
        address liquidator,
        uint256 liquidationBps
    ) internal {
        IEswapHookV5Compat(hook).partialLiquidation(
            positionId(hook, key, trader), minAmountOut, liquidator, liquidationBps
        );
    }

    function registerSolverDebt(address hook, PoolId poolId, address trader, address solver, uint256 principal)
        internal
    {
        IEswapHookV5Compat(hook).registerSolverDebt(positionId(hook, poolId, trader), solver, principal);
    }

    function registerSolverDebt(address hook, PoolKey memory key, address trader, address solver, uint256 principal)
        internal
    {
        registerSolverDebt(hook, key.toId(), trader, solver, principal);
    }

    function rebalancePosition(address hook, PoolKey memory key, address trader) internal {
        IEswapHookV5Compat(hook).rebalancePosition(positionId(hook, key, trader));
    }

    function routerClosePosition(
        address router,
        address hook,
        PoolKey memory key,
        address trader,
        address solver,
        uint256 minAmountOut
    ) internal {
        IEswapRouterV5Compat(router).closePosition(hook, key.toId(), trader, solver, minAmountOut);
    }

    function routerLiquidate(address router, address hook, PoolKey memory key, address trader, uint256 minAmountOut)
        internal
    {
        IEswapRouterV5Compat(router).liquidate(hook, key.toId(), trader, minAmountOut);
    }

    function routerPartialLiquidate(
        address router,
        address hook,
        PoolKey memory key,
        address trader,
        uint256 minAmountOut,
        uint256 liquidationBps
    ) internal {
        IEswapRouterV5Compat(router).partialLiquidate(hook, key.toId(), trader, minAmountOut, liquidationBps);
    }

    function routerRebalance(address router, address hook, PoolKey memory key, address trader) internal {
        IEswapRouterV5Compat(router).rebalance(hook, key.toId(), trader);
    }
}
