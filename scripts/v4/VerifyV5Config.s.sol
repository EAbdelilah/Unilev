// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {EswapMarginHook} from "../../src/v4/EswapMarginHook.sol";
import {EswapRouter} from "../../src/v4/EswapRouter.sol";
import {EswapRouterExt} from "../../src/v4/EswapRouterExt.sol";
import {EswapSolverVault} from "../../src/v4/EswapSolverVault.sol";

/// @notice Read-only production hardening checks for V5 deployment.
contract VerifyV5Config is Script {
    function run() external view {
        address hook = vm.envAddress("V5_HOOK_ADDRESS");
        address router = vm.envAddress("V5_ROUTER_ADDRESS");
        address routerExtAddr = vm.envOr("V5_ROUTER_EXT_ADDRESS", address(0));
        address vault = vm.envAddress("V5_SOLVER_VAULT_USDC");
        address timelock = vm.envAddress("V5_TIMELOCK_ADDRESS");
        address deployer = vm.envOr("DEPLOYER_ADDRESS", address(0));

        require(hook != address(0) && router != address(0) && vault != address(0) && timelock != address(0), "missing env");
        require(EswapMarginHook(payable(hook)).owner() == timelock, "hook owner != timelock");
        require(EswapRouter(payable(router)).owner() == timelock, "router owner != timelock");
        require(EswapSolverVault(vault).owner() == timelock, "vault owner != timelock");
        require(EswapSolverVault(vault).treasury() == timelock, "vault treasury != timelock");
        require(EswapMarginHook(payable(hook)).treasury() == timelock, "hook treasury != timelock");
        require(EswapMarginHook(payable(hook)).requireTwapOracle(), "twap oracle not required");
        require(EswapRouter(payable(router)).routerExt() == routerExtAddr || routerExtAddr == address(0), "routerExt mismatch");

        if (routerExtAddr != address(0)) {
            EswapRouterExt ext = EswapRouterExt(payable(routerExtAddr));
            require(ext.owner() == timelock, "routerExt owner != timelock");
            require(ext.borrowTokenAllowlistEnforced(), "borrow allowlist not enforced");
            require(ext.isBorrowTokenAllowed(EswapSolverVault(vault).asset()), "vault asset not allowlisted");
        }

        if (deployer != address(0)) {
            require(EswapSolverVault(vault).owner() != deployer, "deployer still vault owner");
            require(EswapMarginHook(payable(hook)).owner() != deployer, "deployer still hook owner");
        }

        console.log("V5 config verification passed");
        console.log("hook", hook);
        console.log("router", router);
        console.log("routerExt", routerExtAddr);
        console.log("vault", vault);
        console.log("timelock", timelock);
    }
}
