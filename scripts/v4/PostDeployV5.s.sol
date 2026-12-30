// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {EswapMarginHook} from "../../src/v4/EswapMarginHook.sol";
import {EswapRouter} from "../../src/v4/EswapRouter.sol";
import {EswapRouterExt} from "../../src/v4/EswapRouterExt.sol";
import {EswapPositionNFT} from "../../src/v4/EswapPositionNFT.sol";
import {EswapSolverVault} from "../../src/v4/EswapSolverVault.sol";
import {EswapSolverVaultFactory} from "../../src/v4/EswapSolverVaultFactory.sol";

/// @dev Owner surface of the hook that lives in EswapMarginHookLogic and is
///      reachable only through the hook's fallback.
interface IOwnableHookAdmin {
    function transferOwnership(address newOwner) external;
}

/// @notice Phase 4/5 post-deployment hardening for V5 (run once after DeployV5Base).
/// @dev Configures vault roles/fees, enforces borrow-token allowlist, forces TWAP
///      requirement, and initiates ownership transfers to timelock. Ownable2Step
///      contracts require the timelock to acceptOwnership() afterwards.
contract PostDeployV5 is Script {
    function _transferOwnable(address maybeOwnable, address timelock, string memory name) internal {
        if (maybeOwnable == address(0)) return;
        Ownable(maybeOwnable).transferOwnership(timelock);
        console.log(string.concat("ownership transfer initiated: ", name), maybeOwnable);
    }

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);

        address hook = vm.envAddress("V5_HOOK_ADDRESS");
        address router = vm.envAddress("V5_ROUTER_ADDRESS");
        address routerExt = vm.envOr("V5_ROUTER_EXT_ADDRESS", address(0));
        address nft = vm.envAddress("V5_POSITION_NFT_ADDRESS");
        address factory = vm.envAddress("V5_SOLVER_VAULT_FACTORY");
        address vault = vm.envAddress("V5_SOLVER_VAULT_USDC");
        address timelock = vm.envAddress("V5_TIMELOCK_ADDRESS");
        address reporter = vm.envOr("V5_VAULT_REPORTER", deployer);
        uint256 seed = vm.envOr("V5_VAULT_SEED", uint256(1_000_000)); // 1 USDC (6 decimals)
        uint256 vaultProfitShareBps = vm.envOr("V5_VAULT_PROFIT_SHARE_BPS", uint256(1000)); // 10% mudarib share
        uint256 vaultInstantFeeBps = vm.envOr("V5_VAULT_INSTANT_WITHDRAW_FEE_BPS", uint256(10)); // 0.10% ujrah
        uint256 hookSolverFeeShareBps = vm.envOr("V5_HOOK_SOLVER_FEE_SHARE_BPS", uint256(5000)); // 50%
        bool enforceAllowlist = vm.envOr("V5_ENFORCE_BORROW_TOKEN_ALLOWLIST", true);
        bool requireTwapOracle = vm.envOr("V5_REQUIRE_TWAP_ORACLE", true);
        address extraAllowedToken = vm.envOr("V5_EXTRA_ALLOWED_BORROW_TOKEN", address(0));

        require(timelock != address(0), "V5_TIMELOCK_ADDRESS unset");
        require(timelock != deployer, "V5_TIMELOCK_ADDRESS must not be deployer EOA");
        require(hook != address(0) && router != address(0) && nft != address(0), "core address unset");
        require(factory != address(0) && vault != address(0), "vault address unset");

        vm.startBroadcast(pk);

        // --- Vault roles + fee config + seed ------------------------------
        EswapSolverVault(vault).setBorrower(router, true);
        // The router attributes both principal repayments AND realized profit
        // when a solver vault returns funds on close; it must be a reporter.
        if (EswapSolverVault(vault).isReporter(router) == false) {
            EswapSolverVault(vault).setReporter(router, true);
        }
        if (reporter != deployer) {
            EswapSolverVault(vault).setReporter(reporter, true);
            if (vm.envOr("V5_REVOKE_DEPLOYER_REPORTER", false)) {
                EswapSolverVault(vault).setReporter(deployer, false);
            }
        }
        EswapSolverVault(vault).setTreasury(timelock);
        EswapSolverVault(vault).setProfitShareBps(vaultProfitShareBps);
        EswapSolverVault(vault).setInstantWithdrawFeeBps(vaultInstantFeeBps);
        EswapMarginHook(payable(hook)).setSolverFeeShareBps(hookSolverFeeShareBps);
        if (seed > 0) {
            address asset = EswapSolverVault(vault).asset();
            IERC20(asset).approve(vault, seed);
            EswapSolverVault(vault).deposit(seed, deployer);
        }

        // --- Borrow-token allowlist hardening (RouterExt policy) -----------
        if (routerExt != address(0)) {
            address asset = EswapSolverVault(vault).asset();
            EswapRouterExt ext = EswapRouterExt(payable(routerExt));
            ext.setBorrowTokenPolicy(asset, true, enforceAllowlist);
            if (extraAllowedToken != address(0) && extraAllowedToken != asset) {
                ext.setBorrowTokenPolicy(extraAllowedToken, true, enforceAllowlist);
            }
            console.log("Borrow token allowlist enforced:", enforceAllowlist);
            console.log("Allowed vault asset:", asset);
        } else {
            console.log("WARNING: V5_ROUTER_EXT_ADDRESS unset; borrow-token allowlist not configured");
        }

        // --- Treasury + hardening config ----------------------------------
        EswapMarginHook hookAdmin = EswapMarginHook(payable(hook));
        hookAdmin.setConfig(
            EswapMarginHook.ConfigParams({
                treasury: timelock,
                router: address(router),
                reserveFactor: EswapMarginHook(payable(hook)).reserveFactor(),
                maxPriceSwingBps: EswapMarginHook(payable(hook)).maxPriceSwingBps(),
                defaultMaxLeverage: EswapMarginHook(payable(hook)).defaultMaxLeverage(),
                requireTwapOracle: requireTwapOracle
            })
        );

        // --- Ownership transfer initiation (Ownable2Step: timelock accepts) --
        IOwnableHookAdmin(hook).transferOwnership(timelock);
        EswapRouter(payable(router)).transferOwnership(timelock);
        EswapPositionNFT(nft).transferOwnership(timelock);
        EswapSolverVault(vault).transferOwnership(timelock);
        EswapSolverVaultFactory(factory).transferOwnership(timelock);
        if (routerExt != address(0)) _transferOwnable(routerExt, timelock, "routerExt");

        // Optional periphery/admin contracts (transfer if provided).
        _transferOwnable(vm.envOr("V5_LIQUIDATION_KEEPER_ADDRESS", address(0)), timelock, "liquidationKeeper");
        _transferOwnable(vm.envOr("V5_LEVERAGE_ADAPTER_ADDRESS", address(0)), timelock, "leverageAdapter");
        _transferOwnable(vm.envOr("V5_LEVERAGE_QUOTER_ADDRESS", address(0)), timelock, "leverageQuoter");
        _transferOwnable(vm.envOr("V5_COW_SETTLEMENT_ADDRESS", address(0)), timelock, "cowSettlement");
        _transferOwnable(vm.envOr("V5_ERC7683_SETTLEMENT_ADDRESS", address(0)), timelock, "erc7683Settlement");
        _transferOwnable(vm.envOr("V5_UNISWAPX_SETTLEMENT_ADDRESS", address(0)), timelock, "uniswapXSettlement");
        _transferOwnable(vm.envOr("V5_ONEINCH_FUSION_SETTLEMENT_ADDRESS", address(0)), timelock, "oneInchFusionSettlement");

        vm.stopBroadcast();

        console.log("=== V5 post-deployment hardening ===");
        console.log("Hook:", hook);
        console.log("Router:", router);
        console.log("RouterExt:", routerExt);
        console.log("Vault:", vault);
        console.log("Timelock (pending owner):", timelock);
        console.log("Vault seed:", seed);
        console.log("requireTwapOracle:", requireTwapOracle);
        console.log("NEXT: timelock must call acceptOwnership() on Ownable2Step contracts (hook/router/routerExt/NFT/vault/factory/settlements).");
        console.log("NEXT: run VerifyV5Config.s.sol and confirm no EOA admin/treasury remains.");
    }
}
