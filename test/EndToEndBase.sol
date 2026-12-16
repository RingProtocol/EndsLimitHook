// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {SortTokens} from "@uniswap/v4-core/test/utils/SortTokens.sol";

import {EndsLimitHook} from "../src/EndsLimitHook.sol";
import {BaseHook} from "../src/base/BaseHook.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract EndsLimitHookHarness is EndsLimitHook {
    constructor(IPoolManager m, address owner_) EndsLimitHook(m, owner_) {}

    function validateHookAddress(BaseHook) internal pure override {}
}

abstract contract EndToEndBase is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencyLibrary for Currency;

    uint160 internal constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
    );
    int24 internal constant SPACING = 60;
    uint16 internal constant EDGE_BPS = 200;
    uint24 internal constant NORMAL_FEE_PIPS = 3000;

    IPoolManager internal manager;
    PoolModifyLiquidityTest internal modifyLiquidityRouter;
    PoolSwapTest internal swapRouter;
    Currency internal currency0;
    Currency internal currency1;
    EndsLimitHook internal hook;
    PoolKey internal endsKey;

    uint256 internal pLowHuman;
    uint256 internal pHighHuman;
    uint160 internal initSqrt;
    int24 internal buyLower;
    int24 internal buyUpper;
    int24 internal sellLower;
    int24 internal sellUpper;

    function _setUpPool(uint256 pLow, uint256 pHigh) internal {
        _setUpPoolAt(pLow, pHigh, EDGE_BPS, SPACING);
    }

    function _setUpPoolAt(uint256 pLow, uint256 pHigh, uint16 edgeBps, int24 spacing) internal {
        pLowHuman = pLow;
        pHighHuman = pHigh;

        manager = new PoolManager(address(this));
        swapRouter = new PoolSwapTest(manager);
        modifyLiquidityRouter = new PoolModifyLiquidityTest(manager);

        MockERC20 a = new MockERC20("A", "A", 18);
        MockERC20 b = new MockERC20("B", "B", 18);
        a.mint(address(this), type(uint128).max);
        b.mint(address(this), type(uint128).max);
        (currency0, currency1) = SortTokens.sort(a, b);

        a.approve(address(swapRouter), type(uint256).max);
        b.approve(address(swapRouter), type(uint256).max);
        a.approve(address(modifyLiquidityRouter), type(uint256).max);
        b.approve(address(modifyLiquidityRouter), type(uint256).max);

        address hookAddr = address(HOOK_FLAGS);
        deployCodeTo("EndToEndBase.sol:EndsLimitHookHarness", abi.encode(manager, address(this)), hookAddr);
        hook = EndsLimitHook(hookAddr);

        (buyLower, buyUpper, sellLower, sellUpper, initSqrt) =
            BandTicks.bandsFromRange(pLow, pHigh, edgeBps, spacing);

        endsKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: spacing,
            hooks: IHooks(hookAddr)
        });

        // configure BEFORE initialize — init price is forced to pLow*(1+edge)
        hook.configureRange(endsKey, pLow, pHigh, edgeBps, NORMAL_FEE_PIPS);
        manager.initialize(endsKey, initSqrt);
    }

    function _addBuyBand(uint128 liquidity) internal {
        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: buyLower, tickUpper: buyUpper, liquidityDelta: int256(uint256(liquidity)), salt: bytes32("BUY")
            }),
            ""
        );
    }

    function _addSellBand(uint128 liquidity) internal {
        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: sellLower, tickUpper: sellUpper, liquidityDelta: int256(uint256(liquidity)), salt: bytes32("SELL")
            }),
            ""
        );
    }

    function _buyLiq(uint256 quoteIn) internal view returns (uint128) {
        return BandTicks.liquidityForAmount1(
            TickMath.getSqrtPriceAtTick(buyLower), TickMath.getSqrtPriceAtTick(buyUpper), quoteIn
        );
    }

    function _sellLiq(uint256 ethIn) internal view returns (uint128) {
        return BandTicks.liquidityForAmount0(
            TickMath.getSqrtPriceAtTick(sellLower), TickMath.getSqrtPriceAtTick(sellUpper), ethIn
        );
    }

    function _buyPosLiq() internal view returns (uint128 liq) {
        (liq,,) =
            manager.getPositionInfo(endsKey.toId(), address(modifyLiquidityRouter), buyLower, buyUpper, bytes32("BUY"));
    }

    function _sellPosLiq() internal view returns (uint128 liq) {
        (liq,,) = manager.getPositionInfo(
            endsKey.toId(), address(modifyLiquidityRouter), sellLower, sellUpper, bytes32("SELL")
        );
    }

    function _slotTick() internal view returns (int24 tick) {
        (, tick,,) = manager.getSlot0(endsKey.toId());
    }

    function _slotSqrt() internal view returns (uint160 sqrtP) {
        (sqrtP,,,) = manager.getSlot0(endsKey.toId());
    }

    function _addMidBand(uint128 liquidity) internal {
        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: buyUpper,
                tickUpper: sellLower,
                liquidityDelta: int256(uint256(liquidity)),
                salt: bytes32("MID")
            }),
            ""
        );
    }

    function _midLiq(uint256 quoteIn) internal view returns (uint128) {
        return BandTicks.liquidityForAmount1(
            TickMath.getSqrtPriceAtTick(buyUpper), TickMath.getSqrtPriceAtTick(sellLower), quoteIn
        );
    }

    function _midPosLiq() internal view returns (uint128 liq) {
        (liq,,) = manager.getPositionInfo(
            endsKey.toId(), address(modifyLiquidityRouter), buyUpper, sellLower, bytes32("MID")
        );
    }

    function _storedFees() internal view returns (uint24 normalFee, uint24 calibratedFee) {
        (,,, normalFee, calibratedFee,,,,,,) = hook.bands(endsKey.toId());
    }

    function _swapAndMeasure(bool zeroForOne, int256 amountSpecified, uint160 limit)
        internal
        returns (uint24 fee, BalanceDelta delta)
    {
        vm.recordLogs();
        delta = swapRouter.swap(
            endsKey,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 swapTopic = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].topics.length > 0 && logs[i - 1].topics[0] == swapTopic) {
                (,,,,, fee) =
                    abi.decode(logs[i - 1].data, (int128, int128, uint160, uint128, int24, uint24));
                return (fee, delta);
            }
        }
        revert("Swap event not found");
    }

    function _swap(bool zeroForOne, int256 amountSpecified, uint160 limit) internal {
        swapRouter.swap(
            endsKey,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }
}
