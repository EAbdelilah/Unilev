// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {V5LegacyCompat} from "./V5LegacyCompat.sol";

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {EswapSettlement} from "../EswapSettlement.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

contract EswapSettlementTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    EswapSettlement public settlement;
    PoolKey public standardPoolKey;
    address public trader;
    address public filler;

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
        EswapMarginHookLogic(payable(address(hook))).setStandardPoolKey(key.toId(), standardPoolKey);

        manager.setSlot0(key.toId(), 1 << 96, 0);
        manager.setSlot0(standardPoolKey.toId(), 1 << 96, 0);

        settlement = new EswapSettlement(router);
        router.setSolverWhitelist(address(settlement), true);
        // [AUDIT N-05] `fill` credits the order recipient, not the margin
        // funder, so the settler must be on the settlement whitelist too.
        router.setSettlementWhitelist(address(settlement), true);

        trader = makeAddr("trader");
        filler = makeAddr("filler");

        token0.mint(filler, 100 ether);
        token1.mint(address(hook), 100 ether);
        token0.mint(address(hook), 100 ether);

        vm.startPrank(filler);
        token0.approve(address(settlement), type(uint256).max);
        vm.stopPrank();
    }

    function _originData(uint256 margin, uint256 minAmountOut) internal view returns (bytes memory) {
        return _originDataFor(margin, minAmountOut, trader);
    }

    function _originDataFor(uint256 margin, uint256 minAmountOut, address recipient)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(
            key, standardPoolKey, true, int256(margin), uint8(5), address(0),
            abi.encode(true, uint8(5), recipient), minAmountOut
        );
    }

    function test_Fill_OpensPosition() public {
        bytes32 orderId = keccak256("test-order-1");

        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 0), "");

        // [FIX H-4] The position must be credited to the RECIPIENT (trader),
        // never to the settlement contract.
        (, uint256 collateral,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), trader);
        assertGt(collateral, 0, "position not opened under recipient");
        assertEq(settlement.filledRecipient(orderId), trader, "order must record the recipient");
    }

    function test_Fill_EmitsEvent() public {
        bytes32 orderId = keccak256("test-order-2");

        vm.expectEmit(true, true, true, true);
        emit EswapSettlement.PositionFilled(orderId, trader, address(token0), 10 ether);

        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 0), "");
    }

    function test_Fill_LowLeverage() public {
        bytes32 orderId = keccak256("test-order-3");

        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 0), "");

        (, uint256 collateral,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), trader);
        assertGt(collateral, 0, "position not opened");
    }

    function test_Fill_SettlementWhitelisted_FundsBorrowFromOwnEscrow() public {
        // A settlement that is NOT on the solver whitelist is still authorised by
        // its own borrow escrow: fill() deposits the bridged borrow leg into
        // erc20BorrowEscrow[settlement] before the router call, so the router's
        // solver check passes and the borrow is drawn from that escrow (no
        // per-address solver entry needed). [AUDIT N-05] It DOES need the
        // settlement whitelist entry because it credits `trader`, not itself.
        EswapSettlement unlisted = new EswapSettlement(router);
        assertFalse(router.registeredSolvers(address(unlisted)), "fresh settler must start unregistered");
        router.setSettlementWhitelist(address(unlisted), true);

        token0.mint(filler, 10 ether);
        vm.startPrank(filler);
        token0.approve(address(unlisted), type(uint256).max);
        unlisted.fill(keccak256("unlisted-order"), _originData(10 ether, 0), "");
        vm.stopPrank();

        (, uint256 collateral,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), trader);
        assertGt(collateral, 0, "position must open via the settler's own escrow");
        assertEq(router.erc20BorrowEscrow(address(unlisted), address(token0)), 0, "borrow escrow fully consumed");
    }

    /// @dev [AUDIT N-05] A settler that is neither the margin funder nor on the
    ///      settlement whitelist cannot credit an arbitrary trader.
    ///
    ///      NOTE (F-10): the live deployed router still has the weaker guard; this
    ///      asserts the fixed source behaviour and will pass after router redeploy.
    function test_Fill_UnwhitelistedSettlement_Reverts() public {
        EswapSettlement unlisted = new EswapSettlement(router);
        assertFalse(router.settlementWhitelist(address(unlisted)), "fresh settler must start unwhitelisted");

        token0.mint(filler, 10 ether);
        vm.startPrank(filler);
        token0.approve(address(unlisted), type(uint256).max);
        vm.expectRevert(EswapRouter.ExecutorUnauthorized.selector);
        unlisted.fill(keccak256("unwhitelisted-order"), _originData(10 ether, 0), "");
        vm.stopPrank();
    }

    function test_RescueToken() public {
        token0.mint(address(settlement), 5 ether);

        address recipient = makeAddr("recipient");
        settlement.rescueToken(address(token0), recipient, 5 ether);

        assertEq(token0.balanceOf(recipient), 5 ether, "rescue amount mismatch");
    }

    function test_RescueToken_OnlyOwner() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", makeAddr("stranger")));
        settlement.rescueToken(address(token0), makeAddr("recipient"), 5 ether);
    }

    /// @dev [FIX H-3] The settlement no longer hardcodes minAmountOut:0 — the
    ///      floor is forwarded from originData and enforced inside the router's
    ///      swap, so a sandwiched fill backs out atomically (no position).
    function test_Fill_SlippageRevertsAboveOutput() public {
        bytes32 orderId = keccak256("test-order-slippage");

        // margin 10 ether, 5x → notional 50 ether → mock fill output = 48 ether.
        vm.expectRevert(abi.encodeWithSelector(EswapRouter.SwapOutputBelowMinimum.selector, 48 ether, 49 ether));
        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 49 ether), "");

        (address posTrader,,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), address(settlement));
        assertEq(posTrader, address(0), "no position after slippage revert");
    }

    /// @dev [FIX H-4] The recipient owns the position after fill; closing it pays
    ///      the net proceeds STRAIGHT to the recipient (the settlement never
    ///      holds the position or its proceeds).
    function test_Close_RecipientReceivesProceedsDirectly() public {
        bytes32 orderId = keccak256("test-order-close");

        uint256 traderBalBefore = token1.balanceOf(trader);

        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 0), "");

        (, uint256 collateralForTrader,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), trader);
        assertGt(collateralForTrader, 0, "recipient must own the position");

        // The recipient closes their own position direct via the router (C-1 rule).
        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, address(settlement), 0);

        (, uint256 collateralAfter,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), trader);
        assertEq(collateralAfter, 0, "position must be closed");

        // Close unwinds token1 collateral back into the DEBT currency (token0),
        // repays the solver, and pays the net remainder to the recipient direct.
        assertGt(token0.balanceOf(trader), 0, "recipient must receive close proceeds directly");
        // The settlement only re-holds its SOLVER REPAYMENT (40 ether borrow
        // principal) — zero trader remainder is captured by it.
        assertEq(token0.balanceOf(address(settlement)), 40 ether, "settlement must hold only the borrow repayment");
    }

    /// @dev [AUDIT CRIT-ACT-02] The filler that bridged the notional is the
    ///      position's solver, so a close returns the borrow principal HERE.
    ///      It must be reclaimable by that filler alone, with no owner action.
    function test_ClaimRepayment_FillerRecoversBorrowPrincipal() public {
        bytes32 orderId = keccak256("test-order-claim");

        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 0), "");

        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, address(settlement), 0);

        uint256 held = token0.balanceOf(address(settlement));
        assertEq(held, 40 ether, "settlement holds the borrow repayment");
        assertEq(settlement.fillerPrincipal(orderId), 40 ether, "principal recorded for the filler");

        uint256 fillerBefore = token0.balanceOf(filler);
        vm.prank(filler);
        uint256 claimed = settlement.claimRepayment(orderId);

        assertEq(claimed, 40 ether, "full principal claimed");
        assertEq(token0.balanceOf(filler), fillerBefore + 40 ether, "filler made whole");
        assertEq(token0.balanceOf(address(settlement)), 0, "nothing stranded");

        // Replay / double-claim is impossible.
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.NothingToClaim.selector);
        settlement.claimRepayment(orderId);
    }

    /// @dev A third party must never be able to redirect a filler's repayment.
    function test_ClaimRepayment_OnlyFiller() public {
        bytes32 orderId = keccak256("test-order-claim-auth");

        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 0), "");

        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, address(settlement), 0);

        vm.prank(trader);
        vm.expectRevert(EswapSettlement.NotFiller.selector);
        settlement.claimRepayment(orderId);
    }

    /// @dev [AUDIT NEW-CRIT-01] A filler whose position is still OPEN must not be
    ///      able to claim: its principal has not been returned yet, so any payout
    ///      would spend the repayment that another (already closed) order parked
    ///      in this settlement.
    function test_ClaimRepayment_RevertsWhilePositionOpen() public {
        bytes32 orderId = keccak256("test-order-still-open");

        vm.prank(filler);
        settlement.fill(orderId, _originData(10 ether, 0), "");

        // Position is live: the hook still records this settlement as its solver.
        assertEq(V5LegacyCompat.positionSolver(address(hook), key.toId(), trader), address(settlement), "position must be open");

        vm.prank(filler);
        vm.expectRevert(EswapSettlement.PositionStillOpen.selector);
        settlement.claimRepayment(orderId);
    }

    /// @dev [AUDIT NEW-CRIT-01] Cross-order theft: filler B (position open) must
    ///      not be able to spend filler A's already-returned repayment.
    function test_ClaimRepayment_CannotDrainAnotherOrdersRepayment() public {
        bytes32 orderA = keccak256("order-a");
        bytes32 orderB = keccak256("order-b");
        address traderB = makeAddr("traderB");

        // A fills and its trader closes: A's repayment now sits in the settlement.
        vm.prank(filler);
        settlement.fill(orderA, _originData(10 ether, 0), "");
        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, address(settlement), 0);
        assertEq(token0.balanceOf(address(settlement)), 40 ether, "A's repayment parked");

        // B fills for a DIFFERENT trader, and B's position stays OPEN.
        address fillerB = makeAddr("fillerB");
        token0.mint(fillerB, 50 ether);
        vm.prank(fillerB);
        token0.approve(address(settlement), type(uint256).max);
        vm.prank(fillerB);
        settlement.fill(orderB, _originDataFor(10 ether, 0, traderB), "");

        // B cannot touch A's money while its own position is live.
        vm.prank(fillerB);
        vm.expectRevert(EswapSettlement.PositionStillOpen.selector);
        settlement.claimRepayment(orderB);
        assertEq(token0.balanceOf(address(settlement)), 40 ether, "A's repayment untouched");

        // A still gets paid in full.
        uint256 before = token0.balanceOf(filler);
        vm.prank(filler);
        assertEq(settlement.claimRepayment(orderA), 40 ether);
        assertEq(token0.balanceOf(filler), before + 40 ether, "A made whole");
    }

    /// @dev [LIVENESS] A trader who reopens the same pool must not lock an earlier
    ///      order's repayment: that order's position has closed, so its claim is
    ///      allowed. The genuinely open order keeps its own gate.
    function test_ClaimRepayment_ReopenDoesNotBlockEarlierClaim() public {
        bytes32 orderA = keccak256("order-a-reopen");
        bytes32 orderB = keccak256("order-b-reopen");

        vm.prank(filler);
        settlement.fill(orderA, _originData(10 ether, 0), "");
        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, address(settlement), 0);
        assertEq(token0.balanceOf(address(settlement)), 40 ether, "A repayment parked");

        // The same trader reopens the same pool through a second order.
        vm.prank(filler);
        settlement.fill(orderB, _originData(10 ether, 0), "");

        vm.prank(filler);
        assertEq(settlement.claimRepayment(orderA), 40 ether, "A claim not blocked by the reopen");

        vm.prank(filler);
        vm.expectRevert(EswapSettlement.PositionStillOpen.selector);
        settlement.claimRepayment(orderB);
    }

    /// @dev [INSURANCE POLICY] Coverage defaults to full (10000 bps) and is owner-tunable.
    function test_InsuranceCoverageBps_DefaultsToFullAndIsOwnerAdjustable() public {
        assertEq(hook.insuranceCoverageBps(), 10_000, "full coverage by default");
        hook.setInsuranceCoverageBps(5_000);
        assertEq(hook.insuranceCoverageBps(), 5_000, "lowered by owner");
        vm.expectRevert(EswapMarginHook.BpsTooHigh.selector);
        hook.setInsuranceCoverageBps(10_001);
    }

    /// @dev [AUDIT S12-12] `fill` rejects `recipient == address(this)` and
    ///      out-of-range leverage before any token pull or approval math runs.
    function test_Fill_RejectsSelfRecipientAndBadLeverage() public {
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.ZeroAddress.selector);
        settlement.fill(keccak256("self-recipient"), _originDataFor(10 ether, 0, address(settlement)), "");

        bytes memory badLev0 = abi.encode(
            key, standardPoolKey, true, int256(10 ether), uint8(0), address(0),
            abi.encode(true, uint8(0), trader), uint256(0)
        );
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.InvalidLeverage.selector);
        settlement.fill(keccak256("bad-lev-0"), badLev0, "");

        bytes memory badLev21 = abi.encode(
            key, standardPoolKey, true, int256(10 ether), uint8(21), address(0),
            abi.encode(true, uint8(21), trader), uint256(0)
        );
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.InvalidLeverage.selector);
        settlement.fill(keccak256("bad-lev-21"), badLev21, "");
    }

    // --- Revenue lever: settlement-rail service fee ---

    function test_RailFee_Setters_OnlyOwner_Caps_And_Recipient() public {
        assertEq(settlement.protocolFeeBps(), 0, "fee defaults off");
        assertEq(settlement.feeRecipient(), address(this), "fee recipient defaults to deployer");

        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        settlement.setProtocolFeeBps(1);

        vm.expectRevert(EswapSettlement.FeeTooHigh.selector);
        settlement.setProtocolFeeBps(101);

        vm.expectEmit(true, false, false, true, address(settlement));
        emit EswapSettlement.ProtocolFeeBpsSet(50);
        settlement.setProtocolFeeBps(50);
        assertEq(settlement.protocolFeeBps(), 50);
        settlement.setProtocolFeeBps(100);

        vm.expectRevert(EswapSettlement.ZeroAddress.selector);
        settlement.setFeeRecipient(address(0));

        address newRecipient = makeAddr("railFeeRecipient");
        vm.expectEmit(true, false, false, true, address(settlement));
        emit EswapSettlement.FeeRecipientSet(newRecipient);
        settlement.setFeeRecipient(newRecipient);
        assertEq(settlement.feeRecipient(), newRecipient);
    }

    function test_RailFee_Erc20_ChargedToFillerAndForwarded() public {
        address feeRecipient = makeAddr("railFeeRecipient");
        settlement.setProtocolFeeBps(50); // 0.5% of margin
        settlement.setFeeRecipient(feeRecipient);

        bytes32 orderId = keccak256("fee-order-erc20");
        uint256 margin = 10 ether;
        uint8 leverage = 5;
        uint256 notional = margin * uint256(leverage);
        uint256 expectedFee = (margin * 50) / 10_000;

        uint256 fillerBefore = token0.balanceOf(filler);
        uint256 feeBefore = token0.balanceOf(feeRecipient);

        vm.expectEmit(true, true, true, true, address(settlement));
        emit EswapSettlement.RailFeeCharged(orderId, filler, address(token0), expectedFee);

        vm.prank(filler);
        settlement.fill(orderId, _originData(margin, 0), "");

        assertEq(token0.balanceOf(feeRecipient) - feeBefore, expectedFee, "fee forwarded to recipient");
        assertEq(fillerBefore - token0.balanceOf(filler), notional + expectedFee, "filler pays notional + fee");
        (, uint256 collateral,,,,,,,) = V5LegacyCompat.positions(address(hook), key.toId(), trader);
        assertGt(collateral, 0, "position still opened");
    }

    function test_RailFee_DefaultZero_ChargesNothing() public {
        bytes32 orderId = keccak256("fee-order-zero");
        uint256 margin = 10 ether;
        uint256 notional = margin * 5;
        uint256 fillerBefore = token0.balanceOf(filler);
        uint256 recipientBefore = token0.balanceOf(settlement.feeRecipient());

        vm.prank(filler);
        settlement.fill(orderId, _originData(margin, 0), "");

        assertEq(fillerBefore - token0.balanceOf(filler), notional, "only notional charged");
        assertEq(token0.balanceOf(settlement.feeRecipient()), recipientBefore, "no fee with default 0 bps");
    }
}
