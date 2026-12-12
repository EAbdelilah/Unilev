// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @notice Deploys an OpenZeppelin TimelockController (48h) for Eswap governance.
/// @dev Recommended $0 setup:
///      - Safe 2-of-3 multisig (onchain, no paid plan required) holds
///        PROPOSER/CANCELLER/EXECUTOR roles.
///      - TimelockController holds DEFAULT_ADMIN_ROLE (self-admin); no EOA admin.
///      - TimelockController becomes owner/admin of protocol contracts (hook/router/etc).
///
///      Env:
///        PRIVATE_KEY          - broadcaster
///        SAFE_MULTISIG        - Safe 2-of-3 address (role holder)
///        TIMELOCK_DELAY       - optional, defaults to 48 hours (min 1 hour)
contract DeployOZTimelock is Script {
    uint256 constant DEFAULT_DELAY = 48 hours;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address safe = vm.envAddress("SAFE_MULTISIG");
        uint256 delay = vm.envOr("TIMELOCK_DELAY", DEFAULT_DELAY);
        if (safe == address(0)) revert("SAFE_MULTISIG required");
        if (delay < 48 hours) revert("TIMELOCK_DELAY below 48h");

        address[] memory proposers = new address[](1);
        proposers[0] = safe;
        address[] memory executors = new address[](1);
        executors[0] = safe;

        vm.startBroadcast(pk);
        // admin = address(0): no external admin; timelock self-administers.
        TimelockController timelock = new TimelockController(delay, proposers, executors, address(0));
        vm.stopBroadcast();

        console.log("OZ TimelockController:", address(timelock));
        console.log("Safe (proposer/canceller/executor):", safe);
        console.log("minDelay (s):", delay);
        console.log("Admin:", "none (self-admin only)");
        console.log("");
        console.log("Next (manual, after review):");
        console.log("1) Transfer protocol ownership/admin to this timelock.");
        console.log("2) Use Safe to propose/schedule/execute timelocked calls.");
        console.log("3) Keep Safe as 2-of-3 (3 founders / 2 founders + 1 independent signer).");
    }
}
