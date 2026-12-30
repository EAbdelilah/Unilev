// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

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

    uint256 internal constant TRADER_PK = 0xA11CE;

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
        deployCodeTo(
            "EswapMarginHook.sol:EswapMarginHook",
            abi.encode(manager, priceFeed, _hookLogic, _hookLogic2, address(this)),
            hookAddress
        );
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
        router.setSettlementWhitelist(address(settlement), true);

        trader = vm.addr(TRADER_PK);
        filler = makeAddr("filler");

        token0.mint(filler, 100 ether);
        token1.mint(address(hook), 100 ether);
        token0.mint(address(hook), 100 ether);

        vm.startPrank(filler);
        token0.approve(address(settlement), type(uint256).max);
        token0.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ─── helpers ─────────────────────────────────────────────────────────────

    /// @dev Origin payload. Mirrors what the user signs on the origin chain.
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

    /// @dev Recipient's FillConsent over (orderId, originData, deadline), packed as
    ///      the settlement's `fillerData`.
    function _fillerData(EswapSettlement s, uint256 pk, bytes32 orderId, bytes memory originData, uint256 deadline)
        internal
        returns (bytes memory)
    {
        bytes32 structHash =
            keccak256(abi.encode(s.FILL_CONSENT_TYPEHASH(), orderId, keccak256(originData), deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", s.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 sv) = vm.sign(pk, digest);
        return abi.encode(deadline, abi.encodePacked(r, sv, v));
    }

    /// @dev Filler pre-funds its own borrow escrow on the router (X-03 model).
    function _bond(address who, uint256 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(router), type(uint256).max);
        router.depositBorrowEscrow(address(token0), amount);
        vm.stopPrank();
    }

    function _fill(bytes32 orderId, uint256 minAmountOut) internal {
        bytes memory originData = _originData(10 ether, minAmountOut);
        bytes memory fd = _fillerData(settlement, TRADER_PK, orderId, originData, block.timestamp + 1 hours);
        vm.prank(filler);
        settlement.fill(orderId, originData, fd);
    }

    // ─── X-01: origin binding ────────────────────────────────────────────────

    function test_Fill_OpensPosition_RecordsFillerAsSolver() public {
        _bond(filler, 40 ether);
        bytes32 orderId = keccak256("order-1");
        _fill(orderId, 0);

        (, uint256 collateral,,,,,,,) = hook.positions(key.toId(), trader);
        assertGt(collateral, 0, "position credited to recipient");
        assertEq(settlement.filledRecipient(orderId), trader);
        assertEq(settlement.orderFiller(orderId), filler);
        // X-03: the FILLER is the solver, not the settlement.
        assertEq(hook.positionSolver(key.toId(), trader), filler, "filler must be the position solver");
    }

    /// @dev X-01 PoC: a filler who alters minAmountOut (user signed 49) to 0 is
    ///      rejected, because the recipient's consent covers the exact originData.
    function test_X01_FillerCannotLowerSignedSlippageFloor() public {
        _bond(filler, 40 ether);
        bytes32 orderId = keccak256("order-x01");
        bytes memory signedData = _originData(10 ether, 49 ether);
        bytes memory fd = _fillerData(settlement, TRADER_PK, orderId, signedData, block.timestamp + 1 hours);

        bytes memory tamperedData = _originData(10 ether, 0);
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.InvalidFillConsent.selector);
        settlement.fill(orderId, tamperedData, fd);
    }

    /// @dev X-01: a filler cannot redirect the position to a different recipient.
    function test_X01_FillerCannotRedirectRecipient() public {
        _bond(filler, 40 ether);
        bytes32 orderId = keccak256("order-x01-recipient");
        bytes memory signedData = _originData(10 ether, 0);
        bytes memory fd = _fillerData(settlement, TRADER_PK, orderId, signedData, block.timestamp + 1 hours);

        bytes memory redirected = _originDataFor(10 ether, 0, makeAddr("attacker"));
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.InvalidFillConsent.selector);
        settlement.fill(orderId, redirected, fd);
    }

    /// @dev X-01: a consent signed by anyone other than the recipient is rejected.
    function test_X01_ConsentMustBeSignedByRecipient() public {
        _bond(filler, 40 ether);
        bytes32 orderId = keccak256("order-x01-signer");
        bytes memory originData = _originData(10 ether, 0);
        bytes memory fd = _fillerData(settlement, 0xBAD, orderId, originData, block.timestamp + 1 hours);

        vm.prank(filler);
        vm.expectRevert(EswapSettlement.InvalidFillConsent.selector);
        settlement.fill(orderId, originData, fd);
    }

    function test_X01_ExpiredConsentReverts() public {
        _bond(filler, 40 ether);
        bytes32 orderId = keccak256("order-expired");
        bytes memory originData = _originData(10 ether, 0);
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory fd = _fillerData(settlement, TRADER_PK, orderId, originData, deadline);

        vm.warp(deadline + 1);
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.FillConsentExpired.selector);
        settlement.fill(orderId, originData, fd);
    }

    function test_Fill_ReplayReverts() public {
        _bond(filler, 80 ether);
        bytes32 orderId = keccak256("order-replay");
        _fill(orderId, 0);

        bytes memory originData = _originData(10 ether, 0);
        bytes memory fd = _fillerData(settlement, TRADER_PK, orderId, originData, block.timestamp + 1 hours);
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.OrderAlreadyFilled.selector);
        settlement.fill(orderId, originData, fd);
    }

    function test_Fill_SlippageRevertsAboveSignedFloor() public {
        _bond(filler, 40 ether);
        // margin 10, 5x -> notional 50, mock output 48, signed floor 49.
        bytes32 orderId = keccak256("order-slippage");
        bytes memory originData = _originData(10 ether, 49 ether);
        bytes memory fd = _fillerData(settlement, TRADER_PK, orderId, originData, block.timestamp + 1 hours);
        vm.expectRevert(abi.encodeWithSelector(EswapRouter.SwapOutputBelowMinimum.selector, 48 ether, 49 ether));
        vm.prank(filler);
        settlement.fill(orderId, originData, fd);
    }

    // ─── X-03: filler-as-solver settlement ───────────────────────────────────

    function test_Fill_WithoutBondReverts() public {
        bytes32 orderId = keccak256("order-unbonded");
        bytes memory originData = _originData(10 ether, 0);
        bytes memory fd = _fillerData(settlement, TRADER_PK, orderId, originData, block.timestamp + 1 hours);
        vm.expectRevert(EswapRouter.SolverNotAuthorized.selector);
        vm.prank(filler);
        settlement.fill(orderId, originData, fd);
    }

    /// @dev X-03 PoC: principal returns straight to the filler and the settlement
    ///      keeps nothing. Before the fix the settlement held the repayment and
    ///      exposed it to pro-rata claims and owner rescue.
    function test_X03_CloseReturnsPrincipalDirectlyToFiller() public {
        _bond(filler, 40 ether);
        bytes32 orderId = keccak256("order-close");
        uint256 fillerBefore = token0.balanceOf(filler);
        _fill(orderId, 0);

        vm.prank(trader);
        router.closePosition(address(hook), key, trader, address(0), 0);

        assertEq(token0.balanceOf(address(settlement)), 0, "settlement must hold no repayment");
        // filler paid 10 margin via the settlement and gets the 40 principal back.
        assertEq(token0.balanceOf(filler), fillerBefore + 30 ether, "principal returned to the filler");
    }

    function test_X03_SettlementHoldsNoBalanceAfterFill() public {
        _bond(filler, 40 ether);
        _fill(keccak256("order-nobalance"), 0);
        assertEq(token0.balanceOf(address(settlement)), 0, "no residual margin or borrow");
        assertEq(router.erc20BorrowEscrow(filler, address(token0)), 0, "escrow consumed");
    }

    function test_RescueToken_OwnerOnly() public {
        token0.mint(address(settlement), 5 ether);
        address recipient = makeAddr("recipient");
        settlement.rescueToken(address(token0), recipient, 5 ether);
        assertEq(token0.balanceOf(recipient), 5 ether);

        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", stranger));
        vm.prank(stranger);
        settlement.rescueToken(address(token0), recipient, 0);
    }

    // ─── guards ──────────────────────────────────────────────────────────────

    /// @dev [S12-12] recipient == settlement and out-of-range leverage revert before
    ///      any pull or consent check.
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

    /// @dev A settlement that is not on the settlement whitelist cannot credit a
    ///      trader (N-05), even with a valid recipient consent.
    function test_Fill_UnwhitelistedSettlement_Reverts() public {
        EswapSettlement unlisted = new EswapSettlement(router);
        _bond(filler, 40 ether);
        bytes32 orderId = keccak256("unwhitelisted-order");
        bytes memory originData = _originData(10 ether, 0);
        bytes memory fd = _fillerData(unlisted, TRADER_PK, orderId, originData, block.timestamp + 1 hours);

        vm.startPrank(filler);
        token0.approve(address(unlisted), type(uint256).max);
        vm.expectRevert(EswapRouter.ExecutorUnauthorized.selector);
        unlisted.fill(orderId, originData, fd);
        vm.stopPrank();
    }
}
