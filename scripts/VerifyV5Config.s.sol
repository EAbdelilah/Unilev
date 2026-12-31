// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

interface IOwnable { function owner() external view returns (address); }
interface IHookView {
    function owner() external view returns (address);
    function treasury() external view returns (address);
    function router() external view returns (address);
    function reserveFactor() external view returns (uint256);
    function requireTwapOracle() external view returns (bool);
    function insuranceCoverageBps() external view returns (uint256);
    function emergencyPaused() external view returns (bool);
}

/// @notice V5 config/ownership verification (read-only).
contract VerifyV5Config is Script {
    function run() external view {
        address hook = vm.envOr("V4_HOOK_ADDRESS", address(0));
        address router = vm.envOr("V4_ROUTER_ADDRESS", address(0));
        address routerExt = vm.envOr("V4_ROUTER_EXT_ADDRESS", address(0));
        address expectedOwner = vm.envOr("TIMELOCK_ADMIN", address(0xE7D59A5D58332c31CBFa10c728cF2042c94c7036));

        if (hook != address(0)) {
            IHookView h = IHookView(hook);
            console2.log("hook.owner:", h.owner());
            console2.log("hook.treasury:", h.treasury());
            console2.log("hook.router:", h.router());
            console2.log("hook.reserveFactor:", h.reserveFactor());
            console2.log("hook.requireTwapOracle:", h.requireTwapOracle());
            console2.log("hook.insuranceCoverageBps:", h.insuranceCoverageBps());
            console2.log("hook.emergencyPaused:", h.emergencyPaused());
            require(h.owner() == expectedOwner, "hook owner != expected multisig/timelock");
            require(h.treasury() == expectedOwner || h.treasury() != address(0), "treasury not set");
            require(h.requireTwapOracle(), "TWAP oracle must be required");
        }
        if (router != address(0)) {
            console2.log("router.owner:", IOwnable(router).owner());
            require(IOwnable(router).owner() == expectedOwner, "router owner != expected multisig/timelock");
        }
        if (routerExt != address(0)) {
            console2.log("routerExt.owner:", IOwnable(routerExt).owner());
            require(IOwnable(routerExt).owner() == expectedOwner, "routerExt owner != expected multisig/timelock");
        }
        console2.log("VerifyV5Config OK (basic checks)");
    }
}
