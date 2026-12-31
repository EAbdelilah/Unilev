// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

/// @notice V5 Base deploy/verify entrypoint (named for the V5 release).
///         Verifies the live stack wiring against canonical Base PoolManager.
///         For a fresh deploy, use the v4 deploy scripts/components and record outputs
///         to ops/deployments.json, then run PostDeployV5 / VerifyV5Config.
contract DeployV5Base is Script {
    address constant CANONICAL_BASE_PM = 0x498581fF718922c3f8e6A244956aF099B2652b2b;

    function run() external view {
        require(block.chainid == 8453, "DeployV5Base: not Base mainnet (8453)");
        console2.log("=== Eswap V5 deploy/verify (Base 8453) ===");
        console2.log("canonical v4 PoolManager:", CANONICAL_BASE_PM);
        require(CANONICAL_BASE_PM.code.length > 0, "canonical Base PoolManager has no code");

        address hook = vm.envOr("V4_HOOK_ADDRESS", address(0));
        address router = vm.envOr("V4_ROUTER_ADDRESS", address(0));
        address routerExt = vm.envOr("V4_ROUTER_EXT_ADDRESS", address(0));
        address priceFeed = vm.envOr("V4_PRICEFEED_ADDRESS", address(0));
        address quoter = vm.envOr("V4_QUOTER_ADDRESS", address(0));
        address flashVault = vm.envOr("FLASH_VAULT_ADDRESS", address(0));

        _report("Hook", hook);
        _report("Router", router);
        _report("RouterExt", routerExt);
        _report("PriceFeed", priceFeed);
        _report("LeverageQuoter", quoter);
        _report("FlashVault", flashVault);

        console2.log("V5_TIMELOCK_ADMIN:", vm.envOr("TIMELOCK_ADMIN", address(0xE7D59A5D58332c31CBFa10c728cF2042c94c7036)));
        console2.log("Next: run PostDeployV5.s.sol then VerifyV5Config.s.sol via timelock/multisig.");
    }

    function _report(string memory name, address a) internal view {
        console2.log(name, a);
        console2.log("  code:", a.code.length);
    }
}
