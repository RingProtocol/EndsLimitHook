// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract CalibrationTest is Test {
    function bandsExternal(uint256 pLow, uint256 pHigh, uint16 edgeBps, int24 spacing)
        external
        pure
        returns (int24, int24, int24, int24, uint160)
    {
        return BandTicks.bandsFromRange(pLow, pHigh, edgeBps, spacing);
    }

    function sqrtExternal(uint256 price) external pure returns (uint160) {
        return BandTicks.sqrtPriceFromHuman(price);
    }

    function test_workedExample_feeAndTicks() public pure {
        (int24 bl, int24 bu, int24 sl, int24 su, uint160 initSqrt) =
            BandTicks.bandsFromRange(2500, 3500, 200, 60);
        assertEq(bl, 78240);
        assertEq(bu, 78420);
        assertEq(sl, 81360);
        assertEq(su, 81600);
        assertEq(initSqrt, TickMath.getSqrtPriceAtTick(bu));
        assertEq(BandTicks.calibratedFeePips(bl, bu, sl, su), 270200);
    }

    function test_lowPrice_tinyRange_q96AnchorsNonZero() public pure {
        (int24 bl, int24 bu, int24 sl, int24 su,) = BandTicks.bandsFromRange(100, 200, 200, 60);
        uint160 buyAnchor = BandTicks.anchorQ96(bl, bu);
        uint160 sellAnchor = BandTicks.anchorQ96(sl, su);
        assertGt(buyAnchor, 0);
        assertGt(sellAnchor, buyAnchor);
        uint24 fee = BandTicks.calibratedFeePips(bl, bu, sl, su);
        assertGt(fee, 0);
        assertLe(fee, 900_000);
        uint256 exactFee =
            1_000_000 - FullMath.mulDiv(uint256(buyAnchor), 1_000_000, uint256(sellAnchor));
        assertEq(uint256(fee), exactFee);
    }

    function test_lowRawPrice_negativeTicks_q96AnchorsExact() public pure {
        // Tiny raw token1/token0 prices (low-decimal quote) sit at negative ticks.
        int24 bl = -200_000;
        int24 bu = -199_800;
        int24 sl = -180_000;
        int24 su = -179_800;
        uint160 buyAnchor = BandTicks.anchorQ96(bl, bu);
        uint160 sellAnchor = BandTicks.anchorQ96(sl, su);
        assertGt(buyAnchor, 0);
        assertGt(sellAnchor, buyAnchor);
        uint24 fee = BandTicks.calibratedFeePips(bl, bu, sl, su);
        uint256 exactFee =
            1_000_000 - FullMath.mulDiv(uint256(buyAnchor), 1_000_000, uint256(sellAnchor));
        assertEq(uint256(fee), exactFee);
        assertLe(fee, 900_000);
    }

    function test_sqrtPriceFromHuman_rejectsOverflow() public {
        vm.expectRevert("price too high");
        this.sqrtExternal(uint256(1) << 64);
    }

    function test_bandsFromRange_strictOrdering_requiresPositiveMidBand() public {
        vm.expectRevert(BandTicks.BandOrder.selector);
        this.bandsExternal(2500, 3500, 200, 3000);
    }

    function testFuzz_calibrationBounds(uint256 pLow, uint256 pHigh, uint16 edgeBps, uint8 spacingIdx)
        public
        pure
    {
        pLow = bound(pLow, 1_000, 1_000_000);
        pHigh = bound(pHigh, (pLow * 12_000 + 9_999) / 10_000, pLow * 5);
        edgeBps = uint16(bound(edgeBps, 1, 200));
        int24[4] memory spacings = [int24(10), int24(60), int24(120), int24(200)];
        int24 spacing = spacings[spacingIdx % 4];

        (int24 bl, int24 bu, int24 sl, int24 su,) = BandTicks.bandsFromRange(pLow, pHigh, edgeBps, spacing);
        assertLt(bl, bu);
        assertLt(bu, sl);
        assertLt(sl, su);

        uint160 buyAnchor = BandTicks.anchorQ96(bl, bu);
        uint160 sellAnchor = BandTicks.anchorQ96(sl, su);
        assertGt(buyAnchor, 0);
        assertGt(sellAnchor, buyAnchor);

        uint24 fee = BandTicks.calibratedFeePips(bl, bu, sl, su);
        assertGt(fee, 0);
        assertLe(fee, 900_000);
        uint256 exactFee =
            1_000_000 - FullMath.mulDiv(uint256(buyAnchor), 1_000_000, uint256(sellAnchor));
        assertEq(uint256(fee), exactFee);
    }
}
