// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {BaseV4Test, ERC20Mock} from "./BaseV4Test.t.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {EswapSolverVault} from "../EswapSolverVault.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "../types/PoolId.sol";
import {IPoolManager} from "../interfaces/IPoolManager.sol";
import {BalanceDeltaLibrary} from "../types/BalanceDelta.sol";

/// @notice Stateful handler for the ERC-4626 solver credit vault.
contract SolverVaultHandler is Test {
    EswapSolverVault public vault;
    ERC20Mock public asset;
    address public borrower;
    address public reporter;
    address[] public lps;

    uint256[] public touchedIds;
    mapping(uint256 => bool) public touched;

    constructor(EswapSolverVault _vault, ERC20Mock _asset, address _borrower, address _reporter) {
        vault = _vault;
        asset = _asset;
        borrower = _borrower;
        reporter = _reporter;
        lps.push(makeAddr("lp1"));
        lps.push(makeAddr("lp2"));
        for (uint256 i = 0; i < lps.length; i++) {
            asset.mint(lps[i], 1_000_000e18);
            vm.prank(lps[i]);
            asset.approve(address(vault), type(uint256).max);
        }
    }

    function _id(uint256 seed) internal returns (uint256 id) {
        id = bound(seed, 1, 8);
        if (!touched[id]) {
            touched[id] = true;
            touchedIds.push(id);
        }
    }

    function deposit(uint256 lpSeed, uint256 amount) public {
        address lp = lps[bound(lpSeed, 0, lps.length - 1)];
        amount = bound(amount, 1e18, 100_000e18);
        vm.prank(lp);
        vault.deposit(amount, lp);
    }

    function withdraw(uint256 lpSeed, uint256 amount) public {
        address lp = lps[bound(lpSeed, 0, lps.length - 1)];
        uint256 max = vault.maxWithdraw(lp);
        if (max == 0) return;
        amount = bound(amount, 1, max);
        vm.prank(lp);
        vault.withdraw(amount, lp, lp);
    }

    function borrow(uint256 idSeed, uint256 amount) public {
        uint256 id = _id(idSeed);
        if (vault.positionPrincipal(id) != 0) return;
        uint256 avail = vault.availableToBorrow();
        if (avail == 0) return;
        amount = bound(amount, 1, avail);
        vm.prank(borrower);
        vault.borrow(id, amount, borrower);
    }

    function repay(uint256 idSeed, uint256 amount) public {
        uint256 id = _id(idSeed);
        uint256 owed = vault.positionPrincipal(id);
        if (owed == 0) return;
        amount = bound(amount, 1, owed);
        asset.mint(borrower, amount);
        vm.startPrank(borrower);
        asset.approve(address(vault), amount);
        vault.repay(id, amount);
        vm.stopPrank();
    }

    function attribute(uint256 idSeed, uint256 amount) public {
        uint256 id = _id(idSeed);
        uint256 owed = vault.positionPrincipal(id);
        if (owed == 0) return;
        amount = bound(amount, 1, owed * 2); // deliberately allowed to exceed: the vault clamps
        vm.prank(reporter);
        vault.attributeRepayment(id, amount);
    }

    function realizeShortfall(uint256 idSeed, uint256 loss) public {
        uint256 id = _id(idSeed);
        uint256 owed = vault.positionPrincipal(id);
        if (owed == 0) return;
        loss = bound(loss, 1, owed);
        vm.prank(reporter);
        vault.realizeShortfall(id, loss);
    }

    /// @dev Simulate realized financing profit arriving at the vault via a
    ///      settlement, then attribute it mudarabah-style. Principal must already
    ///      be fully attributed (the contract enforces this).
    function attributeProfit(uint256 idSeed, uint256 profit) public {
        uint256 id = _id(idSeed);
        if (vault.positionPrincipal(id) != 0) return;
        profit = bound(profit, 1e18, 10_000e18);
        // Tokens must already sit in the vault when attributeProfit is called.
        asset.mint(address(vault), profit);
        vm.prank(reporter);
        vault.attributeProfit(id, profit);
    }

    function requestAndProcess(uint256 lpSeed, uint256 sharesSeed) public {
        address lp = lps[bound(lpSeed, 0, lps.length - 1)];
        uint256 bal = vault.balanceOf(lp);
        if (bal == 0) return;
        uint256 shares = bound(sharesSeed, 1, bal);
        vm.prank(lp);
        vault.requestRedeem(shares, lp);
        vault.processWithdrawQueue(10);
    }

    function touchedLength() external view returns (uint256) {
        return touchedIds.length;
    }
}

