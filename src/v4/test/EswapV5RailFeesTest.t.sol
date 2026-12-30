// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {EswapUniswapXSettlement} from "../EswapUniswapXSettlement.sol";
import {EswapOneInchFusionSettlement} from "../EswapOneInchFusionSettlement.sol";
import {EswapSettlement} from "../EswapSettlement.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

/// @dev Receives ETH only if explicitly allowed; otherwise reverts the raw call.
contract EthRejecter {
    // No receive/fallback: any ETH transfer reverts.
}

/// @notice Settlement-rail service fee tests for the UniswapX and 1inch Fusion
///         rails: setters/caps/ownership, default-zero, and fee charged to the
///         solver in the margin token, forwarded directly to `feeRecipient`.
contract EswapV5FusionRailFeesTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    EswapUniswapXSettlement public ux;
    EswapOneInchFusionSettlement public fusion;
    PoolKey public standardPoolKey;

    uint256 internal traderPk = 0xA11CE;
    address internal trader;
    address internal solver = address(0x501);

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

        ux = new EswapUniswapXSettlement(router);
        fusion = new EswapOneInchFusionSettlement(router);
        router.setSettlementWhitelist(address(ux), true);
        router.setSettlementWhitelist(address(fusion), true);
        router.setSolverWhitelist(solver, true);

        trader = vm.addr(traderPk);
        token0.mint(trader, 100 ether);
        token0.mint(solver, 100 ether);
        vm.startPrank(solver);
        token0.approve(address(router), type(uint256).max);
        token0.approve(address(ux), type(uint256).max);
        token0.approve(address(fusion), type(uint256).max);
        router.depositBorrowEscrow(address(token0), 50 ether);
        vm.stopPrank();
        vm.prank(trader);
        token0.approve(address(ux), type(uint256).max);
        vm.prank(trader);
        token0.approve(address(fusion), type(uint256).max);
    }

    function _uxParams(uint256 margin, uint8 leverage, uint256 nonce)
        internal
        view
        returns (EswapUniswapXSettlement.FillParams memory p)
    {
        p = EswapUniswapXSettlement.FillParams({
            trader: trader,
            marginToken: address(token0),
            margin: margin,
            leverage: leverage,
            key: key,
            standardPoolKey: standardPoolKey,
            minAmountOut: 0,
            deadline: block.timestamp + 1000,
            nonce: nonce,
            signature: ""
        });
    }

    function _fusionParams(uint256 margin, uint8 leverage, uint256 nonce)
        internal
        view
        returns (EswapOneInchFusionSettlement.FillParams memory p)
    {
        p = EswapOneInchFusionSettlement.FillParams({
            trader: trader,
            marginToken: address(token0),
            margin: margin,
            leverage: leverage,
            key: key,
            standardPoolKey: standardPoolKey,
            minAmountOut: 0,
            deadline: block.timestamp + 1000,
            nonce: nonce,
            signature: ""
        });
    }

    function test_RailFee_Setters_Caps_And_Defaults() public {
        assertEq(ux.protocolFeeBps(), 0, "UX fee off by default");
        assertEq(ux.feeRecipient(), address(this), "UX recipient defaults to deployer");
        assertEq(fusion.protocolFeeBps(), 0, "Fusion fee off by default");
        assertEq(fusion.feeRecipient(), address(this), "Fusion recipient defaults to deployer");

        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        ux.setProtocolFeeBps(1);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        fusion.setProtocolFeeBps(1);

        vm.expectRevert(EswapUniswapXSettlement.FeeTooHigh.selector);
        ux.setProtocolFeeBps(101);
        vm.expectRevert(EswapOneInchFusionSettlement.FeeTooHigh.selector);
        fusion.setProtocolFeeBps(101);

        vm.expectRevert(EswapUniswapXSettlement.ZeroAddress.selector);
        ux.setFeeRecipient(address(0));
        vm.expectRevert(EswapOneInchFusionSettlement.ZeroAddress.selector);
        fusion.setFeeRecipient(address(0));

        address recipient = makeAddr("fusionRailFeeRecipient");
        vm.expectEmit(false, false, false, true, address(ux));
        emit EswapUniswapXSettlement.ProtocolFeeBpsSet(100);
        ux.setProtocolFeeBps(100);
        vm.expectEmit(true, false, false, true, address(ux));
        emit EswapUniswapXSettlement.FeeRecipientSet(recipient);
        ux.setFeeRecipient(recipient);
        assertEq(ux.protocolFeeBps(), 100);
        assertEq(ux.feeRecipient(), recipient);

        vm.expectEmit(false, false, false, true, address(fusion));
        emit EswapOneInchFusionSettlement.ProtocolFeeBpsSet(75);
        fusion.setProtocolFeeBps(75);
        vm.expectEmit(true, false, false, true, address(fusion));
        emit EswapOneInchFusionSettlement.FeeRecipientSet(recipient);
        fusion.setFeeRecipient(recipient);
        assertEq(fusion.protocolFeeBps(), 75);
        assertEq(fusion.feeRecipient(), recipient);
    }

    function test_UniswapX_RailFee_ChargedToSolverInMarginToken() public {
        address feeRecipient = makeAddr("uxFeeRecipient");
        ux.setProtocolFeeBps(50); // 0.5% of margin
        ux.setFeeRecipient(feeRecipient);

        uint256 margin = 2 ether;
        uint8 leverage = 5;
        uint256 borrow = margin * uint256(leverage - 1);
        uint256 fee = (margin * 50) / 10_000;

        EswapUniswapXSettlement.FillParams memory p = _uxParams(margin, leverage, 1);
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(traderPk, keccak256(abi.encodePacked("\x19\x01", ux.DOMAIN_SEPARATOR(), ux.hashFill(p))));
        p.signature = abi.encodePacked(r, s, v);

        uint256 traderBefore = token0.balanceOf(trader);
        uint256 solverBefore = token0.balanceOf(solver);
        uint256 feeBefore = token0.balanceOf(feeRecipient);

        vm.expectEmit(true, true, false, true, address(ux));
        emit EswapUniswapXSettlement.RailFeeCharged(solver, address(token0), fee);

        vm.prank(solver);
        ux.fill(p);

        assertEq(token0.balanceOf(feeRecipient) - feeBefore, fee, "UX rail fee forwarded");
        assertEq(traderBefore - token0.balanceOf(trader), margin, "trader funds margin only");
        assertEq(solverBefore - token0.balanceOf(solver), fee, "solver pays rail fee on top of escrow");
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 50 ether - borrow, "borrow drawn from solver escrow");

        uint256 pid = hook.latestPositionId(key.toId(), trader);
        (, address posTrader, uint256 collateral, uint256 posBorrow, uint8 posLev,,,,,) = hook.positions(pid);
        assertEq(posTrader, trader, "position credited to trader");
        assertGt(collateral, 0, "collateral minted");
        assertEq(posBorrow, borrow, "borrow recorded");
        assertEq(posLev, leverage, "leverage recorded");
    }

    function test_OneInchFusion_RailFee_ChargedToSolverInMarginToken() public {
        address feeRecipient = makeAddr("fusionFeeRecipient");
        fusion.setProtocolFeeBps(75);
        fusion.setFeeRecipient(feeRecipient);

        uint256 margin = 2 ether;
        uint8 leverage = 5;
        uint256 borrow = margin * uint256(leverage - 1);
        uint256 fee = (margin * 75) / 10_000;

        EswapOneInchFusionSettlement.FillParams memory p = _fusionParams(margin, leverage, 7);
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(traderPk, keccak256(abi.encodePacked("\x19\x01", fusion.DOMAIN_SEPARATOR(), fusion.hashFill(p))));
        p.signature = abi.encodePacked(r, s, v);

        uint256 traderBefore = token0.balanceOf(trader);
        uint256 solverBefore = token0.balanceOf(solver);
        uint256 feeBefore = token0.balanceOf(feeRecipient);

        vm.expectEmit(true, true, false, true, address(fusion));
        emit EswapOneInchFusionSettlement.RailFeeCharged(solver, address(token0), fee);

        vm.prank(solver);
        fusion.fill(p);

        assertEq(token0.balanceOf(feeRecipient) - feeBefore, fee, "Fusion rail fee forwarded");
        assertEq(traderBefore - token0.balanceOf(trader), margin, "trader funds margin only");
        assertEq(solverBefore - token0.balanceOf(solver), fee, "solver pays rail fee on top of escrow");
        assertEq(router.erc20BorrowEscrow(solver, address(token0)), 50 ether - borrow, "borrow drawn from solver escrow");

        uint256 pid = hook.latestPositionId(key.toId(), trader);
        (, address posTrader, uint256 collateral, uint256 posBorrow, uint8 posLev,,,,,) = hook.positions(pid);
        assertEq(posTrader, trader, "position credited to trader");
        assertGt(collateral, 0, "collateral minted");
        assertEq(posBorrow, borrow, "borrow recorded");
        assertEq(posLev, leverage, "leverage recorded");
    }

    function test_UniswapX_And_Fusion_DefaultZero_ChargesNothing() public {
        uint256 margin = 2 ether;
        uint256 traderBefore = token0.balanceOf(trader);
        uint256 solverBefore = token0.balanceOf(solver);

        EswapUniswapXSettlement.FillParams memory p = _uxParams(margin, 5, 11);
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(traderPk, keccak256(abi.encodePacked("\x19\x01", ux.DOMAIN_SEPARATOR(), ux.hashFill(p))));
        p.signature = abi.encodePacked(r, s, v);
        vm.prank(solver);
        ux.fill(p);

        EswapOneInchFusionSettlement.FillParams memory f = _fusionParams(margin, 5, 12);
        (v, r, s) = vm.sign(traderPk, keccak256(abi.encodePacked("\x19\x01", fusion.DOMAIN_SEPARATOR(), fusion.hashFill(f))));
        f.signature = abi.encodePacked(r, s, v);
        vm.prank(solver);
        fusion.fill(f);

        assertEq(traderBefore - token0.balanceOf(trader), margin * 2, "both margins funded, no fee");
        assertEq(solverBefore - token0.balanceOf(solver), 0, "solver pays no rail fee at 0 bps");
    }
}

