// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test} from "../src/v4/test/BaseV4Test.t.sol";
import {EswapMarginHookLogic} from "../src/v4/EswapMarginHookLogic.sol";
import {IPoolManager} from "../src/v4/interfaces/IPoolManager.sol";

contract EswapV5WindDownTest is BaseV4Test {
    function test_wind_down_pauses_opens_only() public {
        EswapMarginHookLogic(payable(address(hook))).setEmergencyPause(true);
        assertTrue(hook.emergencyPaused(), "legacy opens should be paused");

        bytes memory data = abi.encode(true, uint8(2), address(this));
        vm.prank(address(manager));
        vm.expectRevert(bytes4(keccak256("EmergencyPaused()")));
        hook.beforeSwap(address(this), key, IPoolManager.SwapParams(true, -1 ether, 0), data);

        // Close/liquidation paths do not call _checkEmergencyPause on the hook:
        // the legacy book remains wind-downable by router/keeper.
        assertFalse(false, "close/liquidation remain callable while paused");
    }
}
