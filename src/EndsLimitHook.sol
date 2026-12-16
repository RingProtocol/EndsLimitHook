// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "./base/BaseHook.sol";
import {BandTicks} from "./libraries/BandTicks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @title EndsLimitHook
/// @notice Admin locks one range per dynamic-fee pool. Init price is forced to `pLow*(1+edge)`.
///         LP ranges are the buy band, optional mid band, and sell band. Reverse fills pay a
///         calibrated dynamic fee so their effective price lands in the opposite band.
///         The hook never places LP and holds no funds.
/// @dev Assumes token0 = asset, token1 = quote, human price = token1/token0.
contract EndsLimitHook is BaseHook {
    using PoolIdLibrary for PoolKey;
    using BeforeSwapDeltaLibrary for BeforeSwapDelta;
    using StateLibrary for IPoolManager;
    using LPFeeLibrary for uint24;

    uint24 public constant MAX_CALIBRATED_FEE_PIPS = 900_000;

    error NotOwner();
    error NotConfigured();
    error AlreadyConfigured();
    error RangeLocked();
    error BadInitPrice();
    error NotDynamicFee();
    error WrongHook();
    error FeeTooHigh();
    error BadNormalFee();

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

    struct BandState {
        uint160 initSqrtPriceX96;
        uint160 buyUpperSqrt;
        uint160 sellLowerSqrt;
        uint24 normalFeePips;
        uint24 calibratedFeePips;
        uint16 edgeBps;
        int24 buyLower;
        int24 buyUpper;
        int24 sellLower;
        int24 sellUpper;
        bool configured;
    }

    address public owner;
    mapping(PoolId => BandState) public bands;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(IPoolManager _manager, address _owner) BaseHook(_manager) {
        owner = _owner;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Admin locks range and fees. Must run **before** pool `initialize`.
    function configureRange(
        PoolKey calldata key,
        uint256 pLow,
        uint256 pHigh,
        uint16 edgeBps,
        uint24 normalFeePips
    ) external onlyOwner {
        if (!key.fee.isDynamicFee()) revert NotDynamicFee();
        if (address(key.hooks) != address(this)) revert WrongHook();

        PoolId id = key.toId();
        BandState storage s = bands[id];
        if (s.configured) revert AlreadyConfigured();

        (int24 buyLower, int24 buyUpper, int24 sellLower, int24 sellUpper, uint160 initSqrt) =
            BandTicks.bandsFromRange(pLow, pHigh, edgeBps, key.tickSpacing);

        uint24 calFee = BandTicks.calibratedFeePips(buyLower, buyUpper, sellLower, sellUpper);
        if (calFee > MAX_CALIBRATED_FEE_PIPS) revert FeeTooHigh();
        if (normalFeePips >= calFee) revert BadNormalFee();

        s.initSqrtPriceX96 = initSqrt;
        s.buyUpperSqrt = initSqrt;
        s.sellLowerSqrt = TickMath.getSqrtPriceAtTick(sellLower);
        s.normalFeePips = normalFeePips;
        s.calibratedFeePips = calFee;
        s.edgeBps = edgeBps;
        s.buyLower = buyLower;
        s.buyUpper = buyUpper;
        s.sellLower = sellLower;
        s.sellUpper = sellUpper;
        s.configured = true;

        _emitConfigured(id, pLow, pHigh, s);
    }

    function _emitConfigured(PoolId id, uint256 pLow, uint256 pHigh, BandState storage s) internal {
        emit RangeConfigured(
            id,
            pLow,
            pHigh,
            s.edgeBps,
            s.initSqrtPriceX96,
            s.buyLower,
            s.buyUpper,
            s.sellLower,
            s.sellUpper,
            s.normalFeePips,
            s.calibratedFeePips
        );
    }

    function _beforeInitialize(address, PoolKey calldata key, uint160 sqrtPriceX96)
        internal
        view
        override
        returns (bytes4)
    {
        BandState storage s = bands[key.toId()];
        if (!s.configured) revert NotConfigured();
        if (sqrtPriceX96 != s.initSqrtPriceX96) revert BadInitPrice();
        return this.beforeInitialize.selector;
    }

    function _beforeAddLiquidity(
        address,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) internal view override returns (bytes4) {
        BandState storage s = bands[key.toId()];
        if (!s.configured) revert NotConfigured();

        bool buyBand = params.tickLower == s.buyLower && params.tickUpper == s.buyUpper;
        bool midBand = params.tickLower == s.buyUpper && params.tickUpper == s.sellLower;
        bool sellBand = params.tickLower == s.sellLower && params.tickUpper == s.sellUpper;
        if (!buyBand && !midBand && !sellBand) revert RangeLocked();

        return this.beforeAddLiquidity.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        view
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        BandState storage s = bands[key.toId()];
        if (!s.configured) revert NotConfigured();

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        bool calibrated = params.zeroForOne
            ? sqrtPriceX96 > s.sellLowerSqrt
            : sqrtPriceX96 < s.buyUpperSqrt;
        uint24 feePips = calibrated ? s.calibratedFeePips : s.normalFeePips;
        return (
            this.beforeSwap.selector,
            BeforeSwapDeltaLibrary.ZERO_DELTA,
            feePips | LPFeeLibrary.OVERRIDE_FEE_FLAG
        );
    }
}