/// @notice Invariants over the solver credit vault:
///   - NAV is exactly cash + outstanding receivables
///   - the sum of per-position receivables equals the aggregate
///   - the reserve is never lent or withdrawn away
contract EswapV5VaultInvariants is StdInvariant, Test {
    EswapSolverVault vault;
    ERC20Mock asset;
    SolverVaultHandler handler;
    address borrower = address(0xB012);
    address reporter = address(0xB013);

    function setUp() public {
        asset = new ERC20Mock("USD Coin", "USDC");
        vault = new EswapSolverVault(asset, "Eswap Solver USDC", "esvUSDC", address(this));
        vault.setBorrower(borrower, true);
        vault.setReporter(reporter, true);
        handler = new SolverVaultHandler(vault, asset, borrower, reporter);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = SolverVaultHandler.deposit.selector;
        selectors[1] = SolverVaultHandler.withdraw.selector;
        selectors[2] = SolverVaultHandler.borrow.selector;
        selectors[3] = SolverVaultHandler.repay.selector;
        selectors[4] = SolverVaultHandler.attribute.selector;
        selectors[5] = SolverVaultHandler.realizeShortfall.selector;
        selectors[6] = SolverVaultHandler.requestAndProcess.selector;
        selectors[7] = SolverVaultHandler.attributeProfit.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @dev NAV can never drift from its definition.
    function invariant_totalAssetsIsCashPlusReceivable() public view {
        assertEq(
            vault.totalAssets(),
            asset.balanceOf(address(vault)) + vault.totalPrincipalReceivable(),
            "NAV != cash + receivable"
        );
    }

    /// @dev The aggregate receivable equals the sum of the per-position ones.
    function invariant_sumPositionPrincipalEqualsTotal() public view {
        uint256 n = handler.touchedLength();
        uint256 sum;
        for (uint256 i = 0; i < n; i++) {
            sum += vault.positionPrincipal(handler.touchedIds(i));
        }
        assertEq(sum, vault.totalPrincipalReceivable(), "per-position sum != aggregate");
    }

    /// @dev Lending and withdrawals can never dip into the reserve.
    function invariant_cashCoversReserve() public view {
        uint256 total = vault.totalAssets();
        uint256 reserve = (total * vault.liquidityReserveBps()) / vault.BPS();
        assertGe(asset.balanceOf(address(vault)), reserve, "reserve lent or withdrawn away");
    }

    /// @dev The borrow ceiling is always cash minus reserve (saturating).
    function invariant_availableBorrowMatchesDefinition() public view {
        uint256 cash = asset.balanceOf(address(vault));
        uint256 reserve = (vault.totalAssets() * vault.liquidityReserveBps()) / vault.BPS();
        uint256 queued = vault.queuedAssets();
        uint256 reserved = reserve + queued;
        assertEq(vault.availableToBorrow(), cash > reserved ? cash - reserved : 0, "availableToBorrow violates definition");
    }
}

/// @notice Stateful handler over the margin hook's position lifecycle.
contract EpochHandler is Test {
    using PoolIdLibrary for PoolKey;

    EswapMarginHook public hook;
    address public manager;
    PoolKey public key;
    ERC20Mock public token0;
    ERC20Mock public token1;
    address public trader = makeAddr("epochTrader");

    uint256[] public openedEpochs;
    uint256[] public ids;
    mapping(uint256 => bool) public closed;
    mapping(uint256 => uint256) public epochAtOpen;

    constructor(EswapMarginHook _hook, address _manager, PoolKey memory _key, ERC20Mock _t0, ERC20Mock _t1) {
        hook = _hook;
        manager = _manager;
        key = _key;
        token0 = _t0;
        token1 = _t1;
    }

    function open(uint256 marginSeed, uint256 levSeed) public {
        uint256 margin = bound(marginSeed, 1 ether, 5 ether);
        uint8 leverage = uint8(bound(levSeed, 2, 5));
        bytes memory data = abi.encode(true, leverage, trader);
        vm.prank(manager);
        hook.beforeSwap(address(this), key, IPoolManager.SwapParams(true, -int256(margin), 0), data);
        vm.prank(manager);
        hook.afterSwap(
            address(this),
            key,
            IPoolManager.SwapParams(true, -int256(margin * leverage), 0),
            BalanceDeltaLibrary.toBalanceDelta(
                -int128(int256(margin * leverage)), int128(uint128((margin * leverage * 96) / 100))
            ),
            data
        );
        // Router-minted collateral claims (2x for transient settle + settle).
        token1.mint(address(hook), margin * leverage * 2);
        uint256 pid = hook.latestPositionId(key.toId(), trader);
        uint256 epoch = hook.positionEpoch(PoolId.unwrap(key.toId()), trader);
        epochAtOpen[pid] = epoch;
        openedEpochs.push(epoch);
        ids.push(pid);
    }

    function close(uint256 seed) public {
        if (ids.length == 0) return;
        uint256 pid = ids[bound(seed, 0, ids.length - 1)];
        if (closed[pid]) return;
        (, address owner,,,,,,,,) = hook.positions(pid);
        if (owner == address(0)) return;
        token0.mint(address(hook), 100 ether);
        token1.mint(address(hook), 100 ether);
        hook.closePosition(pid, address(0), 0);
        closed[pid] = true;
    }

    function openedLength() external view returns (uint256) {
        return openedEpochs.length;
    }
}

/// @notice Position-epoch invariants: epochs are monotonic and never reused,
///         and the latest-position epoch mirrors the last open or is cleared.
contract EswapV5EpochInvariants is StdInvariant, BaseV4Test {
    using PoolIdLibrary for PoolKey;

    EpochHandler handler;

    function setUp() public override {
        super.setUp();
        handler = new EpochHandler(hook, address(manager), key, token0, token1);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = EpochHandler.open.selector;
        selectors[1] = EpochHandler.close.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @dev Every open consumes a strictly larger epoch: a closed epoch can
    ///      never be reused by a later position.
    function invariant_epochsStrictlyIncrease() public view {
        uint256 n = handler.openedLength();
        uint256 prev;
        for (uint256 i = 0; i < n; i++) {
            uint256 e = handler.openedEpochs(i);
            assertGt(e, prev, "epoch reused or not monotonic");
            prev = e;
        }
    }

    /// @dev A closed latest position has a zeroed epoch; an open one keeps the
    ///      epoch it was opened with.
    function invariant_latestEpochMirrorsState() public view {
        uint256 pid = hook.latestPositionId(key.toId(), handler.trader());
        uint256 epoch = hook.positionEpoch(PoolId.unwrap(key.toId()), handler.trader());
        if (pid == 0) {
            assertEq(epoch, 0, "epoch without a position");
            return;
        }
        if (handler.closed(pid)) {
            assertEq(epoch, 0, "closed position kept its epoch");
        } else {
            assertEq(epoch, handler.epochAtOpen(pid), "open position epoch changed");
        }
    }
}
