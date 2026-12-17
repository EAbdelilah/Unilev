// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {EswapSolverVault} from "./EswapSolverVault.sol";

/// @title EswapSolverVaultFactory
/// @notice Deploys one ERC-4626 solver credit vault per debt asset.
contract EswapSolverVaultFactory is Ownable2Step {
    mapping(address => address) public vaultForAsset;
    address[] public allVaults;

    event VaultCreated(address indexed asset, address indexed vault, string name, string symbol);

    error VaultAlreadyExists(address asset, address vault);
    error ZeroAddress();
    error VaultNotFound();

    constructor(address initialOwner) Ownable(initialOwner) {}

    function vaultCount() external view returns (uint256) {
        return allVaults.length;
    }

    function getVault(address asset) external view returns (address) {
        return vaultForAsset[asset];
    }

    function createVault(address asset, string calldata name_, string calldata symbol_)
        external
        onlyOwner
        returns (address vault)
    {
        if (asset == address(0)) revert ZeroAddress();
        address existing = vaultForAsset[asset];
        if (existing != address(0)) revert VaultAlreadyExists(asset, existing);

        vault = address(new EswapSolverVault(IERC20(asset), name_, symbol_, owner()));
        vaultForAsset[asset] = vault;
        allVaults.push(vault);
        emit VaultCreated(asset, vault, name_, symbol_);
    }

    /// @notice Convenience helper for common naming.
    function createVaultDefault(address asset) external onlyOwner returns (address vault) {
        if (asset == address(0)) revert ZeroAddress();
        address existing = vaultForAsset[asset];
        if (existing != address(0)) revert VaultAlreadyExists(asset, existing);
        string memory sym = ERC20(asset).symbol();
        string memory name_ = string.concat("Eswap Solver ", sym);
        string memory symbol_ = string.concat("esv", sym);
        vault = address(new EswapSolverVault(IERC20(asset), name_, symbol_, owner()));
        vaultForAsset[asset] = vault;
        allVaults.push(vault);
        emit VaultCreated(asset, vault, name_, symbol_);
    }
}
