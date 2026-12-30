// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {EswapLiquidationKeeper} from "../EswapLiquidationKeeper.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {BalanceDeltaLibrary} from "../types/BalanceDelta.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";
import {V5LegacyCompat} from "./V5LegacyCompat.sol";

/// @notice V5 keeper suite: watches are positionIds and every entrypoint is a
///         no-revert keeper loop (failures are caught and reported as events).
contract EswapLiquidationKeeperTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    EswapLiquidationKeeper public keeper;
    address public automation = address(0xCAFE);

    function setUp() public override {
        // Use a callback-forwarding manager so the router's unlock flow is exercised.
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
        keeper = new EswapLiquidationKeeper(address(hook), address(router));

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

    /// @dev Opens a 3x SHORT (zeroForOne=true): margin 10 ether, borrow 20 ether.
    function _openShort() internal returns (uint256 positionId) {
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
        // boughtAmount = 28 ether (delta.amount1()), positionCollateral = 28 - reserve.
        // Need 2x positionCollateral for _settleTransientDebt + _settle burns.
        manager.mint(address(hook), uint256(uint160(address(token1))), 28 ether * 2);
        positionId = V5LegacyCompat.positionId(address(hook), key, address(this));
    }

    function _makeLiquidatable() internal {
        // SHORT collateral is currency1 (token1), debt is currency0 (token0).
        // Drop token1 price to make the position liquidatable per isLiquidatable.
        priceFeed.setPrice(address(token1), 0.5e18);
        priceFeed.setPrice(address(token0), 1e18);

        // Fund the hook so the unwind's surplus transfer can settle (mock take() is a no-op).
        token0.mint(address(hook), 50 ether);
        token1.mint(address(hook), 50 ether);

        // Mock the liquidation swap to return 30 ether of token0 (debt currency)
        // to satisfy the receivedAmount > totalPayout check.
        manager.setNextSwapDelta(30 ether, -28 ether);
    }

    function test_Keeper_WatchList_Automation() public {
        uint256 positionId = _openShort();
        _makeLiquidatable();
        keeper.addWatch(positionId);

        (bool upkeepNeeded, bytes memory performData) = keeper.checkUpkeep("");
        assertTrue(upkeepNeeded, "position should be flagged for liquidation");
        assertTrue(performData.length > 0);

        vm.prank(automation);
        keeper.performUpkeep(performData);

        (address trader, uint256 collateral,,,,,,,) = V5LegacyCompat.positions(address(hook), key, address(this));
        assertEq(trader, address(0), "position should be liquidated");
        assertEq(collateral, 0);
        // The 3% liquidation reward is credited to the insurance fund, but the
        // executing keeper is paid the `LIQUIDATOR_MIN_INCENTIVE_BPS = 50` floor
        // out of the trader payout so liquidation stays economically viable.
        // Surplus = 30 received - 20 repaid = 10 -> keeper = 10 x 50/10,000 =
        // 0.05, liquidation reward = 3% x 10 = 0.3 split 90/10:
        // insurance 0.27, protocol 0.03, trader keeps 9.95.
        assertEq(token0.balanceOf(address(keeper)), 0.05 ether, "keeper earns the 50 bps incentive floor");
        assertEq(token0.balanceOf(automation), 0, "automation (trigger) writes nothing");
        assertEq(hook.insuranceFund(key.currency0), 0.27 ether, "90% of liquidation reward lands in insurance");
        assertEq(hook.protocolFees(key.currency0), 0.03 ether, "10% protocol cut of liquidation reward");
    }

    function test_Keeper_CheckData_OffChainCandidates() public {
        uint256 positionId = _openShort();
        _makeLiquidatable();
        keeper.addWatch(positionId);

        (bool upkeepNeeded, bytes memory performData) = keeper.checkUpkeep("");
        assertTrue(upkeepNeeded);

        uint256[] memory ids = abi.decode(performData, (uint256[]));
        assertEq(ids.length, 1, "only the liquidatable watch should be reported");
        assertEq(ids[0], positionId, "watch id reported");
        assertTrue(keeper.quoteMinAmountOut(positionId) > 0, "oracle-derived minAmountOut should be non-zero");
    }

    function test_Keeper_LiquidateAll_Permissionless() public {
        uint256 positionId = _openShort();
        _makeLiquidatable();
        keeper.addWatch(positionId);

        keeper.liquidateAll();

        (address trader, uint256 collateral,,,,,,,) = V5LegacyCompat.positions(address(hook), key, address(this));
        assertEq(trader, address(0));
        assertEq(collateral, 0);
        assertFalse(keeper.isWatched(positionId), "watch flag cleared on success (lazy removal)");

        // A second pass is a harmless no-op: nothing is left to liquidate.
        keeper.liquidateAll();
    }

    function test_Keeper_MaxWatches_Cap() public {
        // 200 legal watches fill the list...
        for (uint256 i = 0; i < 200; i++) {
            keeper.addWatch(0x1000 + i);
        }
        assertEq(keeper.watchesLength(), 200);
        // ...the 201st is rejected.
        vm.expectRevert(abi.encodeWithSelector(EswapLiquidationKeeper.MaxWatchesReached.selector, 200));
        keeper.addWatch(0x9999);
        assertEq(keeper.watchesLength(), 200);
    }

    function test_Keeper_Race_DoubleLiquidate_SecondWins() public {
        uint256 positionId = _openShort();
        _makeLiquidatable();
        keeper.addWatch(positionId);

        // Keeper A liquidates the position...
        keeper.liquidateAll();

        // Keeper B races the SAME slot afterwards: the position is gone, so the
        // attempt is caught and reported as a failure - never a revert the
        // automation cannot handle, never a double payout.
        vm.expectEmit(true, false, false, false, address(keeper));
        emit LiquidateFailed(positionId);
        keeper.liquidate(positionId);

        (address trader,,,,,,,,) = V5LegacyCompat.positions(address(hook), key, address(this));
        assertEq(trader, address(0), "still exactly one liquidation");
    }

    function test_Keeper_Watch_Persists_After_Liquidation() public {
        uint256 positionId = _openShort();
        _makeLiquidatable();
        keeper.addWatch(positionId);
        keeper.liquidateAll();
        // The array slot survives (lazy removal) but the flag is cleared so the
        // slot is not re-checked.
        assertEq(keeper.watchesLength(), 1, "watch list is not compacted on liquidation");
        assertFalse(keeper.isWatched(positionId), "watch flag cleared");
    }

    function test_Keeper_NoLiquidatablePositions_IsANoOp() public {
        uint256 positionId = _openShort();
        _makeLiquidatable();
        keeper.addWatch(positionId);

        // Restore token1 price so the position is healthy again.
        priceFeed.setPrice(address(token1), 1.5e18);

        (bool upkeepNeeded, bytes memory performData) = keeper.checkUpkeep("");
        assertFalse(upkeepNeeded, "healthy position should not be flagged");
        assertEq(performData.length, 0);

        keeper.liquidateAll();
        (address trader,,,,,,,,) = V5LegacyCompat.positions(address(hook), key, address(this));
        assertEq(trader, address(this), "healthy position untouched");
    }

    function test_Keeper_OnlyOwner_CanAddWatch() public {
        vm.prank(address(0xBAD));
        vm.expectRevert();
        keeper.addWatch(1);

        keeper.addWatch(1);
        assertEq(keeper.watchesLength(), 1);
    }

    // Re-declared so the test can match the keeper's log without emitting from it.
    event FeesWithdrawn(address indexed token, address indexed to, uint256 amount);
    event LiquidateFailed(uint256 indexed positionId);

    /// @dev [AUDIT FIX] `withdrawFees` must be owner-only, bounded by the actual
    ///      balance, and auditable via an event.
    function test_Keeper_WithdrawFees_BoundedByBalanceAndEvented() public {
        vm.deal(address(keeper), 1 ether);

        // Non-owner cannot drain trapped rewards.
        vm.prank(automation);
        vm.expectRevert();
        keeper.withdrawFees(address(0), automation, 1);

        // Requesting more than the balance is rejected with the shortfall data.
        vm.expectRevert(
            abi.encodeWithSelector(EswapLiquidationKeeper.InsufficientBalance.selector, 2 ether, 1 ether)
        );
        keeper.withdrawFees(address(0), address(0xBEEF), 2 ether);

        // A bounded withdrawal pays out and emits the audit event.
        vm.expectEmit(true, true, false, true, address(keeper));
        emit FeesWithdrawn(address(0), address(0xBEEF), 1 ether);
        keeper.withdrawFees(address(0), address(0xBEEF), 1 ether);

        assertEq(address(0xBEEF).balance, 1 ether);
        assertEq(address(keeper).balance, 0);

        // ERC20 path is bounded by the token balance too.
        token0.mint(address(keeper), 5 ether);
        vm.expectRevert(
            abi.encodeWithSelector(EswapLiquidationKeeper.InsufficientBalance.selector, 6 ether, 5 ether)
        );
        keeper.withdrawFees(address(token0), address(0xBEEF), 6 ether);

        keeper.withdrawFees(address(token0), address(0xBEEF), 5 ether);
        assertEq(token0.balanceOf(address(0xBEEF)), 5 ether);
        assertEq(token0.balanceOf(address(keeper)), 0);
    }
}
