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
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

/// @notice [P2#8] Liquidator incentive: an owner-configured bps share of the
///         post-solver liquidation surplus paid DIRECTLY to the liquidator in
///         the debt currency, before the insurance credit / trader payout.
///         Default 0 preserves the original H-5b insurance-only routing.
contract EswapLiquidatorIncentiveTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    address public liquidator = address(0x1AA);
    address public solver = address(0x2BB);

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
        // [P2#8] Mirror the production flow: the solver physically settled the
        // borrowed 20 ether leg, so register its repayment claim.
        vm.prank(address(router));
        V5LegacyCompat.registerSolverDebt(address(hook), key.toId(), address(this), solver, 20 ether);
    }

    function _makeLiquidatable() internal {
        // SHORT collateral is currency1 (token1), debt is currency0 (token0).
        priceFeed.setPrice(address(token1), 0.5e18);
        priceFeed.setPrice(address(token0), 1e18);

        // Fund the hook so the unwind's surplus transfer can settle (mock take() is a no-op).
        token0.mint(address(hook), 50 ether);
        token1.mint(address(hook), 50 ether);

        // Mock the liquidation swap to return 30 ether of token0 (debt currency).
        manager.setNextSwapDelta(30 ether, -28 ether);
    }

    function test_LiquidatorIncentive_DefaultDisabled_PaysFlooredBounty() public {
        _openShort();
        _makeLiquidatable();

        uint256 liquidatorBefore = token0.balanceOf(liquidator);
        uint256 traderBefore = token0.balanceOf(address(this));

        vm.prank(liquidator);
        V5LegacyCompat.routerLiquidate(address(router), address(hook), key, address(this), 0);

        (address posTrader,,, uint8 lev,) = _readPosition();
        assertEq(posTrader, address(0), "position should be closed");
        assertEq(lev, 0);

        // [AUDIT F-07] Default incentive is 0, but the keeper bounty now has a
        // FLOOR of LIQUIDATOR_MIN_INCENTIVE_BPS (50 bps = 0.5%). Surplus is
        // 30 received - 20 repaid = 10 ether, so the initiator is paid 0.05.
        // Leaving it at 0 made every liquidation strictly -EV for a third party,
        // so insolvency (badDebt) was the rational outcome and liveness depended
        // on a permissioned team keeper. The bounty is a share of the realised
        // surplus, so 0% carry is preserved.
        assertEq(
            token0.balanceOf(liquidator) - liquidatorBefore, 0.05 ether, "floor bounty paid to the initiator"
        );
        assertEq(hook.insuranceFund(key.currency0), 0.27 ether, "90% of 3% reward lands in the insurance fund");
        assertEq(hook.protocolFees(key.currency0), 0.03 ether, "protocol takes 10% of the liquidation reward");
        // Solver repaid 20, bounty 0.05, insurance 0.27 + protocol 0.03, trader 9.65 = full 30 ether.
        assertEq(token0.balanceOf(solver), 20 ether, "solver principal repaid");
        assertEq(token0.balanceOf(address(this)) - traderBefore, 9.65 ether, "trader keeps post-reward remainder");
    }

    function test_LiquidatorIncentive_Enabled_FullLiquidation() public {
        EswapMarginHookLogic(payable(address(hook))).setLiquidatorIncentiveBps(200); // 2% of the post-solver surplus
        _openShort();
        _makeLiquidatable();

        uint256 liquidatorBefore = token0.balanceOf(liquidator);
        uint256 traderBefore = token0.balanceOf(address(this));

        vm.prank(liquidator);
        V5LegacyCompat.routerLiquidate(address(router), address(hook), key, address(this), 0);

        // Surplus = 30 - 20 = 10 ether. Liquidator gets 0.2 DIRECTLY, the
        // liquidation reward (0.3) splits 0.27 insurance / 0.03 protocol,
        // solver repaid 20, trader keeps 9.5.
        assertEq(
            token0.balanceOf(liquidator) - liquidatorBefore, 0.2 ether, "direct incentive paid to the liquidator"
        );
        assertEq(hook.insuranceFund(key.currency0), 0.27 ether, "insurance reward unchanged by the split");
        assertEq(hook.protocolFees(key.currency0), 0.03 ether, "protocol cut of liquidation reward");
        assertEq(token0.balanceOf(solver), 20 ether, "solver principal repaid");
        assertEq(
            token0.balanceOf(address(this)) - traderBefore, 9.5 ether, "trader payout is net of the incentive"
        );
    }

    function test_LiquidatorIncentive_PartialLiquidation_UnhealthyRemainder_Reverts() public {
        EswapMarginHookLogic(payable(address(hook))).setLiquidatorIncentiveBps(200); // 2% of the post-solver surplus (partial slice too)
        _openShort();
        _makeLiquidatable();
        (, uint256 c0, uint256 b0,,) = _readPosition();
        // [AUDIT S12-07] Proceeds for the 50% slice (~7.5 token0), not the
        // whole-position delta, so the survivor gate is what rejects it.
        manager.setNextSwapDelta(7.5 ether, -14 ether);

        uint256 liquidatorBefore = token0.balanceOf(liquidator);
        uint256 traderBefore = token0.balanceOf(address(this));

        // [AUDIT CRIT-04] A 5000-bps partial of this deep-underwater position
        // would leave the survivor still liquidatable (the cover bonus cannot
        // restore health), so it must revert — no drip-drain of the position in
        // small bites; an unhealthy position is only settleable by FULL
        // liquidation.
        vm.prank(liquidator);
        vm.expectRevert(EswapMarginHook.PartialLiquidationLeavesUnhealthyPosition.selector);
        V5LegacyCompat.routerPartialLiquidate(address(router), address(hook), key, address(this), 0, 5000);

        // Atomic revert: nothing moved, position untouched.
        assertEq(token0.balanceOf(liquidator) - liquidatorBefore, 0, "no incentive leaked on the reverted partial");
        assertEq(token0.balanceOf(address(this)) - traderBefore, 0, "trader balance untouched");
        assertEq(hook.insuranceFund(key.currency0), 0, "no insurance reward on the reverted partial");
        (, uint256 cAfter, uint256 bAfter,,) = _readPosition();
        assertEq(cAfter, c0, "collateral intact");
        assertEq(bAfter, b0, "debt intact");
    }

    function test_LiquidatorIncentive_Setter_OnlyOwner_And_Cap() public {
        // Only the owner may configure the incentive.
        vm.prank(address(0xBAD));
        vm.expectRevert();
        EswapMarginHookLogic(payable(address(hook))).setLiquidatorIncentiveBps(200);

        // The share must be strictly below 100% of the surplus.
        vm.expectRevert();
        EswapMarginHookLogic(payable(address(hook))).setLiquidatorIncentiveBps(10000);

        vm.expectEmit(true, true, true, true);
        emit EswapMarginHook.LiquidatorIncentiveSet(0, 300);
        EswapMarginHookLogic(payable(address(hook))).setLiquidatorIncentiveBps(300);
        assertEq(hook.liquidatorIncentiveBps(), 300);
    }

    function _readPosition() internal returns (address, uint256, uint256, uint8, bool) {
        (address trader, uint256 collateral, uint256 borrowed, uint8 lev, bool isLong,,,,) =
            V5LegacyCompat.positions(address(hook), key.toId(), address(this));
        return (trader, collateral, borrowed, lev, isLong);
    }
}