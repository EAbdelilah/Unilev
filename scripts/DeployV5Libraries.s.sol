// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";

import {EswapMarginLib} from "../src/v4/EswapMarginLib.sol";
import {EswapRouterExtLib} from "../src/v4/EswapRouterExt.sol";

/// @notice Stage 1 of the fresh V5 deployment: predeploy the two external
///         libraries via the canonical CREATE2 factory.
///         IMPORTANT: run WITHOUT --libraries. Solc embeds `settings.libraries`
///         in metadata, so linking flags change the libraries' own creationCode
///         and therefore their CREATE2 addresses.
///           FOUNDRY_PROFILE=deploy forge script scripts/DeployV5Libraries.s.sol:DeployV5Libraries \
///             --rpc-url "$BASE_RPC_URL" --broadcast --verify
contract DeployV5Libraries is Script {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address constant EXPECTED_MARGIN_LIB = 0x22a72b3053b476fFaFF1203c6EA794AC46eCE736;
    address constant EXPECTED_EXT_LIB = 0x1213A85d40101049f7ad5EbA39088b56AF54ff6f;
    bytes32 constant MARGIN_LIB_SALT = keccak256("eswap.v5.marginlib");
    bytes32 constant EXT_LIB_SALT = keccak256("eswap.v5.routerExtLib");

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        vm.startBroadcast(pk);

        _deployLibrary(MARGIN_LIB_SALT, type(EswapMarginLib).creationCode, EXPECTED_MARGIN_LIB, "EswapMarginLib");
        _deployLibrary(EXT_LIB_SALT, type(EswapRouterExtLib).creationCode, EXPECTED_EXT_LIB, "EswapRouterExtLib");

        vm.stopBroadcast();
    }

    function _deployLibrary(bytes32 salt, bytes memory initCode, address expected, string memory label) internal {
        require(expected.code.length == 0, string.concat(label, ": already deployed"));
        (bool ok, bytes memory ret) =
            CREATE2_DEPLOYER.call{gas: 1_500_000}(abi.encodePacked(salt, initCode));
        require(ok && ret.length == 20 && address(uint160(bytes20(ret))) == expected, string.concat(label, ": create2 mismatch"));
        require(expected.code.length > 0, string.concat(label, ": not deployed"));
        console2.log(label, expected);
    }
}
