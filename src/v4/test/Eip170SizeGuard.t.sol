// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

/// @notice Guards EIP-170 (24,576 B runtime code) and EIP-3860 (49,152 B
///         initcode) for every contract in the V5 deploy manifest, for BOTH the
///         default (`out/`) and deploy (`out-deploy/`) profiles.
/// @dev Reads compiled artifact bytecode rather than `type(X).runtimeCode`
///      because several V5 contracts contain immutables. Also run
///      `node scripts/check-eip170.cjs` in CI for a standalone artifact check.
contract Eip170SizeGuardTest is Test {
    uint256 internal constant MAX_RUNTIME_CODE_SIZE = 24_576;
    uint256 internal constant MAX_INITCODE_SIZE = 49_152;

    function _artifactSize(
        string memory dir,
        string memory file,
        string memory name,
        string memory field
    ) internal view returns (uint256) {
        string memory path = string.concat(dir, "/", file, "/", name, ".json");
        string memory json = vm.readFile(path);
        // Artifact object is a hex string prefixed with "0x"; library link
        // placeholders (`__$<34 hex>$__`) are 40 chars = 20 bytes, so ASCII
        // length / 2 is an exact upper bound on deployed bytecode size.
        string memory object = vm.parseJsonString(json, string.concat(".", field, ".object"));
        assertGt(bytes(object).length, 2, string.concat("empty bytecode in ", path));
        return (bytes(object).length - 2) / 2;
    }

    function _assertDeployable(string memory file, string memory name) internal view {
        for (uint256 i = 0; i < 2; i++) {
            string memory dir = i == 0 ? "out" : "out-deploy";
            uint256 runtime = _artifactSize(dir, file, name, "deployedBytecode");
            uint256 init = _artifactSize(dir, file, name, "bytecode");
            assertLe(runtime, MAX_RUNTIME_CODE_SIZE, string.concat(dir, ":", name, " exceeds EIP-170 runtime limit"));
            assertLe(init, MAX_INITCODE_SIZE, string.concat(dir, ":", name, " exceeds EIP-3860 initcode limit"));
            if (i == 0) {
                // Default profile must produce deployable bytecode identical in
                // size to the deploy profile (no accidental optimizer_runs drift).
                uint256 deployRuntime = _artifactSize("out-deploy", file, name, "deployedBytecode");
                assertEq(runtime, deployRuntime, string.concat(name, " default vs deploy profile size drift"));
            }
        }
    }

    function test_EswapMarginHook_Size() public view {
        _assertDeployable("EswapMarginHook.sol", "EswapMarginHook");
    }

    function test_EswapMarginHookLogic_Size() public view {
        _assertDeployable("EswapMarginHookLogic.sol", "EswapMarginHookLogic");
    }

    function test_EswapMarginHookLogic2_Size() public view {
        _assertDeployable("EswapMarginHookLogic2.sol", "EswapMarginHookLogic2");
    }

    function test_EswapRouter_Size() public view {
        _assertDeployable("EswapRouter.sol", "EswapRouter");
    }

    function test_EswapRouterExt_Size() public view {
        _assertDeployable("EswapRouterExt.sol", "EswapRouterExt");
    }

    function test_EswapRouterExtLib_Size() public view {
        _assertDeployable("EswapRouterExt.sol", "EswapRouterExtLib");
    }

    function test_EswapMarginLib_Size() public view {
        _assertDeployable("EswapMarginLib.sol", "EswapMarginLib");
    }

    function test_EswapLeverageQuoter_Size() public view {
        _assertDeployable("EswapLeverageQuoter.sol", "EswapLeverageQuoter");
    }

    function test_PriceFeed_Size() public view {
        _assertDeployable("PriceFeed.sol", "PriceFeed");
    }
}
