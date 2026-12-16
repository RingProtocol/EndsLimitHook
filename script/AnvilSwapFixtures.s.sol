// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {SortTokens} from "@uniswap/v4-core/test/utils/SortTokens.sol";

import {EndsLimitHook} from "../src/EndsLimitHook.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";
import {HookMiner} from "../src/utils/HookMiner.sol";
import {BaseHook} from "../src/base/BaseHook.sol";
import {SwapCaller} from "../src/test/SwapCaller.sol";

contract EndsLimitHookFix is EndsLimitHook {
    constructor(IPoolManager m, address o) EndsLimitHook(m, o) {}

    function validateHookAddress(BaseHook) internal pure override {}
}

contract AnvilSwapFixtures is Script {
    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
    );
    uint16 constant EDGE_BPS = 200;
    int24 constant SPACING = 60;
    uint24 constant NORMAL_FEE_PIPS = 3000;
    address constant CREATE2 = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    struct Fixture {
        address manager;
        address hook;
        address router;
        address caller;
        address c0;
        address c1;
        int24 buyLower;
        int24 buyUpper;
        int24 sellLower;
        int24 sellUpper;
        uint256 initSqrt;
        uint256 sellLim;
        uint256 buyLim;
        uint24 normalFee;
        uint24 calFee;
        int24 spacing;
    }

    function run() external {
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80));
        address owner = vm.addr(pk);
        vm.startBroadcast(pk);

        MockERC20 a = new MockERC20("A", "A", 18);
        MockERC20 b = new MockERC20("B", "B", 18);
        a.mint(owner, type(uint128).max);
        b.mint(owner, type(uint128).max);
        (Currency c0, Currency c1) = SortTokens.sort(a, b);

        _one("main", owner, c0, c1, a, b);

        vm.stopBroadcast();
    }

    function _one(string memory label, address owner, Currency c0, Currency c1, MockERC20 a, MockERC20 b) internal {
        Fixture memory f;
        f.c0 = Currency.unwrap(c0);
        f.c1 = Currency.unwrap(c1);
        _deployInfra(f, owner);
        _seed(f, a, b);
        _log(label, f);
    }

    function _deployInfra(Fixture memory f, address owner) internal {
        PoolManager manager = new PoolManager(owner);
        (address hookAddr, bytes32 salt) = HookMiner.find(
            CREATE2, FLAGS, type(EndsLimitHookFix).creationCode, abi.encode(address(manager), owner)
        );
        EndsLimitHookFix hook = new EndsLimitHookFix{salt: salt}(IPoolManager(address(manager)), owner);
        require(address(hook) == hookAddr, "hook salt");

        PoolSwapTest swapRouter = new PoolSwapTest(IPoolManager(address(manager)));
        SwapCaller caller = new SwapCaller(swapRouter);

        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(f.c0),
            currency1: Currency.wrap(f.c1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: SPACING,
            hooks: IHooks(hookAddr)
        });

        (int24 bl, int24 bu, int24 sl, int24 su, uint160 initSqrt) =
            BandTicks.bandsFromRange(2500, 3500, EDGE_BPS, SPACING);

        hook.configureRange(key, 2500, 3500, EDGE_BPS, NORMAL_FEE_PIPS);
        manager.initialize(key, initSqrt);

        f.manager = address(manager);
        f.hook = hookAddr;
        f.router = address(swapRouter);
        f.caller = address(caller);
        f.buyLower = bl;
        f.buyUpper = bu;
        f.sellLower = sl;
        f.sellUpper = su;
        f.initSqrt = uint256(initSqrt);
        f.sellLim = uint256(TickMath.getSqrtPriceAtTick(su)) + 1;
        f.buyLim = uint256(TickMath.getSqrtPriceAtTick(bl));
        f.normalFee = NORMAL_FEE_PIPS;
        f.calFee = BandTicks.calibratedFeePips(bl, bu, sl, su);
        f.spacing = SPACING;
    }

    function _seed(Fixture memory f, MockERC20 a, MockERC20 b) internal {
        a.transfer(f.caller, 1e24);
        b.transfer(f.caller, 1e24);
        SwapCaller(f.caller).approveToken(address(a), f.router, type(uint256).max);
        SwapCaller(f.caller).approveToken(address(b), f.router, type(uint256).max);
        PoolModifyLiquidityTest liq = new PoolModifyLiquidityTest(IPoolManager(f.manager));
        a.approve(address(liq), type(uint256).max);
        b.approve(address(liq), type(uint256).max);

        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(f.c0),
            currency1: Currency.wrap(f.c1),
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: SPACING,
            hooks: IHooks(f.hook)
        });

        _addBands(liq, key, f.buyLower, f.buyUpper, f.sellLower, f.sellUpper);
    }

    function _addBands(
        PoolModifyLiquidityTest liq,
        PoolKey memory key,
        int24 bl,
        int24 bu,
        int24 sl,
        int24 su
    ) internal {
        uint128 buyLiq = BandTicks.liquidityForAmount1(
            TickMath.getSqrtPriceAtTick(bl), TickMath.getSqrtPriceAtTick(bu), 50_000 ether
        );
        uint128 sellLiq = BandTicks.liquidityForAmount0(
            TickMath.getSqrtPriceAtTick(sl), TickMath.getSqrtPriceAtTick(su), 5 ether
        );
        liq.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: bl, tickUpper: bu, liquidityDelta: int256(uint256(buyLiq)), salt: bytes32("BUY")
            }),
            ""
        );
        liq.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: sl, tickUpper: su, liquidityDelta: int256(uint256(sellLiq)), salt: bytes32("SELL")
            }),
            ""
        );
    }

    function _log(string memory label, Fixture memory f) internal pure {
        console2.log(string.concat("FIX_", label, "_manager"), f.manager);
        console2.log(string.concat("FIX_", label, "_hook"), f.hook);
        console2.log(string.concat("FIX_", label, "_router"), f.router);
        console2.log(string.concat("FIX_", label, "_caller"), f.caller);
        console2.log(string.concat("FIX_", label, "_c0"), f.c0);
        console2.log(string.concat("FIX_", label, "_c1"), f.c1);
        console2.log(string.concat("FIX_", label, "_buyLower"), int256(f.buyLower));
        console2.log(string.concat("FIX_", label, "_buyUpper"), int256(f.buyUpper));
        console2.log(string.concat("FIX_", label, "_sellLower"), int256(f.sellLower));
        console2.log(string.concat("FIX_", label, "_sellUpper"), int256(f.sellUpper));
        console2.log(string.concat("FIX_", label, "_initSqrt"), f.initSqrt);
        console2.log(string.concat("FIX_", label, "_sellLim"), f.sellLim);
        console2.log(string.concat("FIX_", label, "_buyLim"), f.buyLim);
        console2.log(string.concat("FIX_", label, "_normalFee"), uint256(f.normalFee));
        console2.log(string.concat("FIX_", label, "_calFee"), uint256(f.calFee));
        console2.log(string.concat("FIX_", label, "_spacing"), int256(f.spacing));
    }
}
