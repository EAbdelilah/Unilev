// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {V5LegacyCompat} from "./V5LegacyCompat.sol";

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {BalanceDeltaLibrary} from "../types/BalanceDelta.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

/// @notice [P1#3] Partial-liquidation coverage: a proportional slice of an
///         underwater position is liquidated while the remainder stays open.
contract EswapPartialLiquidationTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;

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

    function _openShort() internal {
        // Open a 3x SHORT (zeroForOne=true): margin 10 ether, borrow 20 ether.
        // The hook only accepts margin-mode swaps whose `sender` is its router.
        bytes memory data = abi.encode(true, uint8(3), address(this));
        vm.prank(address(manager));
        hook.beforeSwap(address(router), key, IPoolManager.SwapParams(true, -10 ether, 0), data);
        vm.prank(address(manager));
        hook.afterSwap(
            address(router),
            key,
            IPoolManager.SwapParams(true, -30 ether, 0),
            BalanceDeltaLibrary.toBalanceDelta(-30 ether, 28 ether),
            data
        );
        // Simulate Router minting ERC-6909 collateral claims to the hook (real V4 unlock flow).
        manager.mint(address(hook), uint256(uint160(address(token1))), 28 ether * 2);
    }

    function _makeLiquidatable() internal {
        priceFeed.setPrice(address(token1), 0.5e18);
        priceFeed.setPrice(address(token0), 1e18);
        token0.mint(address(hook), 50 ether);
        token1.mint(address(hook), 50 ether);
        manager.setNextSwapDelta(30 ether, -28 ether);
    }

    // `positions` returns a 9-tuple:
    // (trader, collateralAmount, borrowedAmount, leverage, isLong,
    //  liquidationSqrtPrice, tickLower, tickUpper, liquidity)
    function _collateral() internal view returns (uint256) {
        (,uint256 c,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), address(this));
        return c;
    }

    function _borrowed() internal view returns (uint256) {
        (,,uint256 b,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), address(this));
        return b;
    }

    function _trader() internal view returns (address) {
        (address t,,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), address(this));
        return t;
    }

    function test_PartialLiquidate_UnhealthyRemainder_Reverts() public {
        _openShort();
        uint256 c0 = _collateral();
        uint256 b0 = _borrowed();
        _makeLiquidatable();
        // [AUDIT S12-07] Size the mock swap to the 50% SLICE, not the whole
        // position: `_makeLiquidatable` returns the full-position proceeds
        // (30 token0 for 28 token1). At 0.5 USD/token1 the 14-token slice is
        // worth ~7.5 token0, which cannot repay enough debt to heal the
        // survivor (7 USD collateral vs ~12.7 USD debt).
        manager.setNextSwapDelta(7.5 ether, -14 ether);

        // [AUDIT CRIT-04] The 5000-bps slice would leave the survivor still
        // liquidatable (the 500-bps cover cannot lift a 0.7-ratio position back
        // over the 3x maintenance threshold), so the whole partial must revert.
        vm.expectRevert(EswapMarginHook.PartialLiquidationLeavesUnhealthyPosition.selector);
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 5000);

        // Atomic: the position is exactly where it was before the call.
        assertEq(_collateral(), c0, "collateral untouched by the rejected partial");
        assertEq(_borrowed(), b0, "debt untouched by the rejected partial");
    }

    function test_PartialLiquidate_LiquidatablePosition_RequiresFullLiquidation() public {
        _openShort();
        uint256 c0 = _collateral();
        uint256 b0 = _borrowed();
        _makeLiquidatable();
        // [AUDIT S12-07] Proceeds for the 50% slice only (~7.5 token0), so the
        // survivor stays unhealthy.
        manager.setNextSwapDelta(7.5 ether, -14 ether);

        // No partial slice can restore this position to health ⟹ repeated
        // drip-partials are impossible; the keeper must use full liquidation.
        vm.expectRevert(EswapMarginHook.PartialLiquidationLeavesUnhealthyPosition.selector);
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 5000);
        assertEq(_collateral(), c0);
        assertEq(_borrowed(), b0);

        _makeLiquidatable();
        V5LegacyCompat.routerLiquidate(address(router), address(hook), key, address(this), 0);

        address trader = _trader();
        assertEq(trader, address(0), "full liquidation clears the entire position");
        assertEq(_collateral(), 0);
        assertEq(_borrowed(), 0);
    }

    function test_PartialLiquidate_HealthyPosition_Reverts() public {
        _openShort();
        _makeLiquidatable();
        priceFeed.setPrice(address(token1), 1.5e18); // healthy again
        vm.expectRevert(abi.encodeWithSignature("PositionNotLiquidatable()"));
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 5000);
    }

    function test_PartialLiquidate_InvalidBps_Reverts() public {
        _openShort();
        _makeLiquidatable();
        vm.expectRevert(abi.encodeWithSignature("InvalidLiquidationBps()"));
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 0);
        vm.expectRevert(abi.encodeWithSignature("InvalidLiquidationBps()"));
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 10000);
    }

    function test_PartialLiquidate_MinAmountOut_Enforced() public {
        _openShort();
        _makeLiquidatable();
        // The unwind yields 30 ether of debt currency; demand 31 ether → revert.
        vm.expectRevert(abi.encodeWithSignature("SlippageExceeded(uint256,uint256)", 30 ether, 31 ether));
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 31 ether, 5000);
    }

    function test_PartialLiquidate_OnlyRouter() public {
        _openShort();
        _makeLiquidatable();
        uint256 pid = V5LegacyCompat.positionId(address(hook), key, address(this));
        vm.expectRevert(abi.encodeWithSignature("Unauthorized()"));
        hook.partialLiquidation(pid, 0, address(this), 5000);
    }

    function test_PartialLiquidate_CloseRemainderAfterPartial() public {
        _openShort();
        _makeLiquidatable();
        // [AUDIT S12-07] Slice-sized proceeds keep the survivor unhealthy.
        manager.setNextSwapDelta(7.5 ether, -14 ether);

        // [AUDIT CRIT-04] A partial that cannot restore the remainder to health
        // is rejected; the trader is never sandbagged though — the standard
        // close path still releases the position on their own terms.
        vm.expectRevert(EswapMarginHook.PartialLiquidationLeavesUnhealthyPosition.selector);
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 5000);
        assertGt(_collateral(), 0, "position still open after the rejected partial");

        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, address(this), address(0), 0);

        address trader = _trader();
        assertEq(trader, address(0), "remainder closes through the standard path");
    }

    /// @dev [AUDIT S12-07] THE success path. The old code repaid a *proportional*
    ///      share of debt, which preserves C/D and made `!isLiquidatable(survivor)`
    ///      unsatisfiable for every position that was already liquidatable — the
    ///      gate above could therefore only ever revert, and partial liquidation
    ///      was unreachable. S12-07 repays the slice's whole realised proceeds
    ///      instead: because `(C - S)/(D - S) > C/D` whenever `C > D`, a
    ///      SOLVENT-but-liquidatable position can be shaved back to health while
    ///      an insolvent one (C <= D) still reverts and requires full liquidation.
    ///
    ///      Setup: 3x short, collateral 28 token1, debt 20 token0.
    ///      token1 = 0.8 → C = 22.4 USD, D = 20 USD, ratio 1.12 < 1.14 maintenance
    ///      → liquidatable, but C > D (solvent), which is the case S12-07 fixes.
    function test_PartialLiquidate_SolventLiquidatable_Succeeds() public {
        _openShort();
        uint256 c0 = _collateral();
        uint256 b0 = _borrowed();
        assertGt(c0, 0, "collateral book");
        assertEq(b0, 20 ether, "borrowed book");

        priceFeed.setPrice(address(token1), 0.8e18);
        priceFeed.setPrice(address(token0), 1e18);
        token0.mint(address(hook), 50 ether);
        token1.mint(address(hook), 50 ether);
        // Sell the 50% slice (14 token1) for 12 token0. That is above the oracle
        // value of the slice (14 * 0.8 = 11.2) so the F-03 floor passes.
        manager.setNextSwapDelta(12 ether, -14 ether);

        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 5000);

        // The slice's whole net proceeds (minus the 3% liquidation reward) repay
        // debt: 12 - 0.36 = 11.64, leaving 20 - 11.64 = 8.36.
        uint256 expectedDebtRepaid = 12 ether - (12 ether * 300) / 10_000;
        assertEq(_collateral(), c0 / 2, "half the collateral was seized");
        assertEq(_borrowed(), b0 - expectedDebtRepaid, "slice proceeds repaid as debt, not a proportional share");
        assertEq(_trader(), address(this), "position survives");

        // The survivor is now healthy: a second partial is rejected by the
        // `_isLiquidatable` pre-check, so a keeper cannot drip-slice it.
        vm.expectRevert(abi.encodeWithSignature("PositionNotLiquidatable()"));
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 5000);
    }
}
