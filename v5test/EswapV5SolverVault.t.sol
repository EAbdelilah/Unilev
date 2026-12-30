// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {EswapSolverVault} from "../src/v4/EswapSolverVault.sol";
import {EswapSolverVaultFactory} from "../src/v4/EswapSolverVaultFactory.sol";

contract MintableERC20 is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract EswapV5SolverVaultTest is Test {
    MintableERC20 asset;
    EswapSolverVault vault;
    EswapSolverVaultFactory factory;
    address owner = address(this);
    address borrower = address(0xB012);
    address reporter = address(0xB013);
    address lp = address(0xA11CE);
    address receiver = address(0xBEEF);

    function setUp() public {
        asset = new MintableERC20();
        factory = new EswapSolverVaultFactory(owner);
        address v = factory.createVault(address(asset), "Eswap Solver USDC", "esvUSDC");
        vault = EswapSolverVault(v);
        vault.setBorrower(borrower, true);
        vault.setReporter(reporter, true);

        asset.mint(lp, 1_000_000e18);
        vm.startPrank(lp);
        asset.approve(address(vault), type(uint256).max);
        vault.deposit(1_000_000e18, lp);
        vm.stopPrank();
    }

    function test_factory_one_vault_per_asset() public {
        assertEq(factory.vaultForAsset(address(asset)), address(vault));
        vm.expectRevert();
        factory.createVault(address(asset), "x", "x");
    }

    function test_borrow_repay_updates_receivable_and_nav() public {
        uint256 assetsBefore = vault.totalAssets();
        vm.prank(borrower);
        vault.borrow(1, 200_000e18, borrower);
        assertEq(asset.balanceOf(borrower), 200_000e18);
        assertEq(vault.positionPrincipal(1), 200_000e18);
        assertEq(vault.totalPrincipalReceivable(), 200_000e18);
        assertEq(vault.totalAssets(), assetsBefore); // cash down, receivable up

        vm.startPrank(borrower);
        asset.approve(address(vault), 50_000e18);
        vault.repay(1, 50_000e18);
        vm.stopPrank();
        assertEq(vault.positionPrincipal(1), 150_000e18);
        assertEq(vault.totalPrincipalReceivable(), 150_000e18);
        assertEq(vault.totalAssets(), assetsBefore - 50_000e18 + 50_000e18);
    }

    function test_realized_shortfall_reduces_nav() public {
        uint256 assetsBefore = vault.totalAssets();
        vm.prank(borrower);
        vault.borrow(2, 100_000e18, borrower);
        uint256 navAfterBorrow = vault.totalAssets();
        assertEq(navAfterBorrow, assetsBefore);

        vm.prank(reporter);
        vault.realizeShortfall(2, 40_000e18);
        assertEq(vault.positionPrincipal(2), 60_000e18);
        assertEq(vault.totalRealizedLoss(), 40_000e18);
        assertEq(vault.totalAssets(), assetsBefore - 40_000e18);
    }

    function test_borrow_respects_reserve() public {
        // reserve is 20% of 1M = 200k, so max borrow 800k
        vm.prank(borrower);
        vm.expectRevert();
        vault.borrow(3, 850_000e18, borrower);

        vm.prank(borrower);
        vault.borrow(3, 800_000e18, borrower);
        assertEq(vault.availableToBorrow(), 0);
    }

    /// @dev Attribution clamps to the outstanding receivable: a settlement that
    ///      also paid yield must never make attribution revert.
    function test_attribute_repayment_clamps_to_receivable() public {
        vm.prank(borrower);
        vault.borrow(5, 100_000e18, borrower);

        vm.prank(reporter);
        vault.attributeRepayment(5, 120_000e18);

        assertEq(vault.positionPrincipal(5), 0, "receivable fully attributed");
        assertEq(vault.totalPrincipalReceivable(), 0, "no receivable left");
        assertEq(vault.totalRealizedLoss(), 0, "excess is not a loss");
    }

    function test_withdraw_queue_fifo() public {
        // borrow up to limit (800k)
        vm.prank(borrower);
        vault.borrow(10, 800_000e18, borrower);
        // cash left = 200k, reserve requirement on remaining total (1M) = 200k => availableLiquidity 0
        assertEq(vault.availableLiquidity(), 0);

        uint256 shares = vault.balanceOf(lp) / 4;
        vm.prank(lp);
        uint256 reqId = vault.requestRedeem(shares, lp);
        assertEq(reqId, 0);
        assertEq(vault.queueLength(), 1);

        // repay some cash
        vm.startPrank(borrower);
        asset.approve(address(vault), 300_000e18);
        vault.repay(10, 300_000e18);
        vm.stopPrank();

        uint256 lpBalBefore = asset.balanceOf(lp);
        vault.processWithdrawQueue(10);
        assertGt(asset.balanceOf(lp), lpBalBefore);
        // queue should be drained or partially drained depending on reserve
        // after processing, remaining request may be zero
        assertEq(vault.queueLength(), 0);
    }

    // --- Revenue levers: mudarabah profit share + ujrah instant-withdraw fee ---

    function test_profit_share_and_treasury_defaults() public {
        assertEq(vault.treasury(), owner, "treasury defaults to initial owner");
        assertEq(vault.profitShareBps(), 1000, "10% mudarib share");
        assertEq(vault.instantWithdrawFeeBps(), 10, "0.10% ujrah");
    }

    function test_setTreasury_and_caps() public {
        address t = address(0x7A5E);
        vault.setTreasury(t);
        assertEq(vault.treasury(), t);

        vm.expectRevert(EswapSolverVault.ZeroAddress.selector);
        vault.setTreasury(address(0));

        vault.setProfitShareBps(5000);
        assertEq(vault.profitShareBps(), 5000);
        vm.expectRevert(EswapSolverVault.BpsTooHigh.selector);
        vault.setProfitShareBps(5001);

        vault.setInstantWithdrawFeeBps(500);
        assertEq(vault.instantWithdrawFeeBps(), 500);
        vm.expectRevert(EswapSolverVault.BpsTooHigh.selector);
        vault.setInstantWithdrawFeeBps(501);

        vm.startPrank(lp);
        vm.expectRevert();
        vault.setTreasury(lp);
        vm.stopPrank();
    }

    function test_attributeProfit_requires_fully_repaid_principal() public {
        vm.prank(borrower);
        vault.borrow(7, 100_000e18, borrower);

        vm.prank(reporter);
        vm.expectRevert(EswapSolverVault.OutstandingReceivable.selector);
        vault.attributeProfit(7, 1_000e18);

        vm.prank(reporter);
        vm.expectRevert(EswapSolverVault.ZeroAmount.selector);
        vault.attributeProfit(7, 0);
    }

    function test_attributeProfit_splits_mudarabah_share_and_grows_lp_nav() public {
        address treasury = address(0x7A5E);
        vault.setTreasury(treasury);

        uint256 navBefore = vault.totalAssets();
        uint256 lpAssetsBefore = vault.convertToAssets(vault.balanceOf(lp));

        // Simulate a solver-vault settlement returning principal + 10k profit
        // directly into the vault (profit sits in the vault as cash on arrival).
        vm.prank(borrower);
        vault.borrow(8, 100_000e18, borrower);
        asset.mint(address(vault), 100_000e18 + 10_000e18); // principal + realized profit paid in
        vm.prank(reporter);
        vault.attributeRepayment(8, 100_000e18);
        uint256 vaultCash = asset.balanceOf(address(vault));

        vm.prank(reporter);
        vault.attributeProfit(8, 10_000e18);

        uint256 protocolShare = 1_000e18; // 10%
        uint256 lpShare = 9_000e18;
        assertEq(asset.balanceOf(treasury), protocolShare, "mudarib treasury share");
        assertEq(asset.balanceOf(address(vault)), vaultCash - protocolShare, "LP share stays in vault");
        assertEq(vault.totalProfitAttributed(), 10_000e18);
        assertEq(vault.totalProtocolProfitShare(), protocolShare);
        // LP NAV grows by the retained share; treasury cut is not part of NAV.
        assertEq(vault.totalAssets(), navBefore + lpShare, "NAV grows by LP share only");
        assertGt(vault.convertToAssets(vault.balanceOf(lp)), lpAssetsBefore, "LP share price appreciates");
    }

    function test_attributeProfit_zero_share_keeps_all_in_vault() public {
        vault.setProfitShareBps(0);
        address treasury = vault.treasury();
        uint256 tBefore = asset.balanceOf(treasury);

        vm.prank(borrower);
        vault.borrow(9, 50_000e18, borrower);
        asset.mint(address(vault), 2_000e18);
        vm.prank(reporter);
        vault.attributeRepayment(9, 50_000e18);

        uint256 cashBefore = asset.balanceOf(address(vault));
        vm.prank(reporter);
        vault.attributeProfit(9, 2_000e18);

        assertEq(asset.balanceOf(treasury), tBefore, "no treasury cut at 0%");
        assertEq(asset.balanceOf(address(vault)), cashBefore, "all profit retained for LPs");
        assertEq(vault.totalProtocolProfitShare(), 0);
    }

    function test_instantWithdraw_charges_ujrah_to_treasury() public {
        address treasury = address(0x7A5E);
        vault.setTreasury(treasury);

        uint256 amount = 100_000e18;
        uint256 fee = (amount * 10) / 10_000; // 100e18
        uint256 receiverBefore = asset.balanceOf(receiver);

        vm.prank(lp);
        vault.withdraw(amount, receiver, lp);

        assertEq(asset.balanceOf(receiver) - receiverBefore, amount - fee, "receiver gets net of ujrah");
        assertEq(asset.balanceOf(treasury), fee, "treasury earns ujrah");
    }

    function test_instantRedeem_charges_ujrah_and_zeroFeeSkips() public {
        address treasury = address(0x7A5E);
        vault.setTreasury(treasury);

        uint256 shares = vault.balanceOf(lp) / 100;
        uint256 assets = vault.convertToAssets(shares);
        uint256 fee = (assets * 10) / 10_000;
        uint256 receiverBefore = asset.balanceOf(receiver);

        vm.prank(lp);
        vault.redeem(shares, receiver, lp);
        assertEq(asset.balanceOf(receiver) - receiverBefore, assets - fee, "redeem pays net of ujrah");
        assertEq(asset.balanceOf(treasury), fee, "redeem charges ujrah");

        vault.setInstantWithdrawFeeBps(0);
        uint256 tBefore = asset.balanceOf(treasury);
        uint256 shares2 = vault.balanceOf(lp) / 100;
        uint256 assets2 = vault.convertToAssets(shares2);
        uint256 rBefore = asset.balanceOf(receiver);
        vm.prank(lp);
        vault.redeem(shares2, receiver, lp);
        assertEq(asset.balanceOf(receiver) - rBefore, assets2, "zero fee passes full assets");
        assertEq(asset.balanceOf(treasury), tBefore, "treasury gets nothing at 0 bps");
    }

    function test_queuedWithdraw_is_exempt_from_ujrah() public {
        address treasury = address(0x7A5E);
        vault.setTreasury(treasury);

        vm.prank(borrower);
        vault.borrow(11, 800_000e18, borrower); // drains available liquidity
        assertEq(vault.availableLiquidity(), 0);

        uint256 shares = vault.balanceOf(lp) / 20;
        vm.prank(lp);
        vault.requestRedeem(shares, lp);

        vm.startPrank(borrower);
        asset.approve(address(vault), 100_000e18);
        vault.repay(11, 100_000e18);
        vm.stopPrank();

        uint256 expectedAssets = vault.convertToAssets(shares);
        uint256 lpBefore = asset.balanceOf(lp);
        uint256 tBefore = asset.balanceOf(treasury);
        uint256 queued = vault.queueLength();
        assertEq(queued, 1);

        vault.processWithdrawQueue(10);
        assertEq(asset.balanceOf(lp) - lpBefore, expectedAssets, "queued redemption pays no ujrah");
        assertEq(asset.balanceOf(treasury), tBefore, "treasury earns no ujrah on queued exit");
    }

    function test_instantWithdraw_fee_bounded_by_assets() public {
        // At the 500 bps cap the fee is 5% of redeemed assets.
        vault.setInstantWithdrawFeeBps(500);
        address treasury = address(0x7A5E);
        vault.setTreasury(treasury);

        uint256 amount = 50_000e18;
        uint256 receiverBefore = asset.balanceOf(receiver);
        vm.prank(lp);
        vault.withdraw(amount, receiver, lp);
        assertEq(asset.balanceOf(receiver) - receiverBefore, amount - (amount * 500) / 10_000);
        assertEq(asset.balanceOf(treasury), (amount * 500) / 10_000);
    }
}
