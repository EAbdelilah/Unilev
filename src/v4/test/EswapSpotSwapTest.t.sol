// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test, PriceFeedMock, ERC20Mock} from "./BaseV4Test.t.sol";
import {PoolManagerRealTokenMock} from "./mocks/PoolManagerMock.sol";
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
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @dev PoolManager test double extending the callback/token-moving mock with
///      hook beforeSwap/afterSwap dispatch so plain-mode hookData is exercised.
contract SpotTestManager is PoolManagerRealTokenMock {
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
        uint256 absIn = uint256(int256(params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified));
        int128 output = int128(uint128((absIn * 96) / 100));
        int128 input = -int128(uint128(absIn));
        delta = params.zeroForOne
            ? BalanceDeltaLibrary.toBalanceDelta(input, output)
            : BalanceDeltaLibrary.toBalanceDelta(output, input);
        if (key.hooks != address(0)) {
            IHooks(key.hooks).afterSwap(msg.sender, key, params, delta, hookData);
        }
    }
}

contract ERC1271WalletMock is IERC1271 {
    address public immutable signer;

    constructor(address _signer) {
        signer = _signer;
    }

    function isValidSignature(bytes32 hash, bytes memory signature) external view override returns (bytes4) {
        if (ECDSA.recover(hash, signature) == signer) return IERC1271.isValidSignature.selector;
        return 0xffffffff;
    }
}

/// @dev Minimal fee-on-transfer ERC20 to exercise the router's FoT guard.
contract FeeOnTransferERC20Mock is ERC20Mock {
    constructor() ERC20Mock("Fee Token", "FOT") {}

    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && to != address(0)) {
            super._update(from, to, amount - (amount / 100));
        } else {
            super._update(from, to, amount);
        }
    }
}

