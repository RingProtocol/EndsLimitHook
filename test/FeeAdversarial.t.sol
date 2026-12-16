// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {EndToEndBase} from "./EndToEndBase.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract FeeAdversarialTest is EndToEndBase {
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

    function test_boundaryFlip_victimPaysCalibratedAfterTinyNudge() public {
        _addBuyBand(_buyLiq(50_000 ether));
        _addSellBand(_sellLiq(5 ether));

        _swap(true, -int256(1e30), _pBuyUpper() - 1);
        assertEq(_slotSqrt(), _pBuyUpper() - 1);

        (uint24 fee,) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());
        assertEq(fee, calFee, "nudge flips whole victim swap fee");
    }

    function test_boundaryFlip_splitExposesOnlySliver() public {
        _addBuyBand(_buyLiq(50_000 ether));
        _addSellBand(_sellLiq(5 ether));

        _swap(true, -int256(1e30), _pBuyUpper() - 1);
        assertEq(_slotSqrt(), _pBuyUpper() - 1);

        (uint24 feeA, BalanceDelta deltaA) = _swapAndMeasure(false, -int256(1e30), _pBuyUpper());
        assertEq(feeA, calFee, "swap A pays calibrated but stops at boundary");
        assertEq(_slotSqrt(), _pBuyUpper());
        uint256 quoteSpentA = uint256(-int256(deltaA.amount1()));

        (uint24 feeB, BalanceDelta deltaB) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());
        assertEq(feeB, NORMAL_FEE_PIPS, "swap B starts at boundary and pays normal");
        uint256 quoteSpentB = uint256(-int256(deltaB.amount1()));

        assertLt(quoteSpentA, 1e12, "swap A overcharge base is only the sliver");
        assertGt(quoteSpentB, 1e18, "swap B carries the bulk at normal fee");
    }

    function test_jitLpCapturesCalibratedFeeAfterFlip() public {
        _addBuyBand(_buyLiq(50_000 ether));

        uint128 jitLiq = _sellLiq(5 ether);
        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: sellLower,
                tickUpper: sellUpper,
                liquidityDelta: int256(uint256(jitLiq)),
                salt: bytes32("JIT")
            }),
            ""
        );

        (uint256 growth0Before, uint256 growth1Before) =
            manager.getFeeGrowthInside(endsKey.toId(), sellLower, sellUpper);

        _swap(true, -int256(1e30), _pBuyUpper() - 1);

        (uint24 victimFee,) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());
        assertEq(victimFee, calFee, "victim overcharged by flip");

        (uint256 growth0After, uint256 growth1After) =
            manager.getFeeGrowthInside(endsKey.toId(), sellLower, sellUpper);
        growth0After;
        growth0Before;
        uint256 feeGrowthDelta1 = growth1After - growth1Before;
        uint256 jitFee1 = FullMath.mulDiv(jitLiq, feeGrowthDelta1, uint256(1) << 128);
        assertGt(jitFee1, 0, "JIT LP captured token1 fees");

        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: sellLower,
                tickUpper: sellUpper,
                liquidityDelta: -int256(uint256(jitLiq)),
                salt: bytes32("JIT")
            }),
            ""
        );
        uint128 jitLiqAfter;
        (jitLiqAfter,,) = manager.getPositionInfo(
            endsKey.toId(), address(modifyLiquidityRouter), sellLower, sellUpper, bytes32("JIT")
        );
        assertEq(jitLiqAfter, 0);
    }

    function test_protocolFee_appliedOnTopOfOverride() public {
        _addBuyBand(_buyLiq(20_000 ether));
        PoolManager pm = PoolManager(address(manager));
        pm.setProtocolFeeController(address(this));
        pm.setProtocolFee(endsKey, uint24(500 | (500 << 12)));

        _swap(true, -int256(1e30), _pBuyLower());
        (uint24 fee,) = _swapAndMeasure(false, -int256(1e30), _pSellUpper());

        uint24 expected = 500 + calFee - uint24((uint256(500) * uint256(calFee)) / 1_000_000);
        assertEq(fee, expected, "Swap event fee = combined protocol + LP calibrated");
    }
}
