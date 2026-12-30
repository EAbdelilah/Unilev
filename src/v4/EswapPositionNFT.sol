// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title EswapPositionNFT
/// @notice ERC-721 ownership token for V5 margin positions. One token == one positionId.
/// @dev Mint/burn authority is the hook (set once by owner). New deployment (V5).
contract EswapPositionNFT is ERC721, Ownable {
    error NotHook();
    error HookAlreadySet();

    address public hook;

    constructor() ERC721("Eswap V5 Position", "ESWAP-POS") Ownable(msg.sender) {}

    function setHook(address _hook) external onlyOwner {
        if (_hook == address(0)) revert HookAlreadySet();
        if (hook != address(0)) revert HookAlreadySet();
        hook = _hook;
    }

    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    function mint(address to, uint256 positionId) external onlyHook {
        _mint(to, positionId);
    }

    function burn(uint256 positionId) external onlyHook {
        _burn(positionId);
    }

    function exists(uint256 positionId) external view returns (bool) {
        return _ownerOf(positionId) != address(0);
    }

    /// @dev V5 positions are non-transferable: accounting/claims are keyed by pos.trader.
    ///      Mint (from==0) and burn (to==0) remain allowed.
    function _update(address to, uint256 tokenId, address auth) internal override returns (address) {
        address from = _ownerOf(tokenId);
        if (from != address(0) && to != address(0)) revert NotHook();
        return super._update(to, tokenId, auth);
    }
}
