// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {EswapMarginHook} from "../../src/v4/EswapMarginHook.sol";
import {EswapRouter} from "../../src/v4/EswapRouter.sol";
import {EswapPositionNFT} from "../../src/v4/EswapPositionNFT.sol";
import {EswapSolverVault} from "../../src/v4/EswapSolverVault.sol";
import {EswapSolverVaultFactory} from "../../src/v4/EswapSolverVaultFactory.sol";

/// @dev Owner surface of the hook that lives in EswapMarginHookLogic and is
///      reachable only through the hook's fallback.
interface IOwnableHookAdmin {
    function transferOwnership(address newOwner) external;
}

/// @notice Phase 4/5 post-deployment step for V5 (run once after DeployV5Base).
/// @dev Reads the V5_* addresses emitted by DeployV5Base, wires vault roles,
///      seeds the vault, points treasury at the timelock and initiates
///      ownership transfers. Ownable2Step contracts require the timelock to
///      call acceptOwnership afterwards - this script cannot do that without
///      the timelock's own transaction.
contract PostDeployV5 is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);

        address hook = vm.envAddress("V5_HOOK_ADDRESS");
        address router = vm.envAddress("V5_ROUTER_ADDRESS");
        address nft = vm.envAddress("V5_POSITION_NFT_ADDRESS");
        address factory = vm.envAddress("V5_SOLVER_VAULT_FACTORY");
        address vault = vm.envAddress("V5_SOLVER_VAULT_USDC");
        address timelock = vm.envAddress("V5_TIMELOCK_ADDRESS");
        address reporter = vm.envOr("V5_VAULT_REPORTER", deployer);
        uint256 seed = vm.envOr("V5_VAULT_SEED", uint256(1_000_000)); // 1 USDC (6 decimals)

        require(timelock != address(0), "V5_TIMELOCK_ADDRESS unset");

        vm.startBroadcast(pk);

        // --- Vault roles + seed -------------------------------------------
        EswapSolverVault(vault).setBorrower(router, true);
        if (reporter != deployer) EswapSolverVault(vault).setReporter(reporter, true);
        if (seed > 0) {
            address asset = EswapSolverVault(vault).asset();
            IERC20(asset).approve(vault, seed);
            EswapSolverVault(vault).deposit(seed, deployer);
        }

        // --- Treasury -> timelock -----------------------------------------
        EswapMarginHook hookAdmin = EswapMarginHook(payable(hook));
        hookAdmin.setConfig(
            EswapMarginHook.ConfigParams({
                treasury: timelock,
                router: address(router),
                reserveFactor: EswapMarginHook(payable(hook)).reserveFactor(),
                maxPriceSwingBps: EswapMarginHook(payable(hook)).maxPriceSwingBps(),
                defaultMaxLeverage: EswapMarginHook(payable(hook)).defaultMaxLeverage(),
                requireTwapOracle: EswapMarginHook(payable(hook)).requireTwapOracle()
            })
        );

        // --- Ownership transfer initiation (Ownable2Step: timelock accepts) --
        IOwnableHookAdmin(hook).transferOwnership(timelock);
        EswapRouter(payable(router)).transferOwnership(timelock);
        EswapPositionNFT(nft).transferOwnership(timelock);
        EswapSolverVault(vault).transferOwnership(timelock);
        EswapSolverVaultFactory(factory).transferOwnership(timelock);

        vm.stopBroadcast();

        console.log("=== V5 post-deployment ===");
        console.log("Hook:", hook);
        console.log("Router:", router);
        console.log("Vault:", vault);
        console.log("Timelock (pending owner):", timelock);
        console.log("Vault seed:", seed);
        console.log("NEXT: timelock must call acceptOwnership() on hook/router/NFT/vault/factory.");
    }
}
