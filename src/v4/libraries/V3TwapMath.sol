// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IUniswapV3Pool} from "../../interfaces/IUniswapV3.sol";
import {FullMath} from "../../../lib/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "./TickMath.sol";

/**
 * @title V3TwapMath
 * @notice Uniswap V3 TWAP pricing helpers shared by the Unichain DEX-TWAP oracles.
 * @dev Extracted so the USDC/USD and ETH/USD adapters cannot drift apart: both
 *      must derive the WETH/USDC ratio with byte-identical arithmetic, otherwise a
 *      change to one silently desynchronises the pair.
 *
 *      The price is recovered the way Uniswap's periphery `consult` does it:
 *      `observe` returns *tick cumulatives* (its second return value is a
 *      liquidity-weighted time counter, NOT a price), so the mean tick over the
 *      window is differenced, divided by elapsed seconds, and converted back to a
 *      sqrt ratio with TickMath.
 *
 *      [AUDIT S12-04] The helper also reports the timestamp of the newest pool
 *      observation it used. A TWAP over a quiet pool is an extrapolation of the
 *      last trade, so an honest age is what lets `PriceFeed`'s staleness bound
 *      fire instead of the adapter fabricating `block.timestamp`. Observation
 *      reads and `observe` are both guarded: a pool without enough history
 *      (`OLD`) or one that returns garbage yields (0, 0) => fail closed.
 *
 *      Ordering is auto-detected from the pool's `token0`/`token1` against the
 *      supplied `usdc`/`weth`. Unichain's USDC/WETH pool is token0=USDC /
 *      token1=WETH, but Base's deepest pool is token0=WETH/token1=USDC (WETH
 *      sorts lower), so a single orientation cannot be assumed cross-chain.
 */
library V3TwapMath {
    /// @dev Q64.96 fixed-point constant used by Uniswap V3.
    uint256 internal constant Q96 = 1 << 96;

    /// @notice Amount of USDC (18-dec) per 1 WETH, from the pool's TWAP.
    /// @dev Works for either pool orientation: token0=USDC/token1=WETH (Unichain)
    ///      or token0=WETH/token1=USDC (Base). `usdc`/`weth` identify which of the
    ///      pool's tokens is which; a pool that is not exactly {usdc, weth} returns 0.
    /// @return 0 if the observation window is unavailable or degenerate.
    function consultUsdcPerWeth18(address pool, uint32 window, address usdc, address weth)
        internal
        view
        returns (uint256)
    {
        return _consultPrice(pool, window, usdc, weth);
    }

    /// @notice Same price as {consultUsdcPerWeth18} plus the age source.
    /// @return price18  USDC (18-dec) per 1 WETH, or 0 when unavailable.
    /// @return lastObsTs Timestamp of the newest pool observation the TWAP leans
    ///                   on (the last price-moving write), or 0 when unavailable.
    function consultUsdcPerWeth18WithTimestamp(address pool, uint32 window, address usdc, address weth)
        internal
        view
        returns (uint256 price18, uint256 lastObsTs)
    {
        price18 = _consultPrice(pool, window, usdc, weth);
        if (price18 == 0) return (0, 0);
        lastObsTs = lastObservationTimestamp(pool);
        if (lastObsTs == 0 || lastObsTs > block.timestamp) return (0, 0);
    }

    /// @notice Timestamp of the newest observation in the pool's oracle buffer.
    /// @dev `slot0().observationIndex` points at the most recently written
    ///      observation, so its `blockTimestamp` is when the pool last moved
    ///      (or when its oracle was last touched). Returns 0 if the pool reverts
    ///      or reports a zero timestamp, which the callers treat as "no price".
    ///      A pool whose cardinality is 1 never writes again after creation; its
    ///      timestamp is then the pool's creation time, and the staleness bound in
    ///      `PriceFeed` correctly rejects a TWAP extrapolated from it.
    function lastObservationTimestamp(address pool) internal view returns (uint256) {
        IUniswapV3Pool p = IUniswapV3Pool(pool);
        try p.slot0() returns (uint160, int24, uint16 observationIndex, uint16, uint16, uint8, bool) {
            try p.observations(observationIndex) returns (uint32 blockTimestamp, int56, uint160, bool) {
                return uint256(blockTimestamp);
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    /// @dev Core TWAP derivation. Never reverts on a pool that lacks history:
    ///      `observe` reverts `OLD` when the requested window predates the oldest
    ///      observation, and that must be a "no price" signal, not a liveness bug
    ///      that bricks every position read.
    function _consultPrice(address pool, uint32 window, address usdc, address weth) private view returns (uint256) {
        IUniswapV3Pool p = IUniswapV3Pool(pool);

        address t0 = p.token0();
        address t1 = p.token1();
        bool canonical = t0 == usdc && t1 == weth;
        bool reversed = t0 == weth && t1 == usdc;
        if (!canonical && !reversed) return 0;

        uint32[] memory ago = new uint32[](2);
        ago[0] = window;
        ago[1] = 0;
        int56[] memory tickCumulatives;
        try p.observe(ago) returns (int56[] memory ticks, uint160[] memory) {
            tickCumulatives = ticks;
        } catch {
            return 0;
        }

        uint56 elapsed = uint56(window);
        if (elapsed == 0) return 0;

        int56 tickCumulative = tickCumulatives[1] - tickCumulatives[0];
        int24 meanTick = int24(tickCumulative / int56(elapsed));
        if (meanTick == type(int24).min || meanTick == type(int24).max) return 0;

        uint256 sqrtPriceX96 = uint256(TickMath.getSqrtRatioAtTick(meanTick));
        if (sqrtPriceX96 == 0) return 0;

        if (canonical) {
            // token0=USDC (6dp), token1=WETH (18dp). The V3 invariant gives
            // S^2 = WETH-per-USDC * 10^(dec1 - dec0) = * 1e12, so
            // USDC-per-WETH = 1e30 / S^2 as an 18-dec quantity.
            //
            // Do NOT normalise with `sqrtPriceX96 / Q96` first: that floors the
            // Q64.96 value and discards significant digits, injecting a real error
            // straight into collateral valuation. Folding both Q96 divisions into
            // two mulDiv steps keeps full 256-bit precision; each intermediate
            // stays well under 2^256 (7.9e58 and 4.1e54 respectively).
            uint256 inner = FullMath.mulDiv(1e30, Q96, sqrtPriceX96);
            if (inner == 0) return 0;
            return FullMath.mulDiv(inner, Q96, sqrtPriceX96);
        }

        // reversed: token0=WETH (18dp), token1=USDC (6dp), so
        // S^2 = price * 2^192 = (USDC_raw/WETH_raw) * 2^192 and
        // USDC-per-WETH = S^2 * 1e30 / 2^192 as an 18-dec quantity. The numerator
        // is built through a 512-bit mulDiv so S^2 * 1e30 cannot overflow.
        uint256 sqrtSquaredX192 = FullMath.mulDiv(sqrtPriceX96, sqrtPriceX96, 1);
        return FullMath.mulDiv(sqrtSquaredX192, 1e30, 1 << 192);
    }
}