/// @notice Native-ETH path for `EswapSettlement.fill`: the filler attaches
///         `notional + railFee`, the exact amount is enforced, and the fee is
///         forwarded to `feeRecipient` in ETH.
contract EswapV5NativeRailFeeTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    EswapSettlement public settlement;
    PoolKey public standardPoolKey;

    address public trader = address(0x7EA);
    address public filler = address(0xF111);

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

        // Native ETH is currency0 (address(0) < token1).
        key = PoolKey({
            currency0: Currency.wrap(address(0)),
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

        vm.deal(filler, 100 ether);
    }

    function _originData(uint256 margin, uint8 leverage) internal view returns (bytes memory) {
        return abi.encode(
            key, standardPoolKey, true, int256(margin), leverage, address(0),
            abi.encode(true, leverage, trader), uint256(0)
        );
    }

    function test_Native_RailFee_ExactMsgValue_ForwardedToRecipient() public {
        address feeRecipient = makeAddr("nativeFeeRecipient");
        settlement.setProtocolFeeBps(50); // 0.5% of margin
        settlement.setFeeRecipient(feeRecipient);

        uint256 margin = 1 ether;
        uint8 leverage = 5;
        uint256 borrow = margin * uint256(leverage - 1);
        uint256 notional = margin + borrow;
        uint256 fee = (margin * 50) / 10_000;
        bytes32 orderId = keccak256("native-fee-order");
        bytes memory data = _originData(margin, leverage);

        uint256 fillerBefore = filler.balance;
        vm.expectEmit(true, true, true, true, address(settlement));
        emit EswapSettlement.RailFeeCharged(orderId, filler, address(0), fee);

        vm.prank(filler);
        settlement.fill{value: notional + fee}(orderId, data, "");

        assertEq(feeRecipient.balance, fee, "native rail fee forwarded");
        assertEq(fillerBefore - filler.balance, notional + fee, "filler paid notional + fee");
        assertEq(address(settlement).balance, 0, "settlement retains no ETH");

        uint256 pid = hook.latestPositionId(key.toId(), trader);
        (, address posTrader, uint256 collateral, uint256 posBorrow, uint8 posLev,,,,,) = hook.positions(pid);
        assertEq(posTrader, trader, "position credited to recipient");
        assertGt(collateral, 0, "collateral minted");
        assertEq(posBorrow, borrow, "borrow recorded");
        assertEq(posLev, leverage, "leverage recorded");
    }

    function test_Native_RailFee_WrongMsgValue_Reverts() public {
        settlement.setProtocolFeeBps(50);
        uint256 margin = 1 ether;
        uint256 notional = margin * 5;
        uint256 fee = (margin * 50) / 10_000;
        bytes memory data = _originData(margin, 5);

        // Missing the rail fee.
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.InvalidNotional.selector);
        settlement.fill{value: notional}(keccak256("native-fee-short"), data, "");

        // Overpaying also reverts (exact-value accounting).
        vm.prank(filler);
        vm.expectRevert(EswapSettlement.InvalidNotional.selector);
        settlement.fill{value: notional + fee + 1}(keccak256("native-fee-over"), data, "");
    }

    function test_Native_RailFee_DefaultZero_ChargesNothing() public {
        uint256 margin = 1 ether;
        uint256 notional = margin * 5;
        uint256 fillerBefore = filler.balance;

        vm.prank(filler);
        settlement.fill{value: notional}(keccak256("native-fee-off"), _originData(margin, 5), "");

        assertEq(fillerBefore - filler.balance, notional, "only notional paid with fee off");
        uint256 pid = hook.latestPositionId(key.toId(), trader);
        (, address posTrader, uint256 collateral,,,,,,,) = hook.positions(pid);
        assertEq(posTrader, trader, "position credited to recipient");
        assertGt(collateral, 0, "collateral minted");
    }

    function test_Native_RailFee_RevertingRecipient_RevertsFill() public {
        EthRejecter rejecter = new EthRejecter();
        settlement.setProtocolFeeBps(50);
        settlement.setFeeRecipient(address(rejecter));
        uint256 margin = 1 ether;
        uint256 notional = margin * 5;
        uint256 fee = (margin * 50) / 10_000;

        vm.prank(filler);
        vm.expectRevert(EswapSettlement.FeeTransferFailed.selector);
        settlement.fill{value: notional + fee}(keccak256("native-fee-reject"), _originData(margin, 5), "");
    }
}
