// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {EswapMarginHook, IPriceFeed} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {EswapRouterExt} from "../EswapRouterExt.sol";
import {IPriceFeedForTrigger} from "../EswapRouterExt.sol";
import {PoolManagerRealTokenMock} from "./mocks/PoolManagerMock.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

contract ERC20MockJIT is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {
        _mint(msg.sender, 1_000_000 ether);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract PriceFeedMockJIT is IPriceFeed {
    function getAmountInUsd(address, uint256 amount) external pure override returns (uint256) {
        return amount;
    }

    function getTwapPrice(address) external pure override returns (uint256) {
        return 1e18;
    }
}

contract EswapJITSpotTest is Test {
    using PoolIdLibrary for PoolKey;

    EswapMarginHook public hook;
    PoolManagerRealTokenMock public manager;
    EswapRouter public router;
    EswapRouterExt public ext;
    ERC20MockJIT public token0;
    ERC20MockJIT public token1;
    PoolKey public key;

    address swapper = address(0xAAAA);
    uint256 solverPk = 0xB0B;
    address solver;

    function _signJIT(EswapRouterExt.JITSpotParams memory params) internal view returns (bytes memory sig) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", ext.DOMAIN_SEPARATOR(), ext.hashJITSpotConsent(params)));
        (uint8 v, bytes32 r, bytes32 ss) = vm.sign(solverPk, digest);
        sig = abi.encodePacked(r, ss, v);
    }

    function setUp() public {
        solver = vm.addr(solverPk);
        // Fork-robustness: under `forge test --fork-url ...` the derived solver
        // address can already carry a proxy on the live chain, which would absorb
        // the native solver leg instead of crediting an EOA (and break the
        // `solver.balance == amountIn` assertions). Pin a code-free, zero-balance
        // account so the native-leg accounting is deterministic in both modes.
        vm.etch(solver, "");
        vm.deal(solver, 0);
        vm.deal(swapper, 0);
        manager = new PoolManagerRealTokenMock();
        PriceFeedMockJIT priceFeed = new PriceFeedMockJIT();

        token0 = new ERC20MockJIT("Token 0", "TK0");
        token1 = new ERC20MockJIT("Token 1", "TK1");

        // Deploy hook at a valid hook address
        address hookAddress = address(uint160((1 << 159) | (1 << 158) | (1 << 153) | (1 << 152) | (1 << 148)));
        (address _hookLogic, address _hookLogic2) = EswapHookDeployLib.deployLogic(address(manager), address(priceFeed));
        deployCodeTo("EswapMarginHook.sol:EswapMarginHook", abi.encode(manager, priceFeed, _hookLogic, _hookLogic2, address(this)), hookAddress);
        hook = EswapMarginHook(payable(hookAddress));

        key = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });

        router = new EswapRouter(manager);
        router.setTrustedHook(address(hook));
        ext = new EswapRouterExt(manager, address(router));
        router.setRouterExt(address(ext));
        hook.setRouterAndMinCollateralUsd(address(router), 0);
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        ext.setJitApprovedSwapper(swapper, true);
        ext.setTriggerPriceFeed(IPriceFeedForTrigger(address(priceFeed)));
        // [AUDIT HIGH-1] JIT counterparties must be whitelisted protocol solvers.
        router.setSolverWhitelist(solver, true);

        // Fund swapper with token0 (input)
        token0.mint(swapper, 1000 ether);

        // Fund solver with token1 (output) AND fund the manager with token1 for take()
        token1.mint(solver, 1000 ether);
        token1.mint(address(manager), 1000 ether); // Manager needs to pay take()

        // Approvals for the JIT callback, which runs in the EXT's context:
        // the swapper pays the input leg and the solver the output leg via
        // transferFrom called by the ext contract.
        vm.prank(swapper);
        token0.approve(address(ext), type(uint256).max);

        vm.prank(solver);
        token1.approve(address(ext), type(uint256).max);
    }

    function test_JITSpotExecution_BypassesAMM() public {
        uint256 amountIn = 100 ether;
        uint256 amountOut = 100 ether;

        uint256 swapperTok0Before = token0.balanceOf(swapper);
        uint256 swapperTok1Before = token1.balanceOf(swapper);
        uint256 solverTok0Before = token0.balanceOf(solver);
        uint256 solverTok1Before = token1.balanceOf(solver);

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(amountIn),
            solver: solver,
            solverOutput: amountOut,
            minSolverOutput: 0, // No min in test
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: uint256(keccak256(abi.encodePacked(address(this), block.number))) % 100000 + 1
        });

        // NOTE: `_signJIT` performs external view calls, so the signature must be
        // built BEFORE `vm.prank` (a one-shot prank is consumed by the first call).
        bytes memory sig = _signJIT(params);
        vm.prank(swapper);
        ext.executeJITSpotSwap(params, sig);
        uint256 swapperTok0After = token0.balanceOf(swapper);
        uint256 swapperTok1After = token1.balanceOf(swapper);
        uint256 solverTok0After = token0.balanceOf(solver);
        uint256 solverTok1After = token1.balanceOf(solver);

        // Swapper paid amountIn token0 and received amountOut token1
        assertEq(swapperTok0Before - swapperTok0After, amountIn, "Swapper should lose input");
        assertEq(swapperTok1After - swapperTok1Before, amountOut, "Swapper should gain output");

        // Solver paid amountOut token1 and received amountIn token0
        assertEq(solverTok1Before - solverTok1After, amountOut, "Solver should lose output");
        assertEq(solverTok0After - solverTok0Before, amountIn, "Solver should gain input");
    }

    function test_JITSpot_OnlyCalledBySwapper() public {
        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(100 ether),
            solver: solver,
            solverOutput: 100 ether,
            minSolverOutput: 0, // No min in test
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: uint256(keccak256(abi.encodePacked(address(this), block.number))) % 100000 + 1
        });

        // [AUDIT HIGH-1] A non-swapper (here the solver) must NOT be able to
        // initiate a JIT that pulls the swapper's funds.
        bytes memory sig = _signJIT(params); // build sig before the one-shot prank
        vm.prank(solver);
        vm.expectRevert("Only swapper can execute JIT");
        ext.executeJITSpotSwap(params, sig);
    }

    // ─── [AUDIT HIGH-2] Trustless fill-price floor ───────────────────────────

    function test_JITSpot_RejectsFillBelowOracleFloor() public {
        // PriceFeedMockJIT prices 1:1, so 100 token0 in == 100 token1 out is fair.
        // With 0 leniency the floor is exactly the 1:1 rate, so a 99-out fill
        // (i.e. the swapper underpaying the whitelisted solver) must revert.
        ext.setTriggerPriceFeed(IPriceFeedForTrigger(address(new PriceFeedMockJIT())));
        ext.setJitOracleFloorLeniencyBps(1); // non-zero => floor enabled

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(100 ether),
            solver: solver,
            solverOutput: 90 ether,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        // Build the signature before `vm.expectRevert`/`vm.prank`: `_signJIT` makes
        // external view calls that would consume the one-shot cheat.
        bytes memory sig = _signJIT(params);
        vm.prank(swapper);
        vm.expectRevert();
        ext.executeJITSpotSwap(params, sig);
    }

    function test_JITSpot_AcceptsFillAtOrAboveOracleFloor() public {
        ext.setTriggerPriceFeed(IPriceFeedForTrigger(address(new PriceFeedMockJIT())));
        ext.setJitOracleFloorLeniencyBps(1);

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(100 ether),
            solver: solver,
            solverOutput: 100 ether, // fair fill at 1:1 oracle price
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params); // before the one-shot prank
        vm.prank(swapper);
        ext.executeJITSpotSwap(params, sig);
    }

    function test_JITSpot_FloorArmedByDefault() public {
        assertEq(ext.jitOracleFloorLeniencyBps(), 200);

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: key,
            zeroForOne: true,
            amountSpecified: -int256(100 ether),
            solver: solver,
            solverOutput: 90 ether,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params); // before the one-shot prank
        vm.prank(swapper);
        vm.expectRevert();
        ext.executeJITSpotSwap(params, sig);
    }

    function test_SetJitOracleFloorLeniencyBps_RejectsAbove1000() public {
        vm.expectRevert(EswapRouterExt.BpsTooHigh.selector);
        ext.setJitOracleFloorLeniencyBps(1001);
    }

    // ─── [AUDIT HIGH-1] Native-input JIT leg ─────────────────────────────────

    function test_JITSpot_NativeInput_SettlesViaMsgValue() public {
        // Pool with native currency0 (ETH) and ERC20 currency1: the swapper pays
        // ETH, the solver pays token1 via transferFrom. This is the leg that was
        // previously an unconditional revert on IERC20(address(0)).
        PoolKey memory nativeKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(nativeKey.toId(), true);

        uint256 amountIn = 3 ether;
        uint256 amountOut = 3 ether;

        vm.deal(swapper, 10 ether);
        uint256 swapperEthBefore = swapper.balance;
        uint256 solverTok1Before = token1.balanceOf(solver);
        uint256 extEthBefore = address(ext).balance;

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: nativeKey,
            zeroForOne: true,
            amountSpecified: -int256(amountIn),
            solver: solver,
            solverOutput: amountOut,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params); // before the one-shot prank
        vm.prank(swapper);
        ext.executeJITSpotSwap{value: amountIn}(params, sig);

        // Swapper paid exactly the input in ETH (no stray value kept by the Ext)
        assertEq(swapper.balance, swapperEthBefore - amountIn, "swapper should pay input ETH");
        // Solver received the input ETH and paid the ERC20 output leg
        assertEq(solver.balance, amountIn, "solver should receive the input ETH");
        assertEq(token1.balanceOf(solver), solverTok1Before - amountOut, "solver should pay output");
        // The Ext must not custody ETH
        assertEq(address(ext).balance, extEthBefore, "ext must not retain ETH");
    }

    function test_JITSpot_NativeInput_RefundsSurplus() public {
        PoolKey memory nativeKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(nativeKey.toId(), true);

        uint256 amountIn = 1 ether;
        uint256 amountOut = 1 ether;
        uint256 sent = 2 ether; // deliberately over-sent

        vm.deal(swapper, 10 ether);
        uint256 before = swapper.balance;

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: nativeKey,
            zeroForOne: true,
            amountSpecified: -int256(amountIn),
            solver: solver,
            solverOutput: amountOut,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params); // before the one-shot prank
        vm.prank(swapper);
        ext.executeJITSpotSwap{value: sent}(params, sig);

        // Only the input amount should be net-paid; the surplus comes back.
        assertEq(swapper.balance, before - amountIn, "surplus should be refunded");
    }

    function test_JITSpot_NativeOutput_RevertsExplicitly() public {
        // Native on the OUTPUT side cannot settle: the solver would need to
        // supply ETH. Must fail with the named error, not an opaque ERC20 call.
        PoolKey memory nativeKey = PoolKey({
            currency0: Currency.wrap(address(token1)),
            currency1: Currency.wrap(address(0)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(nativeKey.toId(), true);

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: nativeKey,
            zeroForOne: true, // input token1, output native
            amountSpecified: -int256(1 ether),
            solver: solver,
            solverOutput: 1 ether,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        bytes memory sig = _signJIT(params); // before the one-shot prank
        vm.prank(swapper);
        vm.expectRevert(EswapRouterExt.JitNativeCurrencyUnsupported.selector);
        ext.executeJITSpotSwap(params, sig);
    }

    function test_JITSpot_NativeInput_InsufficientValueReverts() public {
        PoolKey memory nativeKey = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(hook)
        });
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(nativeKey.toId(), true);

        EswapRouterExt.JITSpotParams memory params = EswapRouterExt.JITSpotParams({
            key: nativeKey,
            zeroForOne: true,
            amountSpecified: -int256(5 ether),
            solver: solver,
            solverOutput: 5 ether,
            minSolverOutput: 0,
            swapper: swapper,
            deadline: block.timestamp + 600,
            nonce: 1
        });

        vm.deal(swapper, 10 ether);
        bytes memory sig = _signJIT(params); // before the one-shot prank
        vm.prank(swapper);
        vm.expectRevert(EswapRouterExt.NativeInsufficient.selector);
        ext.executeJITSpotSwap{value: 1 ether}(params, sig);
    }
}
