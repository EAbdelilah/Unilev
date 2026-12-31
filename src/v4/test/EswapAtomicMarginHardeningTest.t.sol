// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {EswapRouterExt} from "../EswapRouterExt.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {IHooks} from "../interfaces/IHooks.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "../types/BalanceDelta.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

contract AtomicMarginHardeningManager is PoolManagerCallbackMock {
    BalanceDelta[] public nextDeltas;
    uint256 public nextDeltaIndex;

    function pushNextSwapDelta(int128 delta0, int128 delta1) external {
        nextDeltas.push(BalanceDeltaLibrary.toBalanceDelta(delta0, delta1));
    }

    function clearSwapDeltas() external {
        delete nextDeltas;
        nextDeltaIndex = 0;
    }

    function swap(PoolKey calldata key, IPoolManager.SwapParams calldata params, bytes calldata hookData)
        external
        override
        returns (BalanceDelta delta)
    {
        if (key.hooks != address(0)) {
            IHooks(key.hooks).beforeSwap(msg.sender, key, params, hookData);
        }
        swapCalls.push(
            SwapCall({
                key: key,
                zeroForOne: params.zeroForOne,
                amountSpecified: int128(params.amountSpecified),
                hookData: hookData
            })
        );
        if (nextDeltaIndex < nextDeltas.length) {
            delta = nextDeltas[nextDeltaIndex];
            nextDeltaIndex++;
        } else {
            uint256 absIn = uint256(int256(params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified));
            int128 output = int128(uint128((absIn * 96) / 100));
            int128 input = -int128(uint128(absIn));
            if (params.zeroForOne) {
                delta = BalanceDeltaLibrary.toBalanceDelta(input, output);
            } else {
                delta = BalanceDeltaLibrary.toBalanceDelta(output, input);
            }
        }
        if (key.hooks != address(0)) {
            IHooks(key.hooks).afterSwap(msg.sender, key, params, delta, hookData);
        }
    }
}