/// @notice Adversarial and functional coverage for 1x spot swaps and signed
///         solver/executor/agent spot intents.
contract EswapSpotSwapTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    uint256 internal constant PK = 0xA11CE;
    address internal constant EXECUTOR = address(0xBEEF);
    address internal constant TREASURY = address(0xD00E);
    address internal constant RECIPIENT = address(0xF00D);

    EswapRouter public router;
    EswapRouterExt public ext;
    SpotTestManager public spotManager;
    PoolKey public standardKey;
    address public signer;

    function setUp() public override {
        spotManager = new SpotTestManager();
        priceFeed = new PriceFeedMock();
        token0 = new ERC20Mock("Token 0", "TK0");
        token1 = new ERC20Mock("Token 1", "TK1");
        signer = vm.addr(PK);

        address hookAddress = address(uint160((1 << 159) | (1 << 158) | (1 << 153) | (1 << 152) | (1 << 148)));
        (address _hookLogic, address _hookLogic2) =
            EswapHookDeployLib.deployLogic(address(spotManager), address(priceFeed));
        deployCodeTo(
            "EswapMarginHook.sol:EswapMarginHook",
            abi.encode(spotManager, priceFeed, _hookLogic, _hookLogic2, address(this)),
            hookAddress
        );
        hook = EswapMarginHook(payable(hookAddress));

        router = new EswapRouter(spotManager);
        ext = new EswapRouterExt(spotManager, address(router));
        router.setRouterExt(address(ext));
        router.setTrustedHook(address(hook));
        router.setExecutorWhitelist(EXECUTOR, true);
        hook.setRouterAndMinCollateralUsd(address(router), 0);

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        standardKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        PoolKey memory nativeKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(nativeKey.toId(), true);
        EswapMarginHookLogic(payable(address(hook))).setStandardPoolKey(key.toId(), standardKey);
        spotManager.setSlot0(key.toId(), 1 << 96, 0);
        spotManager.setSlot0(standardKey.toId(), 1 << 96, 0);

        ext.setSpotSwapFee(5, TREASURY);
        vm.deal(address(this), 1_000 ether);
        vm.deal(signer, 1_000 ether);
        vm.deal(EXECUTOR, 100 ether);
        token1.mint(address(spotManager), 10_000 ether);
        token0.mint(address(spotManager), 10_000 ether);
        token0.mint(signer, 1_000 ether);
        token1.mint(signer, 1_000 ether);
    }

    function _params(uint256 amountIn, uint256 minOut, address recipient, uint256 deadline)
        internal
        view
        returns (EswapRouterExt.SpotSwapParams memory)
    {
        return EswapRouterExt.SpotSwapParams({
            key: key,
            zeroForOne: true,
            amountIn: amountIn,
            minAmountOut: minOut,
            recipient: recipient,
            deadline: deadline
        });
    }

    function _intent(uint256 amountIn, uint256 minOut, address payer, address recipient, uint256 nonce)
        internal
        view
        returns (EswapRouterExt.SpotIntent memory)
    {
        return EswapRouterExt.SpotIntent({
            key: key,
            zeroForOne: true,
            amountIn: amountIn,
            minAmountOut: minOut,
            payer: payer,
            recipient: recipient,
            deadline: block.timestamp + 1 hours,
            nonce: nonce
        });
    }

    function _signIntent(EswapRouterExt.SpotIntent memory i) internal view returns (bytes memory) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", ext.DOMAIN_SEPARATOR(), ext.hashSpotIntent(i)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, digest);
        return abi.encodePacked(r, s, v);
    }

    function test_SpotSwap_ERC20_ChargesFeeAndUsesPlainHookData() public {
        uint256 amountIn = 100 ether;
        uint256 fee = 0.05 ether; // 5 bps
        uint256 swapAmount = amountIn - fee;
        uint256 expectedOut = (swapAmount * 96) / 100;
        vm.startPrank(signer);
        token0.approve(address(ext), amountIn);
        uint256 out = ext.spotSwapExactInput(_params(amountIn, expectedOut, RECIPIENT, block.timestamp + 1 hours));
        vm.stopPrank();

        assertEq(out, expectedOut);
        assertEq(token0.balanceOf(TREASURY), fee, "5 bps fee to treasury");
        assertEq(token1.balanceOf(RECIPIENT), expectedOut, "output to recipient");
        assertEq(token0.balanceOf(address(ext)), 0, "no input stranded in ext");
        (,, , bytes memory seenHookData) = spotManager.swapCalls(0);
        assertEq(seenHookData, abi.encode(false, uint8(2)), "ext-only plain AMM hookData mode");
        // No margin/debt/position accounting.
        (, , uint256 borrowed, , , , , , ) = hook.positions(key.toId(), signer);
        assertEq(borrowed, 0);
        assertEq(hook.totalCollateral(Currency.wrap(address(token0))), 0);
        assertEq(hook.totalBorrowedByToken(Currency.wrap(address(token0))), 0);
    }

    function test_SpotSwap_QuoteMatchesStandardPoolPrice() public {
        uint256 amountIn = 100 ether;
        (uint256 estimated, uint256 fee) = ext.quoteSpotExactInput(standardKey, true, amountIn);
        assertEq(fee, 0.05 ether);
        // slot0=1<<96 => 1:1 price, minus router's 1% quote discount.
        assertEq(estimated, ((amountIn - fee) * 99) / 100);
    }

    function test_SpotSwap_RejectsZeroAmount() public {
        vm.expectRevert(EswapRouterExt.SpotZeroAmount.selector);
        ext.spotSwapExactInput(_params(0, 0, RECIPIENT, block.timestamp + 1 hours));
    }

    function test_SpotSwap_RejectsExpiredDeadline() public {
        vm.expectRevert(EswapRouterExt.DeadlineExpired.selector);
        ext.spotSwapExactInput(_params(1 ether, 0, RECIPIENT, block.timestamp - 1));
    }

    function test_SpotSwap_RejectsUntrustedHook() public {
        EswapRouterExt.SpotSwapParams memory p = _params(1 ether, 0, RECIPIENT, block.timestamp + 1 hours);
        p.key.hooks = address(0x1234);
        vm.expectRevert(EswapRouterExt.HookMismatch.selector);
        ext.spotSwapExactInput(p);
    }

    function test_SpotSwap_RejectsSlippage() public {
        vm.prank(signer);
        token0.approve(address(ext), 100 ether);
        vm.prank(signer);
        vm.expectRevert(EswapRouterExt.SpotSlippage.selector);
        ext.spotSwapExactInput(_params(100 ether, 99 ether, RECIPIENT, block.timestamp + 1 hours));
    }

    function test_SpotSwap_RejectsPausedHook() public {
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);
        vm.prank(signer);
        token0.approve(address(ext), 100 ether);
        vm.prank(signer);
        vm.expectRevert(EswapMarginHook.EmergencyPaused.selector);
        ext.spotSwapExactInput(_params(100 ether, 0, RECIPIENT, block.timestamp + 1 hours));
    }

    function test_SpotSwap_NativeInput_RefundsExcessAndPaysTreasury() public {
        Currency native = Currency.wrap(address(0));
        PoolKey memory nativeKey = PoolKey({
            currency0: native,
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        uint256 amountIn = 10 ether;
        uint256 fee = 0.005 ether;
        uint256 expectedOut = ((amountIn - fee) * 96) / 100;

        uint256 treasuryBefore = TREASURY.balance;
        uint256 recipientBefore = token1.balanceOf(RECIPIENT);
        uint256 payerBefore = signer.balance;
        vm.prank(signer);
        uint256 out = ext.spotSwapExactInput{value: amountIn + 2 ether}(
            EswapRouterExt.SpotSwapParams({
                key: nativeKey,
                zeroForOne: true,
                amountIn: amountIn,
                minAmountOut: expectedOut,
                recipient: RECIPIENT,
                deadline: block.timestamp + 1 hours
            })
        );
        assertEq(out, expectedOut);
        assertEq(TREASURY.balance - treasuryBefore, fee, "native fee to treasury");
        assertEq(token1.balanceOf(RECIPIENT) - recipientBefore, expectedOut, "output to recipient");
        assertEq(payerBefore - signer.balance, amountIn, "excess ETH refunded to payer");
        assertEq(address(ext).balance, 0, "no ETH stranded in ext");
    }

    function test_SpotSwap_NativeInput_InsufficientMsgValueReverts() public {
        Currency native = Currency.wrap(address(0));
        PoolKey memory nativeKey = PoolKey({
            currency0: native,
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        vm.prank(signer);
        vm.expectRevert(EswapRouterExt.NativeInsufficient.selector);
        ext.spotSwapExactInput{value: 1 ether}(
            EswapRouterExt.SpotSwapParams({
                key: nativeKey,
                zeroForOne: true,
                amountIn: 10 ether,
                minAmountOut: 0,
                recipient: RECIPIENT,
                deadline: block.timestamp + 1 hours
            })
        );
    }

    function test_SpotSwap_ERC20_RefundsAccidentalMsgValue() public {
        uint256 payerBefore = signer.balance;
        vm.prank(signer);
        token0.approve(address(ext), 100 ether);
        vm.prank(signer);
        ext.spotSwapExactInput{value: 0.5 ether}(_params(100 ether, 0, RECIPIENT, block.timestamp + 1 hours));
        assertEq(signer.balance, payerBefore, "accidental msg.value returned");
        assertEq(address(ext).balance, 0);
    }

    function test_SpotSwap_FeeConfig_OnlyOwnerAndCapped() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, signer));
        vm.prank(signer);
        ext.setSpotSwapFee(10, TREASURY);

        vm.expectRevert(EswapRouterExt.BpsTooHigh.selector);
        ext.setSpotSwapFee(101, TREASURY);

        vm.expectRevert(EswapRouterExt.SpotZeroTreasury.selector);
        ext.setSpotSwapFee(5, address(0));

        ext.setSpotSwapFee(0, address(0));
        assertEq(ext.spotSwapFeeBps(), 0);
    }

    function test_FillSpotIntent_ECDSA_ExecutorPaidByPayer() public {
        EswapRouterExt.SpotIntent memory i = _intent(100 ether, 0, signer, RECIPIENT, 7);
        bytes memory sig = _signIntent(i);
        vm.prank(signer);
        token0.approve(address(ext), i.amountIn);

        vm.prank(EXECUTOR);
        uint256 out = ext.fillSpotIntent(i, sig);
        assertEq(out, ((i.amountIn - 0.05 ether) * 96) / 100);
        assertEq(token0.balanceOf(TREASURY), 0.05 ether);
        assertEq(token1.balanceOf(RECIPIENT), out);
        assertTrue(ext.usedSpotIntentNonce(signer, 7));
    }

    function test_FillSpotIntent_UnauthorizedExecutorReverts() public {
        EswapRouterExt.SpotIntent memory i = _intent(100 ether, 0, signer, RECIPIENT, 8);
        bytes memory sig = _signIntent(i);
        vm.expectRevert(EswapRouterExt.NotOwner.selector);
        vm.prank(address(0xCAFE));
        ext.fillSpotIntent(i, sig);
    }

    function test_FillSpotIntent_NonceReplayReverts() public {
        EswapRouterExt.SpotIntent memory i = _intent(100 ether, 0, signer, RECIPIENT, 9);
        bytes memory sig = _signIntent(i);
        vm.prank(signer);
        token0.approve(address(ext), 200 ether);
        vm.prank(EXECUTOR);
        ext.fillSpotIntent(i, sig);
        vm.prank(EXECUTOR);
        vm.expectRevert(EswapRouterExt.JITNonceUsed.selector);
        ext.fillSpotIntent(i, sig);
    }

    function test_FillSpotIntent_WrongSignatureReverts() public {
        EswapRouterExt.SpotIntent memory i = _intent(100 ether, 0, signer, RECIPIENT, 10);
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", ext.DOMAIN_SEPARATOR(), ext.hashSpotIntent(i)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xB0B, digest);
        vm.prank(EXECUTOR);
        vm.expectRevert(EswapRouterExt.InvalidJITSolverSignature.selector);
        ext.fillSpotIntent(i, abi.encodePacked(r, s, v));
    }

    function test_FillSpotIntent_ERC1271ContractWallet() public {
        ERC1271WalletMock wallet = new ERC1271WalletMock(signer);
        EswapRouterExt.SpotIntent memory i = _intent(100 ether, 0, address(wallet), RECIPIENT, 11);
        bytes memory sig = _signIntent(i);
        token0.mint(address(wallet), 200 ether);
        vm.prank(address(wallet));
        token0.approve(address(ext), 100 ether);
        vm.prank(EXECUTOR);
        uint256 out = ext.fillSpotIntent(i, sig);
        assertEq(out, ((i.amountIn - 0.05 ether) * 96) / 100);
    }

    function test_FillSpotIntent_NativeInput_RejectsDelegatedFiller() public {
        Currency native = Currency.wrap(address(0));
        PoolKey memory nativeKey = PoolKey({
            currency0: native,
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        EswapRouterExt.SpotIntent memory i = EswapRouterExt.SpotIntent({
            key: nativeKey,
            zeroForOne: true,
            amountIn: 10 ether,
            minAmountOut: 0,
            payer: signer,
            recipient: RECIPIENT,
            deadline: block.timestamp + 1 hours,
            nonce: 12
        });
        bytes memory sig = _signIntent(i);
        vm.expectRevert(EswapRouterExt.SpotNativeIntentDelegationUnsupported.selector);
        vm.prank(EXECUTOR);
        ext.fillSpotIntent{value: 10 ether}(i, sig);
    }

    function test_FillSpotIntent_NativeInput_AllowsSelfPayer() public {
        Currency native = Currency.wrap(address(0));
        PoolKey memory nativeKey = PoolKey({
            currency0: native,
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        EswapRouterExt.SpotIntent memory i = EswapRouterExt.SpotIntent({
            key: nativeKey,
            zeroForOne: true,
            amountIn: 10 ether,
            minAmountOut: 0,
            payer: signer,
            recipient: RECIPIENT,
            deadline: block.timestamp + 1 hours,
            nonce: 13
        });
        bytes memory sig = _signIntent(i);
        vm.prank(signer);
        uint256 out = ext.fillSpotIntent{value: 10 ether}(i, sig);
        assertEq(out, ((10 ether - 0.005 ether) * 96) / 100);
    }

    function test_SpotSwap_RejectsFeeOnTransferInput() public {
        FeeOnTransferERC20Mock fot = new FeeOnTransferERC20Mock();
        fot.mint(signer, 200 ether);
        PoolKey memory fotKey = PoolKey({
            currency0: Currency.wrap(address(fot)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        spotManager.setSlot0(fotKey.toId(), 1 << 96, 0);
        vm.prank(signer);
        fot.approve(address(ext), 100 ether);
        vm.prank(signer);
        vm.expectRevert(EswapRouterExt.SpotFoTUnsupported.selector);
        ext.spotSwapExactInput(
            EswapRouterExt.SpotSwapParams({
                key: fotKey,
                zeroForOne: true,
                amountIn: 100 ether,
                minAmountOut: 0,
                recipient: RECIPIENT,
                deadline: block.timestamp + 1 hours
            })
        );
    }
}
