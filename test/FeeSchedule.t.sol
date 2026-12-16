// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

import {EndToEndBase} from "./EndToEndBase.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract FeeScheduleTest is EndToEndBase {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    uint24 internal calFee;

    function setUp() public {
        _setUpPool(2500, 3500);
        calFee = BandTicks.calibratedFeePips(buyLower, buyUpper, sellLower, sellUpper);
    }

    function _pBuyLower() internal view returns (uint160) {
        return TickMath.getSqrtPriceAtTick(buyLower);
    }

    function _pBuyUpper() internal view returns (uint160) {
        return TickMath.getSqrtPriceAtTick(buyUpper);
    }

    function _pSellLower() internal view returns (uint160) {
        return TickMath.getSqrtPriceAtTick(sellLower);
    }

    function _pSellUpper() internal view returns (uint160) {
        return TickMath.getSqrtPriceAtTick(sellUpper);
    }

    function _reachPreemptedBuyUpperBoundary() internal {
        _addBuyBand(_buyLiq(50_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pBuyUpper() + 1);
        _swap(true, -int256(1e30), _pBuyUpper());
        assertEq(_slotSqrt(), _pBuyUpper());
        assertEq(_slotTick(), buyUpper - 1);
    }

    function _reachPreemptedSellLowerBoundary() internal {
        _addBuyBand(_buyLiq(50_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pSellUpper());
        assertEq(_slotSqrt(), _pSellUpper());
        assertEq(_slotTick(), sellUpper);
        _swap(true, -int256(1e30), _pSellLower());
        assertEq(_slotSqrt(), _pSellLower());
        assertEq(_slotTick(), sellLower - 1);
    }

    function test_feeMatrix_boundariesAndBands() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _addSellBand(_sellLiq(5 ether));

        assertEq(_slotSqrt(), _pBuyUpper());
        assertEq(_slotTick(), buyUpper);

        (uint24 feeDownFromInit,) = _swapAndMeasure(true, -int256(1e30), _pBuyLower());
        assertEq(feeDownFromInit, NORMAL_FEE_PIPS, "down from buyUpper boundary normal");
        assertEq(_slotSqrt(), _pBuyLower());
        assertEq(_slotTick(), buyLower - 1);

        (uint24 feeUpFromBelow,) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(feeUpFromBelow, calFee, "up from below buyLower calibrated");
        assertEq(_slotSqrt(), _pBuyUpper());
        assertEq(_slotTick(), buyUpper);

        (uint24 feeUpAtBoundary,) = _swapAndMeasure(false, -int256(1e30), _pSellLower());
        assertEq(feeUpAtBoundary, NORMAL_FEE_PIPS, "up from buyUpper boundary normal");
        assertEq(_slotSqrt(), _pSellLower());

        (uint24 feeDownAtSellBoundary,) = _swapAndMeasure(true, -int256(1e30), _pBuyLower());
        assertEq(feeDownAtSellBoundary, NORMAL_FEE_PIPS, "down from sellLower boundary normal");
        assertEq(_slotSqrt(), _pBuyLower());

        (uint24 feeUpIntoHigh,) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());
        assertEq(feeUpIntoHigh, calFee, "up from buyLower calibrated across all zones");
        assertEq(_slotSqrt(), _pSellUpper());

        (uint24 feeDownFromHigh,) = _swapAndMeasure(true, -int256(1e30), _pSellLower());
        assertEq(feeDownFromHigh, calFee, "down from inside sell band calibrated");
        assertEq(_slotSqrt(), _pSellLower());
        assertEq(_slotTick(), sellLower - 1);

        (uint24 feeUpFromSellBoundary,) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());
        assertEq(feeUpFromSellBoundary, NORMAL_FEE_PIPS, "up from sellLower boundary normal");
    }

    function test_preemptedBuyUpperBoundary_upIsNormal() public {
        _reachPreemptedBuyUpperBoundary();
        (uint24 fee,) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper() + 1);
        assertEq(fee, NORMAL_FEE_PIPS, "sqrt==buyUpperSqrt upward normal");
    }

    function test_preemptedBuyUpperBoundary_downIsNormal() public {
        _reachPreemptedBuyUpperBoundary();
        (uint24 fee,) = _swapAndMeasure(true, -int256(1e30), _pBuyLower());
        assertEq(fee, NORMAL_FEE_PIPS, "sqrt==buyUpperSqrt downward normal");
    }

    function test_preemptedSellLowerBoundary_upIsNormal() public {
        _reachPreemptedSellLowerBoundary();
        (uint24 fee,) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());
        assertEq(fee, NORMAL_FEE_PIPS, "sqrt==sellLowerSqrt upward normal");
    }

    function test_preemptedSellLowerBoundary_downIsNormal() public {
        _reachPreemptedSellLowerBoundary();
        (uint24 fee,) = _swapAndMeasure(true, -int256(1e30), _pBuyLower());
        assertEq(fee, NORMAL_FEE_PIPS, "sqrt==sellLowerSqrt downward normal");
    }

    function test_oneWeiInside_lowBand_upCalibrated() public {
        _addBuyBand(_buyLiq(50_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pBuyUpper() + 1);
        _swap(true, -int256(1e30), _pBuyUpper() - 1);
        assertEq(_slotSqrt(), _pBuyUpper() - 1);
        (uint24 fee,) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(fee, calFee, "sqrt=buyUpperSqrt-1 upward calibrated");
    }

    function test_oneWeiInside_sellBand_downCalibrated() public {
        _addBuyBand(_buyLiq(50_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pSellLower() + 1);
        assertEq(_slotSqrt(), _pSellLower() + 1);
        (uint24 fee,) = _swapAndMeasure(true, -int256(1e30), _pSellLower());
        assertEq(fee, calFee, "sqrt=sellLowerSqrt+1 downward calibrated");
    }

    function test_noBypass_parkedBelowBuyLower_upStillCalibrated() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _swap(true, -int256(1e30), _pBuyLower() - 1);
        assertEq(_slotSqrt(), _pBuyLower() - 1);
        (uint24 fee,) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(fee, calFee, "up from below buyLower calibrated");
    }

    function test_noBypass_parkedAboveSellUpper_downStillCalibrated() public {
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pSellUpper() + 1);
        assertEq(_slotSqrt(), _pSellUpper() + 1);
        (uint24 fee,) = _swapAndMeasure(true, -int256(1e30), _pSellLower());
        assertEq(fee, calFee, "down from above sellUpper calibrated");
    }

    function test_singleSwapOvercharge_calibratedAcrossZones() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(true, -int256(1e30), _pBuyLower());
        (uint24 fee,) = _swapAndMeasure(false, -int256(1e30), _pSellLower());
        assertEq(fee, calFee, "one swap from below buyUpper pays calibrated across low+mid");
    }

    function test_splitLowUp_secondSwapNormal() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(true, -int256(1e30), _pBuyLower());

        (uint24 feeA,) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(feeA, calFee, "split A starts below buyUpper");
        assertEq(_slotSqrt(), _pBuyUpper());

        (uint24 feeB,) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());
        assertEq(feeB, NORMAL_FEE_PIPS, "split B starts at buyUpper boundary");
    }

    function test_splitHighDown_secondSwapNormal() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pSellUpper());
        assertEq(_slotSqrt(), _pSellUpper());

        (uint24 feeA,) = _swapAndMeasure(true, -int256(1e30), _pSellLower());
        assertEq(feeA, calFee, "split A starts above sellLower");
        assertEq(_slotSqrt(), _pSellLower());

        (uint24 feeB,) = _swapAndMeasure(true, -int256(1e30), _pBuyLower());
        assertEq(feeB, NORMAL_FEE_PIPS, "split B starts at sellLower boundary");
    }

    function test_splitLimitEqualsCurrentReverts() public {
        _addBuyBand(_buyLiq(20_000 ether));
        assertEq(_slotSqrt(), _pBuyUpper());
        vm.expectRevert();
        _swap(false, -int256(1e18), _pBuyUpper());
    }

    function test_exhaustedSwapA_recheckKeepsCalibrated() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _swap(true, -int256(1e30), _pBuyLower());

        (uint24 feeA,) = _swapAndMeasure(false, -int256(1e15), _pBuyUpper());
        assertEq(feeA, calFee, "swap A starts below buyUpper");
        assertLt(_slotSqrt(), _pBuyUpper(), "swap A did not reach boundary");

        (uint24 feeB,) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(feeB, calFee, "swap B still starts below buyUpper");
        assertEq(_slotSqrt(), _pBuyUpper());
    }

    function test_exactOut_calibratedFee() public {
        _addBuyBand(_buyLiq(50_000 ether));
        _addSellBand(_sellLiq(5 ether));
        _swap(true, -int256(1e30), _pBuyLower());
        (uint24 fee, BalanceDelta delta) = _swapAndMeasure(false, int256(1e15), _pBuyUpper());
        assertEq(fee, calFee, "exact-out from below buyUpper calibrated");

        uint256 token0Out = uint256(int256(delta.amount0()));
        uint256 token1In = uint256(-int256(delta.amount1()));
        uint256 effX18 = (token1In * 1e18) / token0Out;
        uint256 lowEdge = BandTicks.humanFromTick(sellLower) * 1e18;
        uint256 highEdge = BandTicks.humanFromTick(sellUpper) * 1e18;
        assertGt(effX18, (lowEdge * 99) / 100, "exact-out effective above widened sellLower");
        assertLt(effX18, (highEdge * 101) / 100, "exact-out effective below widened sellUpper");
    }

    function test_exactOut_highDown_calibratedFeeAndBand() public {
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pSellUpper());
        (uint24 fee, BalanceDelta delta) = _swapAndMeasure(true, int256(1e15), _pSellLower());
        assertEq(fee, calFee, "exact-out from above sellLower calibrated");

        uint256 token0In = uint256(-int256(delta.amount0()));
        uint256 token1Out = uint256(int256(delta.amount1()));
        uint256 effX18 = (token1Out * 1e18) / token0In;
        uint256 lowEdge = BandTicks.humanFromTick(buyLower) * 1e18;
        uint256 highEdge = BandTicks.humanFromTick(buyUpper) * 1e18;
        assertGt(effX18, (lowEdge * 99) / 100, "exact-out effective above widened buyLower");
        assertLt(effX18, (highEdge * 101) / 100, "exact-out effective below widened buyUpper");
    }

    function test_overrideAlwaysApplied_storedLpFeeZero() public {
        _addBuyBand(_buyLiq(20_000 ether));
        uint24 storedLpFee;
        (,,, storedLpFee) = manager.getSlot0(endsKey.toId());
        assertEq(storedLpFee, 0, "dynamic pool stored initial fee is 0");

        (uint24 feeNormal,) = _swapAndMeasure(true, -int256(1e30), _pBuyLower());
        assertEq(feeNormal, NORMAL_FEE_PIPS, "override normal nonzero");

        (uint24 feeCal,) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(feeCal, calFee, "override calibrated nonzero");
    }

    function test_fullTraversal_lowUp_effectivePriceEqualsSellAnchor() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _swap(true, -int256(1e30), _pBuyLower());

        (uint24 fee, BalanceDelta delta) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(fee, calFee);

        uint256 token0Out = uint256(int256(delta.amount0()));
        uint256 token1In = uint256(-int256(delta.amount1()));
        uint256 effectivePriceX18 = (token1In * 1e18) / token0Out;
        uint256 expectedX18 =
            (uint256(BandTicks.anchorQ96(sellLower, sellUpper)) * 1e18) / (uint256(1) << 96);
        assertApproxEqRel(effectivePriceX18, expectedX18, 0.01e18, "low-up effective ~ sell anchor");
    }

    function test_fullTraversal_highDown_effectivePriceEqualsBuyAnchor() public {
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pSellUpper());

        (uint24 fee, BalanceDelta delta) = _swapAndMeasure(true, -int256(1e30), _pSellLower());
        assertEq(fee, calFee);

        uint256 token0In = uint256(-int256(delta.amount0()));
        uint256 token1Out = uint256(int256(delta.amount1()));
        uint256 effectivePriceX18 = (token1Out * 1e18) / token0In;
        uint256 expectedX18 =
            (uint256(BandTicks.anchorQ96(buyLower, buyUpper)) * 1e18) / (uint256(1) << 96);
        assertApproxEqRel(effectivePriceX18, expectedX18, 0.01e18, "high-down effective ~ buy anchor");
    }

    function test_partialLowUp_effectivePriceWithinWidenedSellBand() public {
        _addBuyBand(_buyLiq(20_000 ether));
        _swap(true, -int256(1e30), _pBuyLower());

        uint160 midSqrt = uint160((uint256(_pBuyLower()) + uint256(_pBuyUpper())) / 2);
        (uint24 fee, BalanceDelta delta) = _swapAndMeasure(false, -int256(1e30), midSqrt);
        assertEq(fee, calFee);

        uint256 token0Out = uint256(int256(delta.amount0()));
        uint256 token1In = uint256(-int256(delta.amount1()));
        uint256 effX18 = (token1In * 1e18) / token0Out;

        uint256 lowEdge = BandTicks.humanFromTick(sellLower) * 1e18;
        uint256 highEdge = BandTicks.humanFromTick(sellUpper) * 1e18;
        assertGt(effX18, (lowEdge * 99) / 100, "partial effective above widened sellLower");
        assertLt(effX18, (highEdge * 101) / 100, "partial effective below widened sellUpper");
    }

    function test_partialHighDown_effectivePriceWithinWidenedBuyBand() public {
        _addSellBand(_sellLiq(5 ether));
        _swap(false, -int256(1e30), _pSellUpper());

        uint160 midSqrt = uint160((uint256(_pSellLower()) + uint256(_pSellUpper())) / 2);
        (uint24 fee, BalanceDelta delta) = _swapAndMeasure(true, -int256(1e30), midSqrt);
        assertEq(fee, calFee);

        uint256 token0In = uint256(-int256(delta.amount0()));
        uint256 token1Out = uint256(int256(delta.amount1()));
        uint256 effX18 = (token1Out * 1e18) / token0In;

        uint256 lowEdge = BandTicks.humanFromTick(buyLower) * 1e18;
        uint256 highEdge = BandTicks.humanFromTick(buyUpper) * 1e18;
        assertGt(effX18, (lowEdge * 99) / 100, "partial effective above widened buyLower");
        assertLt(effX18, (highEdge * 101) / 100, "partial effective below widened buyUpper");
    }
}
