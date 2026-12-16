// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {EndToEndBase} from "./EndToEndBase.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";
import {EndsLimitHook} from "../src/EndsLimitHook.sol";

contract EndsLimitTest is EndToEndBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant P_LOW = 2500;
    uint256 internal constant P_HIGH = 3500;

    uint160 internal hookNonce = 1;

    event RangeConfigured(
        PoolId indexed id,
        uint256 pLow,
        uint256 pHigh,
        uint16 edgeBps,
        uint160 initSqrtPriceX96,
        int24 buyLower,
        int24 buyUpper,
        int24 sellLower,
        int24 sellUpper,
        uint24 normalFeePips,
        uint24 calibratedFeePips
    );

    function setUp() public {
        _setUpPool(P_LOW, P_HIGH);
    }

    function _freshHook() internal returns (EndsLimitHook hk, PoolKey memory key) {
        address ha = address(uint160(HOOK_FLAGS) | (hookNonce << 20));
        hookNonce++;
        deployCodeTo("EndToEndBase.sol:EndsLimitHookHarness", abi.encode(manager, address(this)), ha);
        hk = EndsLimitHook(ha);
        key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: SPACING,
            hooks: IHooks(ha)
        });
    }

    function test_initPrice_isPLowTimesOnePlusEdge_notMid() public view {
        assertEq(BandTicks.initHumanPrice(P_LOW, EDGE_BPS), 2550);
        assertEq(initSqrt, TickMath.getSqrtPriceAtTick(buyUpper));
        assertEq(_slotTick(), buyUpper);
        assertTrue(_slotTick() < sellLower);
        console2.log("buyUpper", int256(buyUpper));
        console2.log("initTick", int256(_slotTick()));
    }

    function test_initialize_rejectsWrongPrice() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);
        vm.expectRevert();
        manager.initialize(key, BandTicks.sqrtPriceFromHuman(3000));
    }

    function test_initialize_beforeConfigureReverts() public {
        (, PoolKey memory key) = _freshHook();
        vm.expectRevert();
        manager.initialize(key, initSqrt);
    }

    function test_configure_rejectsEdgeAbove2pct() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        vm.expectRevert(BandTicks.BadEdge.selector);
        hk.configureRange(key, P_LOW, P_HIGH, 201, NORMAL_FEE_PIPS);
    }

    function test_configure_rejectsWidthBelow5pct() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        vm.expectRevert(BandTicks.BadWidth.selector);
        hk.configureRange(key, 2500, 2600, EDGE_BPS, NORMAL_FEE_PIPS);
    }

    function test_addLiquidity_onlyThreeZones() public {
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: buyLower, tickUpper: sellUpper, liquidityDelta: 1e18, salt: 0
            }),
            ""
        );

        _addBuyBand(_buyLiq(10_000 ether));
        uint128 mid = _midLiq(10_000 ether);
        _addMidBand(mid);
        _addSellBand(_sellLiq(5 ether));

        assertTrue(_buyPosLiq() > 0);
        assertEq(_midPosLiq(), mid);
        assertTrue(_sellPosLiq() > 0);
    }

    function test_fromInit_crossEmptyMiddleToSell() public {
        _addBuyBand(_buyLiq(10_000 ether));
        _addSellBand(_sellLiq(5 ether));
        // Start at buyUpper (middle boundary); climb across empty middle into sell band.
        assertEq(_slotTick(), buyUpper);
        _swap(false, -1e24, TickMath.getSqrtPriceAtTick(sellUpper) + 1);
        assertTrue(_slotTick() >= sellLower, "reached sell via middle");
    }

    function test_bothDirections_okInBuyBand_noDeadlock() public {
        _addBuyBand(_buyLiq(50_000 ether));
        _swap(true, -1e20, TickMath.getSqrtPriceAtTick(buyLower));
        // Opposite direction must also work (otherwise partial fill permanently traps price).
        _swap(false, -1e18, TickMath.getSqrtPriceAtTick(buyUpper) + 1);
        assertTrue(_slotTick() <= buyUpper);
    }

    function test_configure_rejectsNonDynamicFee() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        key.fee = 3000;
        vm.expectRevert(EndsLimitHook.NotDynamicFee.selector);
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);
    }

    function test_configure_rejectsWrongHook() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        key.hooks = IHooks(address(0x1234));
        vm.expectRevert(EndsLimitHook.WrongHook.selector);
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);
    }

    function test_configure_rejectsCalibratedFeeAbove90pct() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        vm.expectRevert(EndsLimitHook.FeeTooHigh.selector);
        hk.configureRange(key, 100, 1_000_000, EDGE_BPS, NORMAL_FEE_PIPS);
    }

    function test_configure_rejectsNormalFeeNotBelowCalibrated() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        (int24 bl, int24 bu, int24 sl, int24 su,) = BandTicks.bandsFromRange(P_LOW, P_HIGH, EDGE_BPS, SPACING);
        uint24 cal = BandTicks.calibratedFeePips(bl, bu, sl, su);
        vm.expectRevert(EndsLimitHook.BadNormalFee.selector);
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, cal);
    }

    function test_configure_storesFees() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);
        uint24 expectedCal =
            BandTicks.calibratedFeePips(buyLower, buyUpper, sellLower, sellUpper);
        uint24 normalStored;
        uint24 calStored;
        (,,, normalStored, calStored,,,,,,) = hk.bands(key.toId());
        assertEq(normalStored, NORMAL_FEE_PIPS);
        assertEq(calStored, expectedCal);
    }

    function test_configure_rejectsSecondConfigure() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);
        vm.expectRevert(EndsLimitHook.AlreadyConfigured.selector);
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);
    }

    function test_configure_acceptsZeroNormalFee() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, 0);
        uint24 normalStored;
        uint24 calStored;
        (,,, normalStored, calStored,,,,,,) = hk.bands(key.toId());
        assertEq(normalStored, 0);
        assertEq(calStored, BandTicks.calibratedFeePips(buyLower, buyUpper, sellLower, sellUpper));
    }

    function test_configure_emitsRangeConfigured() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        (int24 bl, int24 bu, int24 sl, int24 su, uint160 expectedInit) =
            BandTicks.bandsFromRange(P_LOW, P_HIGH, EDGE_BPS, SPACING);
        uint24 expectedCal = BandTicks.calibratedFeePips(bl, bu, sl, su);

        vm.expectEmit(true, false, false, true, address(hk));
        emit RangeConfigured(
            key.toId(),
            P_LOW,
            P_HIGH,
            EDGE_BPS,
            expectedInit,
            bl,
            bu,
            sl,
            su,
            NORMAL_FEE_PIPS,
            expectedCal
        );
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);
    }

    function test_configure_storesThresholds() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);

        uint160 initStored;
        uint160 buyUpperSqrtStored;
        uint160 sellLowerSqrtStored;
        (initStored, buyUpperSqrtStored, sellLowerSqrtStored,,,,,,,,) = hk.bands(key.toId());

        assertEq(initStored, initSqrt);
        assertEq(buyUpperSqrtStored, TickMath.getSqrtPriceAtTick(buyUpper));
        assertEq(sellLowerSqrtStored, TickMath.getSqrtPriceAtTick(sellLower));
    }

    function test_configure_storesRangeAndFlag() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);

        int24 blStored;
        int24 buStored;
        int24 slStored;
        int24 suStored;
        bool configuredStored;
        (,,,,,, blStored, buStored, slStored, suStored, configuredStored) = hk.bands(key.toId());

        assertEq(blStored, buyLower);
        assertEq(buStored, buyUpper);
        assertEq(slStored, sellLower);
        assertEq(suStored, sellUpper);
        assertTrue(configuredStored);
    }
}
