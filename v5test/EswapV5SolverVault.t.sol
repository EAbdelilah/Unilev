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
}
