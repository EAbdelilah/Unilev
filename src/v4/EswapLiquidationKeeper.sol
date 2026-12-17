// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {PoolKey} from "./types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "./types/PoolId.sol";
import {Currency} from "./types/Currency.sol";
import {IHooks} from "./interfaces/IHooks.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {EswapMarginHook} from "./EswapMarginHook.sol";
import {EswapRouter} from "./EswapRouter.sol";

contract EswapLiquidationKeeper is Ownable {
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;

    EswapMarginHook public immutable hook;
    EswapRouter public immutable router;

    uint256 public constant MAX_WATCHES = 200;
    uint256 public slippageBps = 500; // 5%
    uint256 public constant MIN_KEEP_GAS = 900_000;

    uint256[] public watches;
    mapping(uint256 => bool) public isWatched;

    event WatchAdded(uint256 indexed positionId);
    event WatchRemoved(uint256 indexed positionId);
    event Liquidated(uint256 indexed positionId, uint256 minAmountOut);
    event LiquidateFailed(uint256 indexed positionId);
    event OracleUnavailable(uint256 indexed positionId);
    event FeesWithdrawn(address indexed token, address indexed to, uint256 amount);

    error PositionNotWatched();
    error ZeroAddress();
    error AlreadyWatched();
    error MaxWatchesReached(uint256 max);
    error NoLiquidatablePositions();
    error InsufficientBalance(uint256 requested, uint256 available);
    error PositionOracleUnavailable();

    constructor(address _hook, address _router) Ownable(msg.sender) {
        hook = EswapMarginHook(payable(_hook));
        router = EswapRouter(payable(_router));
    }

    receive() external payable {}

    function withdrawFees(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        uint256 available = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        if (amount > available) revert InsufficientBalance(amount, available);
        if (token == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "ETH transfer failed");
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
        emit FeesWithdrawn(token, to, amount);
    }

    function addWatch(uint256 positionId) external onlyOwner {
        if (isWatched[positionId]) revert AlreadyWatched();
        if (watches.length >= MAX_WATCHES) revert MaxWatchesReached(MAX_WATCHES);
        isWatched[positionId] = true;
        watches.push(positionId);
        emit WatchAdded(positionId);
    }

    function removeWatch(uint256 positionId) external onlyOwner {
        if (!isWatched[positionId]) revert PositionNotWatched();
        isWatched[positionId] = false;
        for (uint256 i = 0; i < watches.length; i++) {
            if (watches[i] == positionId) {
                watches[i] = watches[watches.length - 1];
                watches.pop();
                break;
            }
        }
        emit WatchRemoved(positionId);
    }

    function watchesLength() external view returns (uint256) { return watches.length; }

    function _position(uint256 positionId) internal view returns (EswapMarginHook.Position memory pos) {
        (PoolId poolId, address trader, uint256 collateral, uint256 borrowed, uint8 leverage, bool isLong, uint160 liqSqrtPrice, int24 tickLower, int24 tickUpper, uint128 liquidity) = hook.positions(positionId);
        pos = EswapMarginHook.Position(poolId, trader, collateral, borrowed, leverage, isLong, liqSqrtPrice, tickLower, tickUpper, liquidity);
    }

    /// @notice Conservative minAmountOut for liquidating `positionId`: the
    ///         oracle value of the collateral converted into the DEBT currency,
    ///         less `slippageBps`. Falls back to 0 (no keeper-side floor) when
    ///         the oracle cannot answer; the hook still enforces its own
    ///         MAX_UNWIND_SLIPPAGE_BPS floor.
    function quoteMinAmountOut(uint256 positionId) public view returns (uint256) {
        EswapMarginHook.Position memory pos = _position(positionId);
        if (pos.collateralAmount == 0 || pos.borrowedAmount == 0) return 0;
        if (address(hook.priceFeed()) == address(0)) return 0;
        (Currency collateralCurrency, Currency debtCurrency) = hook.positionCurrencies(positionId);
        address collateralToken = Currency.unwrap(collateralCurrency);
        address receivedToken = Currency.unwrap(debtCurrency);
        if (collateralToken == address(0) || receivedToken == address(0)) return 0;

        try hook.priceFeed().getAmountInUsd(collateralToken, pos.collateralAmount) returns (uint256 collateralUsd) {
            uint256 receivedUnit = 10 ** _decimalsOf(receivedToken);
            try hook.priceFeed().getAmountInUsd(receivedToken, receivedUnit) returns (uint256 receivedUsdPerUnit) {
                if (receivedUsdPerUnit == 0) return 0;
                uint256 expectedOut = FullMath.mulDiv(collateralUsd, receivedUnit, receivedUsdPerUnit);
                return FullMath.mulDiv(expectedOut, 10000 - slippageBps, 10000);
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    /// @dev Native ETH (address(0)) and tokens without `decimals()` default to 18.
    function _decimalsOf(address token) internal view returns (uint8) {
        if (token == address(0)) return 18;
        try IERC20Metadata(token).decimals() returns (uint8 d) {
            return d;
        } catch {
            return 18;
        }
    }

    function checkUpkeep(bytes calldata) external view returns (bool upkeepNeeded, bytes memory performData) {
        uint256[] memory ids = new uint256[](watches.length);
        uint256 n;
        for (uint256 i = 0; i < watches.length; i++) {
            uint256 id = watches[i];
            if (hook.isPositionLiquidatable(id)) {
                ids[n++] = id;
            }
        }
        if (n == 0) return (false, bytes(""));
        uint256[] memory out = new uint256[](n);
        for (uint256 i = 0; i < n; i++) out[i] = ids[i];
        return (true, abi.encode(out));
    }

    function performUpkeep(bytes calldata performData) external {
        uint256[] memory ids = abi.decode(performData, (uint256[]));
        for (uint256 i = 0; i < ids.length && gasleft() > MIN_KEEP_GAS; i++) {
            _liquidate(ids[i]);
        }
    }

    function liquidateAll() external {
        for (uint256 i = 0; i < watches.length && gasleft() > MIN_KEEP_GAS; i++) {
            uint256 id = watches[i];
            if (hook.isPositionLiquidatable(id)) _liquidate(id);
        }
    }

    function liquidate(uint256 positionId) external {
        _liquidate(positionId);
    }

    function _liquidate(uint256 positionId) internal {
        uint256 minOut = quoteMinAmountOut(positionId);
        try router.liquidate(address(hook), positionId, minOut) {
            emit Liquidated(positionId, minOut);
            if (isWatched[positionId]) {
                isWatched[positionId] = false;
                // lazy removal: leave hole
            }
        } catch {
            emit LiquidateFailed(positionId);
        }
    }
}
