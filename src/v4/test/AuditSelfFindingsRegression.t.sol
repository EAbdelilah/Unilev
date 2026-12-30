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
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "../types/BalanceDelta.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

contract ScriptedPoolManager is PoolManagerCallbackMock {
    BalanceDelta internal _fill;

    function setFill(int128 amount0, int128 amount1) external {
        _fill = BalanceDeltaLibrary.toBalanceDelta(amount0, amount1);
    }

    function swap(PoolKey calldata, IPoolManager.SwapParams calldata, bytes calldata)
        external
        view
        override
        returns (BalanceDelta delta)
    {
        delta = _fill;
    }
}

/// @title AuditSelfFindingsRegression
/// @notice Regressions for the 2026-12-03 self-audit C-01 and H-01 findings.
contract AuditSelfFindingsRegression is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    ScriptedPoolManager public pm;
    PoolKey public stdKey;

    address public attacker = address(0xA77AC4E4);
    address public victimSolver = address(0xB0D);

    function setUp() public override {
        pm = new ScriptedPoolManager();
        priceFeed = new PriceFeedMock();
        token0 = new ERC20Mock("Token 0", "TK0");
        token1 = new ERC20Mock("Token 1", "TK1");

        address hookAddress = address(uint160((1 << 159) | (1 << 158) | (1 << 153) | (1 << 152) | (1 << 148)));
        (address logic1, address logic2) = EswapHookDeployLib.deployLogic(address(pm), address(priceFeed));
        deployCodeTo(
            "EswapMarginHook.sol:EswapMarginHook",
            abi.encode(pm, priceFeed, logic1, logic2, address(this)),
            hookAddress
        );
        hook = EswapMarginHook(payable(hookAddress));
        router = new EswapRouter(pm);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        stdKey = PoolKey({currency0: key.currency0, currency1: key.currency1, fee: 500, tickSpacing: 60, hooks: address(0)});

        hook.setRouterAndMinCollateralUsd(address(router), 0);
        router.setTrustedHook(address(hook));
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        // [X-04] Match production `registerTradingPair`: register the venue so the
        // router's registered-venue gate accepts the caller-supplied `stdKey`.
        EswapMarginHookLogic(payable(address(hook))).setStandardPoolKey(key.toId(), stdKey);
        EswapMarginHookLogic(payable(address(hook))).setTokenDecimals(address(token0), 18);
        EswapMarginHookLogic(payable(address(hook))).setTokenDecimals(address(token1), 18);
        priceFeed.setPrice(address(token0), 1e18);
        priceFeed.setPrice(address(token1), 1e18);
        pm.setFill(-50 ether, 48 ether);

        router.setSolverWhitelist(victimSolver, true);
        token0.mint(attacker, 100 ether);
        token0.mint(victimSolver, 100 ether);
        vm.prank(attacker);
        token0.approve(address(router), type(uint256).max);
        vm.prank(victimSolver);
        token0.approve(address(router), type(uint256).max);
    }

    function _params(PoolKey memory useKey) internal view returns (EswapRouter.SwapParams memory) {
        return EswapRouter.SwapParams({
            key: useKey,
            standardPoolKey: stdKey,
            zeroForOne: true,
            amountSpecified: -10 ether,
            leverage: 5,
            solver: victimSolver,
            hookData: abi.encode(true, uint8(5), attacker),
            deadline: block.timestamp + 1 hours,
            minAmountOut: 0
        });
    }

    /// @dev C-01: a caller-chosen hooks address used to receive the full
    ///      collateral claim (including the solver borrow) without any hook
    ///      accounting. It must now be rejected before any tokens move.
    function test_C01_AttackerHookRejected() public {
        PoolKey memory fakeKey = key;
        fakeKey.hooks = attacker;
        uint256 solverBefore = token0.balanceOf(victimSolver);

        vm.prank(attacker);
        vm.expectRevert(EswapRouter.HookMismatch.selector);
        router.swapMultiPool(_params(fakeKey));

        assertEq(token0.balanceOf(victimSolver), solverBefore, "no solver funds moved");
    }

    /// @dev H-01: a third party naming a whitelisted solver must not be able
    ///      to draw that solver's wallet allowance; escrow is the consent proof.
    function test_H01_ThirdPartyDrawRequiresEscrow() public {
        uint256 solverBefore = token0.balanceOf(victimSolver);
        vm.prank(attacker);
        vm.expectRevert(EswapRouter.SolverNotAuthorized.selector);
        router.swapMultiPool(_params(key));
        assertEq(token0.balanceOf(victimSolver), solverBefore, "no solver funds moved");

        vm.prank(victimSolver);
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.prank(attacker);
        router.swapMultiPool(_params(key));
        assertEq(solverBefore - token0.balanceOf(victimSolver), 40 ether, "escrow is the consented draw");
    }
}
