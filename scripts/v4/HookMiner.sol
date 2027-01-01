// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {HookFlags} from "../../src/v4/libraries/HookFlags.sol";

library HookMiner {
    uint160 constant HIGH_FLAGS = HookFlags.AFTER_INITIALIZE_FLAG | HookFlags.BEFORE_SWAP_FLAG
        | HookFlags.BEFORE_SWAP_RETURNS_DELTA_FLAG | HookFlags.AFTER_SWAP_FLAG;
    uint160 constant LOW_FLAGS = uint160((1 << 12) | (1 << 7) | (1 << 6) | (1 << 3));
    uint160 constant LOW_MASK = uint160((1 << 14) - 1);

    function isValidHookAddress(address addr) internal pure returns (bool) {
        uint160 a = uint160(addr);
        return (a & HIGH_FLAGS) == HIGH_FLAGS && (a & LOW_MASK) == LOW_FLAGS;
    }

    function computeAddress(address deployer, bytes32 salt, bytes memory creationCode, bytes memory constructorArgs)
        internal
        pure
        returns (address)
    {
        bytes32 initCodeHash = keccak256(abi.encodePacked(creationCode, constructorArgs));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash)))));
    }

    function find(address deployer, bytes memory creationCode, bytes memory constructorArgs)
        internal
        view
        returns (address hookAddress, bytes32 salt)
    {
        bytes32 initCodeHash = keccak256(abi.encodePacked(creationCode, constructorArgs));
        for (uint256 i = 1; i < 10_000_000; i++) {
            salt = bytes32(i);
            hookAddress =
                address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash)))));
            if (isValidHookAddress(hookAddress) && hookAddress.code.length == 0) {
                return (hookAddress, salt);
            }
        }
        revert("HookMiner: salt not found");
    }
}
