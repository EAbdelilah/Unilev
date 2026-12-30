// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock, PoolManagerRealTokenMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {EswapRouterExt} from "../EswapRouterExt.sol";
import {IPriceFeedForTrigger} from "../EswapRouterExt.sol";
import {EswapSettlement} from "../EswapSettlement.sol";
import {EswapLeverageAdapter} from "../EswapLeverageAdapter.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Third-audit (adversarial economic / multi-block MEV) PoCs.
///         All tests run on the mock PoolManager: no fork / RPC required.
contract AuditThirdAdversarialPoC is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    EswapLeverageAdapter public adapter;
    EswapSettlement public settlement;
    PoolKey public standardPoolKey;

    address public solver;

    function setUp() public override {
        manager = new PoolManagerCallbackMock();
        priceFeed = new PriceFeedMock();

        token0 = new ERC20Mock("Token 0", "TK0");
        token1 = new ERC20Mock("Token 1", "TK1");

        address hookAddress = address(uint160((1 << 159) | (1 << 158) | (1 << 153) | (1 << 152) | (1 << 148)));
        (address _hookLogic, address _hookLogic2) = EswapHookDeployLib.deployLogic(address(manager), address(priceFeed));
        deployCodeTo(
            "EswapMarginHook.sol:EswapMarginHook",
            abi.encode(manager, priceFeed, _hookLogic, _hookLogic2, address(this)),
            hookAddress
        );
        hook = EswapMarginHook(payable(hookAddress));

        router = new EswapRouter(manager);
        router.setTrustedHook(address(hook));
        adapter = new EswapLeverageAdapter(router);
        settlement = new EswapSettlement(router);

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
        EswapMarginHookLogic(payable(address(hook))).setStandardPoolKey(key.toId(), standardPoolKey);

        manager.setSlot0(key.toId(), 1 << 96, 0);
        manager.setSlot0(standardPoolKey.toId(), 1 << 96, 0);

        router.setExecutorWhitelist(address(adapter), true);
        router.setSolverWhitelist(address(settlement), true);
        // [AUDIT N-05] `settlement.fill` credits the order recipient, not the
        // margin funder, so it needs the settlement whitelist entry.
        router.setSettlementWhitelist(address(settlement), true);

        solver = makeAddr("solver");
        router.setSolverWhitelist(solver, true);
        adapter.registerPool(address(token0), address(token1), 3000, key, standardPoolKey);
        adapter.setDefaultSolver(solver);

        token0.mint(solver, 10_000 ether);
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();

        token0.mint(address(hook), 10_000 ether);
        token1.mint(address(hook), 10_000 ether);
    }

    // -------------------------------------------------------------------------
    // PoC 1 - third-party forced open is now blocked (F-02)
    // -------------------------------------------------------------------------

    function test_PoC_Adapter_ThirdPartyForcedOpen_Blocked() public {
        address victim = makeAddr("victim");
        address attacker = makeAddr("attacker");

        token0.mint(victim, 1_000 ether);
        vm.prank(victim);
        token0.approve(address(router), type(uint256).max);

        uint8 leverage = 5;
        uint256 margin = 10 ether;
        manager.setNextSwapDelta(-int128(int256(margin * leverage)), 47 ether);

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(EswapLeverageAdapter.ExecutorNotApproved.selector, victim, attacker));
        adapter.exactInputSingleWithLeverage(address(token0), address(token1), 3000, leverage, margin, 0, victim);

        // Victim untouched.
        assertEq(token0.balanceOf(victim), 1_000 ether, "victim balance untouched");
        (address posTrader,,,,,,,,) = hook.positions(key.toId(), victim);
        assertEq(posTrader, address(0), "no position opened for victim");

        // After the victim approves the executor, a third party may act on their
        // behalf.
        vm.prank(victim);
        adapter.setExecutorApproval(attacker, true);
        token0.mint(address(hook), 10_000 ether);
        token1.mint(address(hook), 10_000 ether);
        // Third-party draw (victim != solver) requires bonded escrow under the
        // current router consent model.
        vm.startPrank(solver);
        router.depositBorrowEscrow(address(token0), 40 ether);
        vm.stopPrank();
        manager.setNextSwapDelta(-int128(int256(margin * leverage)), 47 ether);
        vm.prank(attacker);
        adapter.exactInputSingleWithLeverage(address(token0), address(token1), 3000, leverage, margin, 0, victim);
        (posTrader,,,,,,,,) = hook.positions(key.toId(), victim);
        assertEq(posTrader, victim, "position opens only after approval");
    }

    // -------------------------------------------------------------------------
    // X-03 (new model): settlement holds no pooled repayment; filler is solver.
    // Replaces the old pro-rata/claim-repayment PoCs which targeted the removed
    // pooled-claim design.
    // -------------------------------------------------------------------------

    function _originDataFor(uint256 margin, uint8 leverage, address recipient) internal view returns (bytes memory) {
        return abi.encode(
            key,
            standardPoolKey,
            true,
            int256(margin),
            leverage,
            address(0),
            abi.encode(true, leverage, recipient),
            uint256(0)
        );
    }

    function _consent(
        EswapSettlement s,
        uint256 recipientPk,
        bytes32 orderId,
        bytes memory originData,
        uint256 deadline
    ) internal returns (bytes memory) {
        bytes32 structHash =
            keccak256(abi.encode(s.FILL_CONSENT_TYPEHASH(), orderId, keccak256(originData), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", s.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 sv) = vm.sign(recipientPk, digest);
        return abi.encode(deadline, abi.encodePacked(r, sv, v));
    }

    function _bond(address who, uint256 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), amount);
        vm.stopPrank();
    }

    function _fill(bytes32 orderId, address filler, uint256 recipientPk, address recipient) internal {
        _bond(filler, 40 ether);
        bytes memory originData = _originDataFor(10 ether, 5, recipient);
        bytes memory fd = _consent(settlement, recipientPk, orderId, originData, block.timestamp + 1 hours);
        token0.mint(filler, 10 ether); // margin
        vm.startPrank(filler);
        token0.approve(address(settlement), type(uint256).max);
        settlement.fill(orderId, originData, fd);
        vm.stopPrank();
    }

    /// @dev X-03 PoC: each filler is the recorded solver and receives its own
    ///      principal directly on close. A shortfall on one position does NOT
    ///      touch the other filler and the settlement never holds a pooled balance.
    function test_PoC_Settlement_FillerIsolation_NoPooledClaim() public {
        (address aliceRecipient, uint256 alicePk) = makeAddrAndKey("aliceRecipient");
        (address malloryRecipient, uint256 malloryPk) = makeAddrAndKey("malloryRecipient");
        address alice = makeAddr("alice");
        address mallory = makeAddr("mallory");

        bytes32 aliceOrder = keccak256("alice-order");
        bytes32 malloryOrder = keccak256("mallory-order");

        manager.setNextSwapDelta(-50 ether, 48 ether);
        _fill(aliceOrder, alice, alicePk, aliceRecipient);
        manager.setNextSwapDelta(-50 ether, 48 ether);
        _fill(malloryOrder, mallory, malloryPk, malloryRecipient);

        // Filler is the solver (not the settlement) and recipient owns the position.
        assertEq(settlement.orderFiller(aliceOrder), alice);
        assertEq(settlement.orderFiller(malloryOrder), mallory);
        assertEq(settlement.filledRecipient(aliceOrder), aliceRecipient);
        assertEq(hook.positionSolver(key.toId(), aliceRecipient), alice, "alice filler is solver");
        assertEq(hook.positionSolver(key.toId(), malloryRecipient), mallory, "mallory filler is solver");
        assertEq(token0.balanceOf(address(settlement)), 0, "settlement holds nothing after fills");

        uint256 aliceBefore = token0.balanceOf(alice);
        uint256 malloryBefore = token0.balanceOf(mallory);

        // Alice closes healthy: full principal (40) returned to Alice filler.
        manager.setNextSwapDelta(48 ether, -47952000000000000000);
        vm.prank(aliceRecipient);
        router.closePosition(address(hook), key, aliceRecipient, address(0), 0);

        // Mallory closes short: only 15 returned to Mallory filler (shortfall borne by filler).
        manager.setNextSwapDelta(15 ether, -47952000000000000000);
        vm.prank(malloryRecipient);
        router.closePosition(address(hook), key, malloryRecipient, address(0), 0);

        assertEq(token0.balanceOf(alice) - aliceBefore, 40 ether, "alice gets her own principal");
        assertEq(token0.balanceOf(mallory) - malloryBefore, 15 ether, "mallory bears own shortfall");
        // No pooled balance, no cross-contamination, nothing to rescue/claim.
        assertEq(token0.balanceOf(address(settlement)), 0, "settlement never pools repayments");
    }

    /// @dev X-01 PoC (settlement surface): a filler cannot replay a consent with a
    ///      tampered minAmountOut, so origin-data binding holds at the fill boundary.
    function test_PoC_Settlement_FillBindsOriginData() public {
        (address recipient, uint256 pk) = makeAddrAndKey("boundRecipient");
        address alice = makeAddr("aliceBinder");
        _bond(alice, 40 ether);
        bytes32 orderId = keccak256("bound-order");
        bytes memory signedData = _originDataFor(10 ether, 5, recipient);
        // Sign consent over minAmountOut=0 but attempt to claim it authorized a
        // different payload by swapping the originData (different recipient) at fill time.
        bytes memory fd = _consent(settlement, pk, orderId, signedData, block.timestamp + 1 hours);
        bytes memory tampered = _originDataFor(10 ether, 5, makeAddr("redirected"));

        token0.mint(alice, 10 ether);
        vm.startPrank(alice);
        token0.approve(address(settlement), type(uint256).max);
        vm.expectRevert(EswapSettlement.InvalidFillConsent.selector);
        settlement.fill(orderId, tampered, fd);
        vm.stopPrank();
    }
}