/// @notice Adversarial/regression tests for the atomic-margin plain-swap hookData mode.
contract EswapAtomicMarginHardeningTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    EswapRouterExt public ext;
    PoolKey public standardPoolKey;
    AtomicMarginHardeningManager public atomicManager;

    function setUp() public override {
        atomicManager = new AtomicMarginHardeningManager();
        priceFeed = new PriceFeedMock();

        token0 = new ERC20Mock("Token 0", "TK0");
        token1 = new ERC20Mock("Token 1", "TK1");

        address hookAddress = address(uint160((1 << 159) | (1 << 158) | (1 << 153) | (1 << 152) | (1 << 148)));
        (address _hookLogic, address _hookLogic2) = EswapHookDeployLib.deployLogic(address(atomicManager), address(priceFeed));
        deployCodeTo("EswapMarginHook.sol:EswapMarginHook", abi.encode(atomicManager, priceFeed, _hookLogic, _hookLogic2, address(this)), hookAddress);
        hook = EswapMarginHook(payable(hookAddress));

        router = new EswapRouter(atomicManager);
        ext = new EswapRouterExt(atomicManager, address(router));

        router.setRouterExt(address(ext));
        router.setTrustedHook(address(hook));
        hook.setRouterAndMinCollateralUsd(address(router), 0);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        standardPoolKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });

        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        router.setExecutorWhitelist(address(0xABC), true);
        router.setExecutorWhitelist(address(0xDEF), true);

        atomicManager.setSlot0(key.toId(), 1 << 96, 0);
        atomicManager.setSlot0(standardPoolKey.toId(), 1 << 96, 0);

        token0.mint(address(atomicManager), 10000 ether);
        token1.mint(address(atomicManager), 10000 ether);
        token0.mint(address(ext), 1000 ether);
        token1.mint(address(ext), 1000 ether);
        token0.mint(address(hook), 1000 ether);
        token1.mint(address(hook), 1000 ether);
    }

    function test_AtomicMargin_PlainModeHookData_RequiresTrustedExtSender() public {
        // Direct swap on hook pool using the plain-swap hookData mode must fail for non-ext sender.
        bytes memory plain = abi.encode(false, uint8(2));
        vm.expectRevert(EswapMarginHook.Unauthorized.selector);
        atomicManager.swap(
            key,
            IPoolManager.SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: 4295128740}),
            plain
        );
    }

    function test_AtomicMargin_PlainModeHookData_RejectsRouterSender() public {
        // Even router (not ext) cannot use the ext-only plain-swap mode.
        bytes memory plain = abi.encode(false, uint8(2));
        vm.prank(address(router));
        vm.expectRevert(EswapMarginHook.Unauthorized.selector);
        atomicManager.swap(
            key,
            IPoolManager.SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: 4295128740}),
            plain
        );
    }

    function test_AtomicMargin_DoesNotCreatePositionOrAccounting() public {
        address trader = address(0xABC);
        uint256 borrowAmount = 10 ether;
        atomicManager.pushNextSwapDelta(-10 ether, 12 ether);
        atomicManager.pushNextSwapDelta(13 ether, -12 ether);

        uint256 hookToken0Before = token0.balanceOf(address(hook));
        uint256 hookToken1Before = token1.balanceOf(address(hook));

        EswapRouterExt.AtomicMarginParams memory params = EswapRouterExt.AtomicMarginParams({
            key: key, standardPoolKey: standardPoolKey, zeroForOne: true, borrowAmount: borrowAmount, minProfit: 1 ether
        });
        vm.prank(trader);
        uint256 profit = ext.atomicMarginTrade(params);
        assertEq(profit, 3 ether);

        // No margin position / accounting side effects on the hook.
        (, , uint256 borrowed, , , , , , ) = hook.positions(key.toId(), trader);
        assertEq(borrowed, 0, "no borrowed position recorded");
        assertEq(hook.totalCollateral(Currency.wrap(address(token0))), 0, "no collateral0");
        assertEq(hook.totalCollateral(Currency.wrap(address(token1))), 0, "no collateral1");
        assertEq(hook.totalBorrowedByToken(Currency.wrap(address(token0))), 0, "no borrow0");
        assertEq(hook.totalBorrowedByToken(Currency.wrap(address(token1))), 0, "no borrow1");
        assertEq(hook.badDebt(Currency.wrap(address(token0))), 0, "no bad debt0");
        assertEq(hook.badDebt(Currency.wrap(address(token1))), 0, "no bad debt1");
        // Hook balances unchanged (profit paid from ext-held funds, not hook collateral).
        assertEq(token0.balanceOf(address(hook)), hookToken0Before, "hook token0 unchanged");
        assertEq(token1.balanceOf(address(hook)), hookToken1Before, "hook token1 unchanged");
    }

    function test_AtomicMargin_RevertsOnWrongTrustedHook() public {
        address trader = address(0xABC);
        PoolKey memory badKey = key;
        badKey.hooks = address(0xBEEF);
        EswapRouterExt.AtomicMarginParams memory params = EswapRouterExt.AtomicMarginParams({
            key: badKey, standardPoolKey: standardPoolKey, zeroForOne: true, borrowAmount: 1 ether, minProfit: 0
        });
        vm.prank(trader);
        vm.expectRevert(EswapRouterExt.HookMismatch.selector);
        ext.atomicMarginTrade(params);
    }

    function test_AtomicMargin_RevertsWhenStandardPoolHasHook() public {
        address trader = address(0xABC);
        PoolKey memory badStd = standardPoolKey;
        badStd.hooks = address(hook);
        EswapRouterExt.AtomicMarginParams memory params = EswapRouterExt.AtomicMarginParams({
            key: key, standardPoolKey: badStd, zeroForOne: true, borrowAmount: 1 ether, minProfit: 0
        });
        vm.prank(trader);
        vm.expectRevert(EswapRouterExt.HookMismatch.selector);
        ext.atomicMarginTrade(params);
    }

    function test_AtomicMargin_RevertsOnZeroBorrow() public {
        address trader = address(0xABC);
        EswapRouterExt.AtomicMarginParams memory params = EswapRouterExt.AtomicMarginParams({
            key: key, standardPoolKey: standardPoolKey, zeroForOne: true, borrowAmount: 0, minProfit: 0
        });
        vm.prank(trader);
        vm.expectRevert("Zero borrow amount");
        ext.atomicMarginTrade(params);
    }

    function test_AtomicMargin_OnlyOwnerOrWhitelistedExecutor() public {
        EswapRouterExt.AtomicMarginParams memory params = EswapRouterExt.AtomicMarginParams({
            key: key, standardPoolKey: standardPoolKey, zeroForOne: true, borrowAmount: 1 ether, minProfit: 0
        });
        vm.prank(address(0xDEAD));
        vm.expectRevert(EswapRouterExt.NotOwner.selector);
        ext.atomicMarginTrade(params);
    }

    function test_AtomicMargin_RevertsWhenRepaymentShortfall() public {
        // Final amount less than borrow means callback must revert (no unbacked borrow / no loss hiding).
        address trader = address(0xABC);
        atomicManager.pushNextSwapDelta(-10 ether, 11 ether);
        atomicManager.pushNextSwapDelta(9 ether, -11 ether); // returns 9e < 10e borrow

        EswapRouterExt.AtomicMarginParams memory params = EswapRouterExt.AtomicMarginParams({
            key: key, standardPoolKey: standardPoolKey, zeroForOne: true, borrowAmount: 10 ether, minProfit: 0
        });
        vm.prank(trader);
        vm.expectRevert("Atomic margin trade unprofitable");
        ext.atomicMarginTrade(params);
    }

    function test_AtomicMargin_PlainModeBlockedWhenPaused() public {
        // Pause the hook (owner-only, via delegated logic).
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);

        bytes memory plain = abi.encode(false, uint8(2));
        // ext is the only authorized sender for plain mode, but pause must still block.
        // Simulate ext as sender.
        vm.prank(address(ext));
        vm.expectRevert(EswapMarginHook.EmergencyPaused.selector);
        atomicManager.swap(
            key,
            IPoolManager.SwapParams({zeroForOne: true, amountSpecified: -1 ether, sqrtPriceLimitX96: 4295128740}),
            plain
        );
    }
}

