// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

import {EndToEndBase} from "./EndToEndBase.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract MappingFuzzTest is EndToEndBase {
    function _priceWad(int24 tick) internal pure returns (uint256) {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(tick);
        uint256 priceQ96 = FullMath.mulDiv(uint256(sqrtP), uint256(sqrtP), uint256(1) << 96);
        return FullMath.mulDiv(priceQ96, 1e18, uint256(1) << 96);
    }

    function _widenedFactor(int24 buyWidth, int24 sellWidth) internal pure returns (uint256) {
        int24 diff = buyWidth >= sellWidth ? buyWidth - sellWidth : sellWidth - buyWidth;
        if (diff == 0) return 1e18;
        uint256 exponentWad = (uint256(uint24(diff)) * 1e18) / 2;
        return uint256(FixedPointMathLib.powWad(int256(1_000_100_000_000_000_000), int256(exponentWad)));
    }

    function _bounds(uint256 pLow, uint256 pHigh, uint16 edgeBps, uint8 spacingIdx, bool lowUp)
        internal
        returns (uint256 effX18, uint256 loWad, uint256 hiWad)
    {
        pLow = bound(pLow, 1_000, 1_000_000);
        pHigh = bound(pHigh, (pLow * 12_000 + 9_999) / 10_000, pLow * 5);
        edgeBps = uint16(bound(edgeBps, 1, 200));
        int24[4] memory spacings = [int24(10), int24(60), int24(120), int24(200)];
        int24 spacing = spacings[spacingIdx % 4];
        _setUpPoolAt(pLow, pHigh, edgeBps, spacing);

        if (lowUp) {
            _addBuyBand(_buyLiq(50_000 ether));
            _swap(true, -int256(1e30), TickMath.getSqrtPriceAtTick(buyLower));
            (uint24 fee, BalanceDelta delta) =
                _swapAndMeasure(false, -int256(1e30), TickMath.getSqrtPriceAtTick(buyUpper));
            assertEq(fee, BandTicks.calibratedFeePips(buyLower, buyUpper, sellLower, sellUpper));
            uint256 token0Out = uint256(int256(delta.amount0()));
            uint256 token1In = uint256(-int256(delta.amount1()));
            effX18 = (token1In * 1e18) / token0Out;
            loWad = _priceWad(sellLower);
            hiWad = _priceWad(sellUpper);
        } else {
            _addSellBand(_sellLiq(5 ether));
            _swap(false, -int256(1e30), TickMath.getSqrtPriceAtTick(sellUpper));
            (uint24 fee, BalanceDelta delta) =
                _swapAndMeasure(true, -int256(1e30), TickMath.getSqrtPriceAtTick(sellLower));
            assertEq(fee, BandTicks.calibratedFeePips(buyLower, buyUpper, sellLower, sellUpper));
            uint256 token0In = uint256(-int256(delta.amount0()));
            uint256 token1Out = uint256(int256(delta.amount1()));
            effX18 = (token1Out * 1e18) / token0In;
            loWad = _priceWad(buyLower);
            hiWad = _priceWad(buyUpper);
        }
    }

    function testFuzz_mapping_fullTraversal(
        uint256 pLow,
        uint256 pHigh,
        uint16 edgeBps,
        uint8 spacingIdx,
        bool lowUp
    ) public {
        (uint256 effX18, uint256 loWad, uint256 hiWad) =
            _bounds(pLow, pHigh, edgeBps, spacingIdx, lowUp);
        uint256 expectedWad = lowUp
            ? FullMath.mulDiv(uint256(BandTicks.anchorQ96(sellLower, sellUpper)), 1e18, uint256(1) << 96)
            : FullMath.mulDiv(uint256(BandTicks.anchorQ96(buyLower, buyUpper)), 1e18, uint256(1) << 96);
        assertApproxEqRel(effX18, expectedWad, 0.000005e18, "full traversal effective ~ opposite anchor");
        assertGt(expectedWad, loWad);
        assertLt(expectedWad, hiWad);
    }

    function testFuzz_mapping_partialWithinWidenedBand(
        uint256 pLow,
        uint256 pHigh,
        uint16 edgeBps,
        uint8 spacingIdx,
        uint64 endFracRaw,
        bool lowUp
    ) public {
        uint256 endFrac = bound(uint256(endFracRaw), 0.05e18, 0.95e18);
        pLow = bound(pLow, 1_000, 1_000_000);
        pHigh = bound(pHigh, (pLow * 12_000 + 9_999) / 10_000, pLow * 5);
        edgeBps = uint16(bound(edgeBps, 1, 200));
        int24[4] memory spacings = [int24(10), int24(60), int24(120), int24(200)];
        int24 spacing = spacings[spacingIdx % 4];
        _setUpPoolAt(pLow, pHigh, edgeBps, spacing);

        uint24 cal = BandTicks.calibratedFeePips(buyLower, buyUpper, sellLower, sellUpper);
        uint256 factor = _widenedFactor(buyUpper - buyLower, sellUpper - sellLower);
        uint256 effX18;
        uint256 loWad;
        uint256 hiWad;

        if (lowUp) {
            _addBuyBand(_buyLiq(50_000 ether));
            _swap(true, -int256(1e30), TickMath.getSqrtPriceAtTick(buyLower));
            uint160 start = TickMath.getSqrtPriceAtTick(buyLower);
            uint160 end = uint160(
                uint256(start)
                    + ((uint256(TickMath.getSqrtPriceAtTick(buyUpper)) - uint256(start)) * endFrac) / 1e18
            );
            (uint24 fee, BalanceDelta delta) = _swapAndMeasure(false, -int256(1e30), end);
            assertEq(fee, cal);
            uint256 token0Out = uint256(int256(delta.amount0()));
            uint256 token1In = uint256(-int256(delta.amount1()));
            effX18 = (token1In * 1e18) / token0Out;
            loWad = _priceWad(sellLower);
            hiWad = _priceWad(sellUpper);
        } else {
            _addSellBand(_sellLiq(5 ether));
            _swap(false, -int256(1e30), TickMath.getSqrtPriceAtTick(sellUpper));
            uint160 start = TickMath.getSqrtPriceAtTick(sellUpper);
            uint160 end = uint160(
                uint256(start)
                    - ((uint256(start) - uint256(TickMath.getSqrtPriceAtTick(sellLower))) * endFrac) / 1e18
            );
            (uint24 fee, BalanceDelta delta) = _swapAndMeasure(true, -int256(1e30), end);
            assertEq(fee, cal);
            uint256 token0In = uint256(-int256(delta.amount0()));
            uint256 token1Out = uint256(int256(delta.amount1()));
            effX18 = (token1Out * 1e18) / token0In;
            loWad = _priceWad(buyLower);
            hiWad = _priceWad(buyUpper);
        }

        assertGe(effX18, (loWad * 1e18) / factor, "partial effective not below widened lower edge");
        assertLe(effX18, (hiWad * factor) / 1e18, "partial effective not above widened upper edge");
    }
}
