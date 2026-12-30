// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {V5LegacyCompat} from "./V5LegacyCompat.sol";

import {BaseV4Test, ERC20Mock, PriceFeedMock} from "./BaseV4Test.t.sol";
import {PoolManagerCallbackMock} from "./mocks/PoolManagerMock.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapMarginHookLogic} from "../EswapMarginHookLogic.sol";
import {EswapRouter} from "../EswapRouter.sol";
import {EswapSolverVault} from "../EswapSolverVault.sol";
import {EswapSolverVaultFactory} from "../EswapSolverVaultFactory.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolIdLibrary} from "../types/PoolId.sol";
import {Currency} from "../types/Currency.sol";
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {BalanceDeltaLibrary} from "../types/BalanceDelta.sol";
import {EswapHookDeployLib} from "./EswapHookDeployLib.sol";

contract FakeVault {
    address public immutable ASSET;
    bool public immutable SEND_ON_BORROW;
    mapping(uint256 => uint256) public positionPrincipal;
    constructor(address asset_, bool sendOnBorrow_) { ASSET = asset_; SEND_ON_BORROW = sendOnBorrow_; }
    function asset() external view returns (address) { return ASSET; }
    function isBorrower(address) external pure returns (bool) { return true; }
    function borrow(uint256 positionId, uint256 assets, address to) external {
        positionPrincipal[positionId] += assets;
        if (SEND_ON_BORROW) ERC20Mock(ASSET).transfer(to, assets);
    }
    function attributeRepayment(uint256, uint256) external {}
    function attributeProfit(uint256, uint256) external {}
}

contract EswapV5SecurityRegressionTest is BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EswapRouter public router;
    address public solver = address(0x2BB);
    address public trader = address(0x7EA);

    PoolKey public standardPoolKey;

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
        standardPoolKey = PoolKey({
            currency0: Currency.wrap(address(token0)),
            currency1: Currency.wrap(address(token1)),
            fee: 3000,
            tickSpacing: 60,
            hooks: address(0)
        });

        hook.setRouterAndMinCollateralUsd(address(router), 0);
        EswapMarginHookLogic(payable(address(hook))).setAuthorizedPool(key.toId(), true);
        EswapMarginHookLogic(payable(address(hook))).setStandardPoolKey(key.toId(), standardPoolKey);
        manager.setSlot0(key.toId(), 79228162514264337593543950336, 0);
        token0.mint(trader, 1000 ether);
        token1.mint(trader, 1000 ether);
        vm.prank(trader);
        token0.approve(address(router), type(uint256).max);
        vm.prank(trader);
        token1.approve(address(router), type(uint256).max);
    }

    function _params(address _solver) internal view returns (EswapRouter.SwapParams memory p) {
        bytes memory hookData = abi.encode(true, uint8(2), trader);
        p = EswapRouter.SwapParams({
            key: key,
            standardPoolKey: standardPoolKey,
            zeroForOne: true,
            amountSpecified: -int256(10 ether),
            leverage: 2,
            solver: _solver,
            hookData: hookData,
            deadline: block.timestamp + 1000,
            minAmountOut: 0
        });
    }

    function test_RT02_UnregisteredFakeVault_CannotBypassSolverAuth() public {
        FakeVault fake = new FakeVault(address(token0), true);
        token0.mint(address(fake), 100 ether);
        // NOT registered as solver. Old behavior treated it as vault credit.
        vm.prank(trader);
        vm.expectRevert(EswapRouter.SolverNotAuthorized.selector);
        router.swapMultiPoolFor(_params(address(fake)), trader);
    }

    function test_RT02_RegisteredFakeVault_MustActuallyFundBorrow() public {
        FakeVault fake = new FakeVault(address(token0), false); // lies: does not transfer funds
        token0.mint(address(fake), 100 ether);
        router.setSolverWhitelist(address(fake), true);
        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(EswapRouter.VaultBorrowMismatch.selector, 10 ether, 0));
        router.swapMultiPoolFor(_params(address(fake)), trader);
    }

    function test_RT01_VaultRepaymentDoesNotInferProfitFromExcessDelta() public {
        // Real vault as solver.
        EswapSolverVaultFactory factory = new EswapSolverVaultFactory(address(this));
        address v = factory.createVault(address(token0), "Eswap Solver USDC", "esvUSDC");
        EswapSolverVault vault = EswapSolverVault(v);
        vault.setBorrower(address(router), true);
        vault.setReporter(address(router), true);
        vault.setTreasury(makeAddr("treasury"));
        vault.setProfitShareBps(1000);
        router.setSolverWhitelist(address(vault), true);
        token0.mint(address(this), 1000 ether);
        token0.approve(address(vault), type(uint256).max);
        vault.deposit(200 ether, address(this));

        // Open 2x short: margin 10 token0, borrow 10 token0 from vault.
        vm.prank(trader);
        router.swapMultiPoolFor(_params(address(vault)), trader);
        uint256 pid = hook.latestPositionId(key.toId(), trader);
        assertEq(vault.positionPrincipal(pid), 10 ether, "principal recorded");

        // Fund hook for mock-settlement payouts (mock take() is claim-only).
        token0.mint(address(hook), 100 ether);
        token1.mint(address(hook), 100 ether);
        // Donation present before close snapshot: snapshot includes it, so delta is repayment-only.
        token0.mint(address(vault), 5 ether);
        uint256 treasuryBefore = token0.balanceOf(vault.treasury());

        // Close position. Hook pays solver (vault) principal; router attributes repayment only.
        manager.setNextSwapDelta(30 ether, -20 ether); // close unwind delta
        vm.prank(trader);
        V5LegacyCompat.routerClosePosition(address(router), address(hook), key, trader, address(vault), 0);

        // Principal repaid, but donation/excess must NOT be auto-attributed as profit share.
        assertEq(vault.positionPrincipal(pid), 0, "principal repaid");
        assertEq(token0.balanceOf(vault.treasury()), treasuryBefore, "no treasury skim from delta inference");
        // The donated tokens remain in vault cash (LP-owned), not transferred to treasury.
        assertGe(token0.balanceOf(address(vault)), 5 ether, "donation remains in vault");
    }
}