/// @notice PoC 3 - JIT spot RFQ oracle bounds now fail-closed (F-01)
contract AuditThirdJITDrainPoC is Test {
    using PoolIdLibrary for PoolKey;

    EswapMarginHook public hook;
    PoolManagerRealTokenMock public manager;
    EswapRouter public router;
    EswapRouterExt public ext;
    ERC20Mock public token0;
    ERC20Mock public token1;
    PoolKey public key;

    address public swapper = address(0xAAAA);
    uint256 solverPk = 0xB0B;
    address public solver;

    function _signJIT(EswapRouterExt.JITSpotParams memory params) internal view returns (bytes memory sig) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", ext.DOMAIN_SEPARATOR(), ext.hashJITSpotConsent(params)));
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(solverPk, digest);
        sig = abi.encodePacked(r, ss, v);
    }

    function setUp() public {
        solver = vm.addr(solverPk);
        manager = new PoolManagerRealTokenMock();
        PriceFeedMock priceFeed = new PriceFeedMock();

        token0 = new ERC20Mock("Token 0", "TK0");
        token1 = new ERC20Mock("Token 1", "TK1");

        address hookAddress = address(uint160((1 << 159) | (1 << 158) | (1 << 153) | (1 << 152) | (1 << 148)));
        (address _hookLogic, address _hookLogic2) = EswapHookDeployLib.deployLogic(address(manager), address(priceFeed));
        deployCodeTo(
            "EswapMarginHook.sol:EswapMarginHook",
            abi.encode(manager, priceFeed, _hookLogic, _hookLogic2, address(this)),
            hookAddress
        );
        hook = EswapMarginHook(payable(hookAddress));

        router = new EswapRouter(manager);
        router.setTrustedHook(address(hook));
        ext = new EswapRouterExt(manager, address(router));
        router.setRouterExt(address(ext));

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });

        hook.setRouterAndMinCollateralUsd(address(router), 0);
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        ext.setJitApprovedSwapper(swapper, true);
        router.setSolverWhitelist(solver, true);

        token0.mint(swapper, 1_000 ether);
        token1.mint(solver, 1_000 ether);
        token1.mint(address(manager), 1_000 ether);

        vm.prank(swapper);
        token0.approve(address(ext), type(uint256).max);
        vm.prank(solver);
        token1.approve(address(ext), type(uint256).max);
    }

    function test_PoC_JIT_UnsetFeed_Reverts() public {
        // Floor armed by default; an unset triggerPriceFeed must FAIL CLOSED.
        assertEq(ext.jitOracleFloorLeniencyBps(), 200, "floor armed by default");
        assertEq(address(ext.triggerPriceFeed()), address(0), "feed unset");

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(1 ether),
            solver: solver,
            solverOutput: 900 ether,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params);
        vm.prank(swapper);
        vm.expectRevert(EswapRouterExt.JitOraclePriceUnavailable.selector);
        ext.executeJITSpotSwap(params, sig);
    }

    function test_PoC_JIT_AboveCeiling_Reverts() public {
        // Set a fair price feed (1:1) - oracle band is 0.98..1.02 ether.
        PriceFeedMock feed = new PriceFeedMock();
        feed.setPrice(address(token0), 1e18);
        feed.setPrice(address(token1), 1e18);
        ext.setTriggerPriceFeed(IPriceFeedForTrigger(address(feed)));

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(1 ether),
            solver: solver,
            solverOutput: 900 ether,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params);
        vm.prank(swapper);
        vm.expectRevert(); // JitFillAboveOracleCeiling
        ext.executeJITSpotSwap(params, sig);
    }

    function test_PoC_JIT_FairFill_Succeeds() public {
        PriceFeedMock feed = new PriceFeedMock();
        feed.setPrice(address(token0), 1e18);
        feed.setPrice(address(token1), 1e18);
        ext.setTriggerPriceFeed(IPriceFeedForTrigger(address(feed)));

        uint256 swapperBefore = token1.balanceOf(swapper);
        uint256 solverBefore = token1.balanceOf(solver);

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(1 ether),
            solver: solver,
            solverOutput: 1 ether,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params);
        vm.prank(swapper);
        ext.executeJITSpotSwap(params, sig);

        assertEq(token1.balanceOf(swapper) - swapperBefore, 1 ether, "swapper receives fair output");
        assertEq(solverBefore - token1.balanceOf(solver), 1 ether, "solver pays fair output");
    }
}
