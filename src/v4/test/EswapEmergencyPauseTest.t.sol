// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

contract EswapEmergencyPauseTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    PoolKey public standardPoolKey;
    address public trader;
    address public solver;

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

        standardPoolKey =
            PoolKey({currency0: key.currency0, currency1: key.currency1, fee: 500, tickSpacing: 60, hooks: address(0)});

        hook.setRouterAndMinCollateralUsd(address(router), 0);
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        // [X-04] Register the venue as production `registerTradingPair` does.
        EswapMarginHookLogic(payable(address(hook))).setStandardPoolKey(key.toId(), standardPoolKey);

        manager.setSlot0(key.toId(), 1 << 96, 0);
        manager.setSlot0(standardPoolKey.toId(), 1 << 96, 0);

        trader = makeAddr("trader");
        solver = makeAddr("solver");
        router.setSolverWhitelist(solver, true);
        token0.mint(trader, 100 ether);
        token0.mint(solver, 100 ether);
        token1.mint(address(hook), 100 ether);

        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        // H-01: the trader-initiated opens below draw a registered solver's
        // wallet, so the solver must bond the borrow leg first.
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();
    }

    function test_Pause_BlocksMultiPoolSwap() public {
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);
        manager.setNextSwapDelta(-50 ether, 48 ether);

        vm.prank(trader);
        vm.expectRevert(EswapMarginHook.EmergencyPaused.selector);
        router.swapMultiPool(
            EswapRouter.SwapParams({
                key: key,
                standardPoolKey: standardPoolKey,
                zeroForOne: true,
                amountSpecified: -10 ether,
                leverage: 5,
                solver: solver,
                hookData: abi.encode(true, uint8(5), trader),
                deadline: block.timestamp + 15 minutes,
                minAmountOut: 0
            })
        );
    }

    function test_Pause_Toggle() public {
        assertFalse(hook.emergencyPaused());
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);
        assertTrue(hook.emergencyPaused());
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(false);
        assertFalse(hook.emergencyPaused());
    }

    function test_Pause_OnlyOwner() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(EswapMarginHook.NotOwner.selector);
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);
    }

    /// @dev [AUDIT MED-03] Re-toggling pause while already paused must NOT reset
    ///      the 72 h expiry clock: otherwise a compromised owner extends the DoS
    ///      forever, one toggle at a time.
    function test_Pause_ReToggleDoesNotExtendExpiry() public {
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);
        uint256 firstExpiry = hook.pauseExpiry();

        vm.warp(block.timestamp + 1 days);
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true); // re-toggle attempt

        assertEq(hook.pauseExpiry(), firstExpiry, "re-toggle must not push back the pause expiry");

        // The pause still lapses at the ORIGINAL expiry even after re-toggling.
        vm.warp(firstExpiry);
        manager.setNextSwapDelta(-50 ether, 48 ether);
        vm.prank(trader);
        router.swapMultiPool(
            EswapRouter.SwapParams({
                key: key,
                standardPoolKey: standardPoolKey,
                zeroForOne: true,
                amountSpecified: -10 ether,
                leverage: 5,
                solver: solver,
                hookData: abi.encode(true, uint8(5), trader),
                deadline: block.timestamp + 15 minutes,
                minAmountOut: 0
            })
        );
        (, uint256 collateral,,,,,,,) = hook.positions(key.toId(), trader);
        assertGt(collateral, 0, "pause auto-expired at the original deadline despite the re-toggle");
    }

    function test_Pause_UnpauseRestoresTrading() public {
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);
        manager.setNextSwapDelta(-50 ether, 48 ether);
        vm.prank(trader);
        vm.expectRevert(EswapMarginHook.EmergencyPaused.selector);
        router.swapMultiPool(
            EswapRouter.SwapParams({
                key: key,
                standardPoolKey: standardPoolKey,
                zeroForOne: true,
                amountSpecified: -10 ether,
                leverage: 5,
                solver: solver,
                hookData: abi.encode(true, uint8(5), trader),
                deadline: block.timestamp + 15 minutes,
                minAmountOut: 0
            })
        );

        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(false);
        manager.setNextSwapDelta(-50 ether, 48 ether);
        vm.prank(trader);
        router.swapMultiPool(
            EswapRouter.SwapParams({
                key: key,
                standardPoolKey: standardPoolKey,
                zeroForOne: true,
                amountSpecified: -10 ether,
                leverage: 5,
                solver: solver,
                hookData: abi.encode(true, uint8(5), trader),
                deadline: block.timestamp + 15 minutes,
                minAmountOut: 0
            })
        );

        (, uint256 collateral,,,,,,,) = hook.positions(key.toId(), trader);
        assertGt(collateral, 0, "position opened after unpause");
    }
}
