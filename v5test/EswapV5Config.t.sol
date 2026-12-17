// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseV4Test} from "../src/v4/test/BaseV4Test.t.sol";
import {EswapMarginHook} from "../src/v4/EswapMarginHook.sol";
import {EswapPositionNFT} from "../src/v4/EswapPositionNFT.sol";

contract EswapV5ConfigTest is BaseV4Test {
    function test_solver_fee_share_default_and_cap() public {
        assertEq(hook.solverFeeShareBps(), 5000);

        hook.setSolverFeeShareBps(7000);
        assertEq(hook.solverFeeShareBps(), 7000);

        vm.expectRevert(EswapMarginHook.BpsTooHigh.selector);
        hook.setSolverFeeShareBps(10_001);
    }

    function test_set_position_nft() public {
        EswapPositionNFT nft = new EswapPositionNFT();
        nft.setHook(address(hook));
        hook.setPositionNft(address(nft));
        assertEq(hook.positionNft(), address(nft));

        vm.expectRevert(EswapMarginHook.ZeroAddress.selector);
        hook.setPositionNft(address(0));
    }
}
