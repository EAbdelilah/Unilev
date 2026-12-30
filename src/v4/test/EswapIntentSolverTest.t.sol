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

/// @title EswapIntentSolverTest
/// @notice [P0#1] Permissionless solver tests:
///         1. A LendingIntent EIP-712 signature replaces the governance
///            whitelist — any solver the trader signed for can fill.
///         2. The ERC20 borrow escrow lets solvers pre-fund borrow legs without
///            per-trade approvals.
///         3. The governance-set notional cap bounds a permissionless solver's
///            single-fill borrow, even when traders sign for it.
contract EswapIntentSolverTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    PoolKey public standardPoolKey;

    uint256 public traderPrivateKey = 0xA11CE;
    address public trader;
    address public solver = address(0xB0D);
    address public relayer = address(0xABC123);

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
            PoolKey({currency0: key.currency0, currency1: key.currency1, fee: 0, tickSpacing: 60, hooks: address(0)});

        hook.setRouterAndMinCollateralUsd(address(router), 0);
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        // [X-04] Register the venue as production `registerTradingPair` does.
        EswapMarginHookLogic(payable(address(hook))).setStandardPoolKey(key.toId(), standardPoolKey);
        // DELIBERATELY NOT whitelisting `solver`: the intent must authorize it.
        manager.setSlot0(key.toId(), 1 << 96, 0);
        manager.setSlot0(standardPoolKey.toId(), 1 << 96, 0);

        trader = vm.addr(traderPrivateKey);
        token0.mint(trader, 100 ether);
        token0.mint(solver, 100 ether);
        token1.mint(address(hook), 100 ether); // collateral for rehypothecation
    }

    function _intent(uint256 nonce, uint256 deadline, address solver_) internal view returns (EswapRouter.LendingIntent memory) {
        return EswapRouter.LendingIntent({
            poolId: PoolId.unwrap(key.toId()),
            standardPoolId: PoolId.unwrap(standardPoolKey.toId()),
            zeroForOne: true,
            amountSpecified: -10 ether, // margin
            leverage: 5, // borrow = 10 ether * 4 = 40 ether
            solver: solver_,
            deadline: deadline,
            minAmountOut: 45 ether,
            nonce: nonce
        });
    }

    function _sign(EswapRouter.LendingIntent memory intent, uint256 pk) internal view returns (bytes memory) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", router.DOMAIN_SEPARATOR(), router.hashIntent(intent)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _params(EswapRouter.LendingIntent memory intent) internal view returns (EswapRouter.SwapParams memory) {
        return EswapRouter.SwapParams({
            key: key,
            standardPoolKey: standardPoolKey,
            zeroForOne: intent.zeroForOne,
            amountSpecified: intent.amountSpecified,
            leverage: intent.leverage,
            solver: intent.solver,
            hookData: abi.encode(true, uint8(intent.leverage), trader),
            deadline: intent.deadline,
            minAmountOut: intent.minAmountOut
        });
    }

    /// @dev Margin 10 ether, leverage 5 -> notional 50 ether. Mock fills at 96%
    ///      (48 ether of token1 output), which satisfies the 45 ether signed
    ///      minAmountOut floor.
    function _mockFill() internal {
        manager.setNextSwapDelta(-50 ether, 48 ether);
    }

    // --- Permissionless solver: the intent replaces the whitelist -------------

    function test_IntentSolver_UnwhitelistedSolver_OpensPosition() public {
        assertFalse(router.registeredSolvers(solver), "solver must NOT be whitelisted");

        EswapRouter.LendingIntent memory intent = _intent(1, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        // [AUDIT H-01] A trader-signed intent authorises the TRADER's margin,
        // not the solver's wallet. A relayer may submit, but the named solver
        // must bond the borrow first; the intent still replaces the whitelist.
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();

        _mockFill();

        // Anyone can RELAY the fill; the recovered intent signer is `trader`.
        vm.prank(relayer);
        router.swapWithIntent(_params(intent), trader, intent, sig);

        (address posTrader, uint256 collateral, uint256 borrowed, uint8 posLeverage,,,,, uint128 liquidity) =
            hook.positions(key.toId(), trader);
        assertEq(posTrader, trader, "position credited to the signing trader");
        assertEq(posLeverage, 5);
        assertEq(borrowed, 40 ether);
        assertEq(collateral, (48 ether * 9990) / 10000); // 0.1% protocol fee
        assertGt(liquidity, 0, "collateral rehypothecation deployed");
        assertEq(hook.positionSolver(key.toId(), trader), solver, "signed solver recorded");
    }

    function test_IntentSolver_WhitelistedSolver_StillAuthorizesViaIntent() public {
        // Whitelisting stays one authorization leg; the intent path must also
        // work for a whitelisted solver (no double-gating surprises).
        router.setSolverWhitelist(solver, true);
        EswapRouter.LendingIntent memory intent = _intent(2, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        // Third-party relay: H-01 requires the borrow to be escrow-bonded.
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();

        _mockFill();
        vm.prank(relayer);
        router.swapWithIntent(_params(intent), trader, intent, sig);

        (address posTrader,,,,,,,,) = hook.positions(key.toId(), trader);
        assertEq(posTrader, trader);
    }

    // --- Trader signed exactly this fill: tampering reverts -------------------

    function test_IntentSolver_WrongSolverReverts() public {
        EswapRouter.LendingIntent memory intent = _intent(3, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        EswapRouter.SwapParams memory params = _params(intent);
        params.solver = address(0xDEAD); // replace the solver
        vm.expectRevert(EswapRouter.IntentSolverMismatch.selector);
        router.swapWithIntent(params, trader, intent, sig);
    }

    function test_IntentSolver_WrongLeverageReverts() public {
        EswapRouter.LendingIntent memory intent = _intent(4, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        EswapRouter.SwapParams memory params = _params(intent);
        params.leverage = 10; // replace the leverage
        vm.expectRevert(EswapRouter.IntentLeverageMismatch.selector);
        router.swapWithIntent(params, trader, intent, sig);
    }

    function test_IntentSolver_WrongDirectionReverts() public {
        EswapRouter.LendingIntent memory intent = _intent(5, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        EswapRouter.SwapParams memory params = _params(intent);
        params.zeroForOne = false; // flip direction
        vm.expectRevert(EswapRouter.IntentDirectionMismatch.selector);
        router.swapWithIntent(params, trader, intent, sig);
    }

    function test_IntentSolver_InvalidSignatureReverts() public {
        EswapRouter.LendingIntent memory intent = _intent(6, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, 0xBADD); // wrong signer
        vm.expectRevert(EswapRouter.InvalidIntentSignature.selector);
        router.swapWithIntent(_params(intent), trader, intent, sig);
    }

    function test_IntentSolver_ExpiredReverts() public {
        EswapRouter.LendingIntent memory intent = _intent(7, block.timestamp - 1, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);
        vm.expectRevert(EswapRouter.DeadlineExpired.selector);
        router.swapWithIntent(_params(intent), trader, intent, sig);
    }

    function test_IntentSolver_ReplayReverts() public {
        EswapRouter.LendingIntent memory intent = _intent(8, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        // Third-party relay: bond enough for the first fill only.
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();

        _mockFill();
        vm.prank(relayer);
        router.swapWithIntent(_params(intent), trader, intent, sig);

        // Identical intent + signature cannot fill twice (nonce consumed).
        // Re-bond so the replay is rejected by the nonce, not by escrow.
        vm.prank(solver);
        router.depositBorrowEscrow(address(token0), 40 ether);
        _mockFill();
        vm.expectRevert(EswapRouter.IntentAlreadyFilled.selector);
        vm.prank(relayer);
        router.swapWithIntent(_params(intent), trader, intent, sig);
    }

    // --- ERC20 borrow escrow --------------------------------------------------

    function test_IntentSolver_Erc20EscrowFundsBorrow() public {
        // Solver pre-funds the borrow leg (token0) via escrow; NO router
        // approval is needed at fill time for the borrow leg.
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 40 ether, "escrow credited");

        EswapRouter.LendingIntent memory intent = _intent(9, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();

        _mockFill();
        vm.prank(relayer);
        router.swapWithIntent(_params(intent), trader, intent, sig);

        // The whole borrow leg (40 ether) came from escrow; nothing drawn from
        // the solver's wallet balance beyond escrow.
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 0, "escrow fully consumed for borrow leg");
        (,, uint256 borrowed,,,,,,) = hook.positions(key.toId(), trader);
        assertEq(borrowed, 40 ether);
        assertEq(hook.positionSolver(key.toId(), trader), solver);
    }

    function test_Intentsolver_Erc20Escrow_TopUpFromTransferFrom() public {
        // Escrow covers HALF the borrow; the rest comes from a direct transferFrom.
        // H-01: a third-party relayer cannot draw a solver wallet, so the solver
        // itself must submit this fill for the top-up leg to be reachable.
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 20 ether);
        vm.stopPrank();

        EswapRouter.LendingIntent memory intent = _intent(10, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();

        _mockFill();
        vm.prank(solver);
        router.swapWithIntent(_params(intent), trader, intent, sig);

        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 0, "escrow drained");
        assertEq(token0.balanceOf(solver), 60 ether, "the 20 ether shortfall came from the solver wallet");
    }

    // --- Escrow-capitalised permissionless solver (the CoW/aggregator leg) ----
    //
    // `swapMultiPoolForSolverFunded` is what `EswapCoWSettlement.fillOrder` calls.
    // It carries NO Eswap LendingIntent, so before the escrow leg existed an
    // anonymous CoW solver could never open a leveraged position: it was neither
    // governance-whitelisted nor intent-authorised, and `require(...)` reverted
    // with "Solver not authorized". Funding the borrow leg out of the solver's
    // own bond is what makes the orderbook route permissionless.

    /// @dev Builds the same SwapParams the CoW settlement contract would pass.
    function _cowParams() internal view returns (EswapRouter.SwapParams memory) {
        return EswapRouter.SwapParams({
            key: key,
            standardPoolKey: standardPoolKey,
            zeroForOne: true,
            amountSpecified: -10 ether, // margin 10 ether
            leverage: 5, // borrow = 40 ether
            solver: solver,
            hookData: abi.encode(true, uint8(5), trader),
            deadline: block.timestamp + 1 hours,
            minAmountOut: 45 ether
        });
    }

    function test_CowSolverFunded_Unwhitelisted_NoEscrow_Reverts() public {
        // Baseline: with no whitelist, no intent and no bond there is no
        // authorisation leg left, so the CoW route was closed.
        assertFalse(router.registeredSolvers(solver), "solver must NOT be whitelisted");
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);

        _mockFill();
        vm.prank(trader);
        vm.expectRevert(EswapRouter.SolverNotAuthorized.selector);
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, trader);
    }

    function test_CowSolverFunded_Unwhitelisted_UnderCollateralised_Reverts() public {
        // Bond covers only part of the notional: still rejected, because a
        // partial bond leaves an uncollateralised remainder leg.
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 39 ether); // one short of 40
        vm.stopPrank();

        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);

        _mockFill();
        vm.prank(trader);
        vm.expectRevert(EswapRouter.SolverNotAuthorized.selector);
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, trader);
    }

    function test_CowSolverFunded_Unwhitelisted_FullyCollateralised_Opens() public {
        // The new leg: an unwhitelisted, non-intent solver whose bond covers the
        // whole notional opens the position. No per-address SOLVER governance
        // entry. [AUDIT N-05] It still needs the settlement whitelist entry,
        // because it credits the order owner (`trader`) rather than itself.
        assertFalse(router.registeredSolvers(solver), "solver must NOT be whitelisted");
        router.setSettlementWhitelist(solver, true);

        // Bond EXACTLY the borrow leg (40 ether). The margin leg is a separate
        // direct `transferFrom` from `marginFunder`, so it must NOT be bonded.
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();

        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);

        _mockFill();
        vm.prank(solver);
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, solver);

        (address posTrader, uint256 collateral, uint256 borrowed, uint8 posLeverage,,,,, uint128 liquidity) =
            hook.positions(key.toId(), trader);
        assertEq(posTrader, trader, "position credited to the CoW order owner");
        assertEq(posLeverage, 5);
        assertEq(borrowed, 40 ether, "full notional borrowed from the bond");
        assertEq(collateral, (48 ether * 9990) / 10000);
        assertGt(liquidity, 0, "collateral rehypothecation deployed");

        // The solver is recorded as the position's solver, which is what routes
        // the rehypothecation yield to them on close/liquidation.
        assertEq(hook.positionSolver(key.toId(), trader), solver, "bonded solver recorded for yield routing");

        // The borrow leg was drawn entirely from the already-escrowed tokens, so
        // the ONLY fill-time `transferFrom` was the 10 ether margin. Walk the
        // solver's wallet: 100 (minted) - 40 (escrow deposit) - 10 (margin leg)
        // = 50, i.e. the 40 ether notional was never pulled a second time.
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 0, "borrow leg consumed from bond");
        assertEq(token0.balanceOf(solver), 50 ether, "notional not re-pulled from the wallet at fill time");
    }

    function test_CowSolverFunded_WhitelistedSolverCaller_StillWorksWithoutEscrow() public {
        // Regression: the legacy governance-whitelist leg is unchanged when the
        // registered solver is the initiator. H-01 only blocks THIRD PARTIES from
        // drawing a registered solver's wallet without an escrow bond.
        router.setSolverWhitelist(solver, true);
        // The solver-funded multi-pool path ALSO requires the funder to be
        // settlement-whitelisted when it is not the trader (it is the account
        // whose wallet is spent). That gate predates this suite; register both so
        // the test still exercises "no escrow needed for a registered solver".
        router.setSettlementWhitelist(solver, true);

        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();

        _mockFill();
        vm.prank(solver);
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, solver);

        (,, uint256 borrowed,,,,,,) = hook.positions(key.toId(), trader);
        assertEq(borrowed, 40 ether);
    }

    function test_CowSolverFunded_WhitelistedSolver_ThirdPartyNoEscrow_Reverts() public {
        // H-01: governance registration authorizes the solver, not every trader
        // that wants to spend that solver's allowance. A third-party initiator
        // must still bond the borrow in escrow.
        router.setSolverWhitelist(solver, true);

        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);

        _mockFill();
        vm.prank(trader);
        vm.expectRevert(EswapRouter.SolverNotAuthorized.selector);
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, trader);
    }

    function test_CowSolverFunded_EscrowSolver_RespectsNotionalCap() public {
        // Per-fill cap still binds a bonded solver: capitalisation admits the
        // solver, it does not exempt it from governance's exposure rail.
        router.setSolverNotionalCap(solver, 30 ether);

        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 50 ether);
        vm.stopPrank();

        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);

        _mockFill();
        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(EswapRouter.BorrowExceedsSolverNotionalCap.selector, 40 ether, 30 ether));
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, trader);
    }

    function test_CowSolverFunded_EscrowIsPerFillNotReusable() public {
        // The bond is SPENT per fill, so cumulative exposure can never exceed
        // cumulative deposits. One 40 ether bond funds exactly one 40 ether
        // borrow; a second fill without a fresh deposit is rejected.
        // [AUDIT N-05] The solver credits the order owner, so it is registered
        // as a settlement for this test.
        router.setSettlementWhitelist(solver, true);
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();

        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);

        _mockFill();
        vm.prank(solver);
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, solver);
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 0, "bond spent, not held against the position");

        // Second fill: escrow is now empty, so the solver is no longer capitalised
        // and the uncollateralised remainder leg is refused.
        _mockFill();
        vm.prank(trader);
        vm.expectRevert(EswapRouter.SolverNotAuthorized.selector);
        router.swapMultiPoolForSolverFunded(_cowParams(), trader, trader);
    }

    function test_Erc20BorrowEscrow_DepositWithdraw_RoundTrip() public {
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 25 ether);
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 25 ether);
        assertEq(token0.balanceOf(address(router)), 25 ether, "escrow tokens held by the router");

        router.withdrawBorrowEscrow(address(token0), 10 ether);
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 15 ether);
        assertEq(token0.balanceOf(solver), 85 ether, "withdrawn funds returned");

        // Over-draw reverts.
        vm.expectRevert(
            abi.encodeWithSelector(EswapRouter.InsufficientBorrowEscrow.selector, 15 ether, 16 ether)
        );
        router.withdrawBorrowEscrow(address(token0), 16 ether);
        vm.stopPrank();
    }

    // --- Notional cap ---------------------------------------------------------

    function test_IntentSolver_NotionalCap_Enforced() public {
        // Cap the solver at 30 ether borrow per fill (below the 40 ether borrow
        // this 10 ether @ 5x intent requires) - even a signed intent can't.
        router.setSolverNotionalCap(solver, 30 ether);
        EswapRouter.LendingIntent memory intent = _intent(11, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        // Solver is the caller, so the cap (not escrow) is the binding check.
        vm.prank(solver);
        vm.expectRevert(abi.encodeWithSelector(EswapRouter.BorrowExceedsSolverNotionalCap.selector, 40 ether, 30 ether));
        router.swapWithIntent(_params(intent), trader, intent, sig);
    }

    function test_IntentSolver_NotionalCap_ZeroUnlimited() public {
        router.setSolverNotionalCap(solver, 0); // 0 = unlimited (default)
        EswapRouter.LendingIntent memory intent = _intent(12, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        vm.startPrank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        // Third-party relay: H-01 requires the borrow to be escrow-bonded.
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();

        _mockFill();
        vm.prank(relayer);
        router.swapWithIntent(_params(intent), trader, intent, sig);

        (address posTrader,,,,,,,,) = hook.positions(key.toId(), trader);
        assertEq(posTrader, trader);
    }

    // --- Slippage floor is the trader's signed floor --------------------------

    function test_IntentSolver_RelayerCantLoosenSignedMinAmountOut() public {
        EswapRouter.LendingIntent memory intent = _intent(13, block.timestamp + 1 hours, solver);
        bytes memory sig = _sign(intent, traderPrivateKey);

        EswapRouter.SwapParams memory params = _params(intent);
        params.minAmountOut = 44 ether; // looser than the signed 45 ether floor
        vm.expectRevert(EswapRouter.IntentSlippageBelowSignedFloor.selector);
        router.swapWithIntent(params, trader, intent, sig);
    }
}