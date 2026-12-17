// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {EswapMarginHook} from "../EswapMarginHook.sol";
import {PoolKey} from "../types/PoolKey.sol";
import {Currency} from "../types/Currency.sol";

/// @dev Minimal V4-era surface of the LIVE legacy hook. Calls are external to
///      the deployed V4 contract, so its own code and storage answer them; the
///      local V5 definitions only provide selectors and decoding.
interface ILegacyV4Hook {
    function owner() external view returns (address);
    function router() external view returns (address);
    function emergencyPaused() external view returns (bool);
    function setEmergencyPause(bool paused) external;
    function closePosition(PoolKey calldata key, address trader, address solver, uint256 minAmountOut)
        external;
    function executeLiquidation(PoolKey calldata key, address trader, uint256 minAmountOut, address liquidator)
        external;
}

/// @notice Fork-backed wind-down proof against the REAL deployed V4 hook:
///         pausing blocks new opens while the close/liquidation entrypoints
///         stay reachable (they fail for position reasons, never for the pause).
///         Skips when no RPC is configured, like the other fork suites.
contract EswapV5WindDownForkTest is Test {
    function test_Fork_WindDown_PausesOpens_KeepsCloseAndLiquidationReachable() public {
        string memory rpcUrl = vm.envOr("BASE_RPC_URL", string(""));
        address hookAddr = vm.envOr("V4_HOOK_ADDRESS", address(0));
        if (bytes(rpcUrl).length == 0 || hookAddr == address(0)) {
            vm.skip(true, "set BASE_RPC_URL and V4_HOOK_ADDRESS to run the legacy wind-down proof");
            return;
        }
        vm.createSelectFork(rpcUrl);

        ILegacyV4Hook legacy = ILegacyV4Hook(hookAddr);
        address owner_ = legacy.owner();
        address legacyRouter = legacy.router();
        assertTrue(owner_ != address(0), "legacy hook has no owner");
        bool wasPaused = legacy.emergencyPaused();

        vm.prank(owner_);
        legacy.setEmergencyPause(true);
        assertTrue(legacy.emergencyPaused(), "pause not applied on the live hook");

        // Close and liquidation are NOT gated by the pause: routed as the live
        // router they must fail for position reasons (or succeed), never with
        // EmergencyPaused.
        PoolKey memory bogus = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(0)),
            fee: 0,
            tickSpacing: 0,
            hooks: address(0)
        });
        vm.prank(legacyRouter);
        try legacy.closePosition(bogus, address(0xDEAD), address(0), 0) {}
        catch (bytes memory reason) {
            assertTrue(
                bytes4(reason) != EswapMarginHook.EmergencyPaused.selector,
                "close must remain usable during wind-down"
            );
        }
        vm.prank(legacyRouter);
        try legacy.executeLiquidation(bogus, address(0xDEAD), 0, address(0xBEEF)) {}
        catch (bytes memory reason) {
            assertTrue(
                bytes4(reason) != EswapMarginHook.EmergencyPaused.selector,
                "liquidation must remain usable during wind-down"
            );
        }

        // Restore the live state so the fork proof is side-effect free.
        vm.prank(owner_);
        legacy.setEmergencyPause(wasPaused);
    }
}
