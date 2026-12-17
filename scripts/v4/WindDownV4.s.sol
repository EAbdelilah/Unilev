// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

interface IV4HookPause {
    function setEmergencyPause(bool paused) external;
    function emergencyPaused() external view returns (bool);
}

/// @notice V5 migration / wind-down wiring for legacy V4 deployment.
/// @dev Pauses NEW opens on the legacy V4 hook while keeping close/liquidation
///      operational (existing V4 behavior) so legacy positions can settle.
///      V5 is deployed separately via DeployV5Base.s.sol.
contract WindDownV4 is Script {
    function run() external {
        address hook = vm.envAddress("V4_HOOK_ADDRESS");
        require(hook.code.length > 0, "V4_HOOK_ADDRESS has no code");

        uint256 pk = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(pk);
        IV4HookPause(hook).setEmergencyPause(true);
        vm.stopBroadcast();

        console.log("=== V4 wind-down ===");
        console.log("Legacy hook:", hook);
        console.log("Opens paused (emergencyPaused=true). Close/liquidation remain usable until legacy positions settle.");
        console.log("V5 should be deployed from DeployV5Base.s.sol with separate V5_* addresses.");
    }
}
