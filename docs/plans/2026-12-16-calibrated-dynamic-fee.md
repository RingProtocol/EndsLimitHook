# Calibrated Dynamic Fee Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Implement the calibrated dynamic-fee design for `EndsLimitHook`: dynamic-fee pools, Q96-anchored calibrated fee, sqrtPrice-start fee selection, and the three allowed LP zones (buy / mid / sell).

**Architecture:** `BandTicks` gains Q96 anchor + fee helpers and strict ordering (`buyUpper < sellLower`). `EndsLimitHook` adds dynamic-fee/dynamic-fee-only config, stores `normalFeePips`, `calibratedFeePips`, `buyUpperSqrt`, `sellLowerSqrt`, and returns a per-swap `LPFeeLibrary.OVERRIDE_FEE_FLAG` override from `beforeSwap` selected by the swap-start `sqrtPriceX96` with strict boundary inequalities. Tests cover calibration math, fee matrix/boundaries, split/overcharge behavior, boundary flip + JIT LP, protocol fee, and updated scripts/docs.

**Tech Stack:** Solidity 0.8.26, Foundry, Uniswap v4-core `d153b048868a60c2403a3ef5b2301bb247884d46`, v4-periphery `07336f2144f522874e2c3c85e04d1d3f8d5fa471`, forge-std `60acb7aaadcce2d68e52986a0a66fe79f07d138f`, solady `acd959aa4bd04720d640bf4e6a5c71037510cc4b`.

**Spec:** `docs/specs/2026-12-16-calibrated-dynamic-fee-design.md`

## Global Constraints

- Solidity `0.8.26`, EVM `cancun`, Foundry fuzz runs 64 (`foundry.toml` unchanged).
- Never write local absolute paths (`/Users/...`, `/home/...`, `file:` links, usernames, hostnames) into any repository file. Use relative repo links or `repo@commit:relative/path#Lx-Ly`.
- The hook is non-custodial and never calls `modifyLiquidity`, `take`, `settle`, `mint`, or `burn`; permissions stay `beforeInitialize`, `beforeAddLiquidity`, `beforeSwap`.
- Pool key must use `LPFeeLibrary.DYNAMIC_FEE_FLAG`; `beforeSwap` must always return `feePips | LPFeeLibrary.OVERRIDE_FEE_FLAG`. `updateDynamicLPFee` is never called.
- Fee rule uses swap-start `sqrtPriceX96` with strict inequalities:
  - upward (`zeroForOne == false`): calibrated iff `sqrtPriceX96 < buyUpperSqrt`;
  - downward (`zeroForOne == true`): calibrated iff `sqrtPriceX96 > sellLowerSqrt`;
  - equality on either boundary is normal for both directions.
- Config bounds: `calibratedFeePips <= MAX_CALIBRATED_FEE_PIPS = 900_000`; `normalFeePips < calibratedFeePips`.
- Allowed LP ranges: exact `[buyLower, buyUpper]`, `[buyUpper, sellLower]`, `[sellLower, sellUpper]`; anything else reverts `RangeLocked`.
- Calibration: `anchorQ96(lo,hi) = floor(sqrtP(lo)*sqrtP(hi)/2^96)`; `calibratedFeePips = 1_000_000 - floor(A_buyQ96*1_000_000/A_sellQ96)`.
- `lib/` is gitignored: run `[ -d lib/v4-core ] || bash scripts/install-libs.sh` before any `forge` command.
- Do not commit unless a step explicitly says to commit. Before each commit run `check-portable-paths --staged` if the tool is on PATH.

---

### Task 1: Install libs, strict band ordering, Q96 calibration helpers

**Files:**
- Modify: `src/libraries/BandTicks.sol`
- Test: `test/Calibration.t.sol` (new)

**Interfaces:**
- Consumes: existing `TickMath`, `FullMath`, `BandTicks.bandsFromRange`.
- Produces:
  - `BandTicks.anchorQ96(int24 tickLower, int24 tickUpper) internal pure returns (uint160)`
  - `BandTicks.calibratedFeePips(int24 buyLower, int24 buyUpper, int24 sellLower, int24 sellUpper) internal pure returns (uint24)`
  - `bandsFromRange(...)` now reverts `BandTicks.BandOrder()` unless `buyLower < buyUpper < sellLower < sellUpper` (strict positive middle gap).

- [ ] **Step 1: Install pinned dependencies**

```bash
[ -d lib/v4-core ] || bash scripts/install-libs.sh
ls lib
```

Expected: `forge-std`, `v4-core`, `v4-periphery`, `solady` present.

- [ ] **Step 2: Write failing calibration tests**

Create `test/Calibration.t.sol`:

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract CalibrationTest is Test {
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
        (int24 bl, int24 bu, int24 sl, int24 su,) = BandTicks.bandsFromRange(1, 2, 200, 60);
        uint160 buyAnchor = BandTicks.anchorQ96(bl, bu);
        uint160 sellAnchor = BandTicks.anchorQ96(sl, su);
        assertGt(buyAnchor, 0);
        assertGt(sellAnchor, buyAnchor);
        uint24 fee = BandTicks.calibratedFeePips(bl, bu, sl, su);
        assertGt(fee, 0);
        assertLe(fee, 900_000);
    }

    function test_bandsFromRange_strictOrdering_requiresPositiveMidBand() public {
        vm.expectRevert(BandTicks.BandOrder.selector);
        BandTicks.bandsFromRange(2500, 3500, 200, 3000);
    }

    function testFuzz_calibrationBounds(uint256 pLow, uint256 pHigh, uint16 edgeBps, uint8 spacingIdx)
        public
        pure
    {
        pLow = bound(pLow, 1, 1_000_000);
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
        assertLe(fee, 1_000_000);

        int256 nBuy = int256(bu) - int256(bl);
        int256 nSell = int256(su) - int256(sl);
        int256 diff = nBuy > nSell ? nBuy - nSell : nSell - nBuy;
        assertLe(diff, 2 * int256(spacing) + 10);
    }
}
```

- [ ] **Step 3: Run calibration tests to verify they fail**

Run: `forge test --match-path test/Calibration.t.sol -vv`
Expected: FAIL to compile (`anchorQ96` / `calibratedFeePips` missing) or `BandOrder` assertion fails for spacing 3000.

- [ ] **Step 4: Implement calibration helpers in `src/libraries/BandTicks.sol`**

Add the Q96 constant inside `library BandTicks`:

```solidity
    uint256 internal constant Q96 = 2 ** 96;
```

Change the ordering check in `bandsFromRange` from

```solidity
        if (!(buyLower < buyUpper && sellLower < sellUpper && buyUpper <= sellLower)) revert BandOrder();
```

to

```solidity
        if (!(buyLower < buyUpper && buyUpper < sellLower && sellLower < sellUpper)) revert BandOrder();
```

Add these functions after `initHumanPrice` and before `bandsFromRange`:

```solidity
    /// @notice Q96-scaled geometric mean of band-edge sqrt prices: `sqrt(P(lo)*P(hi)) * 2^96`.
    function anchorQ96(int24 tickLower, int24 tickUpper) internal pure returns (uint160) {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);
        return uint160(FullMath.mulDiv(uint256(sqrtLower), uint256(sqrtUpper), Q96));
    }

    /// @notice Calibrated fee pips: `1_000_000 - floor(A_buyQ96 * 1_000_000 / A_sellQ96)`.
    function calibratedFeePips(int24 buyLower, int24 buyUpper, int24 sellLower, int24 sellUpper)
        internal
        pure
        returns (uint24)
    {
        uint256 buyAnchorQ96 = anchorQ96(buyLower, buyUpper);
        uint256 sellAnchorQ96 = anchorQ96(sellLower, sellUpper);
        return uint24(1_000_000 - FullMath.mulDiv(buyAnchorQ96, 1_000_000, sellAnchorQ96));
    }
```

- [ ] **Step 5: Run calibration tests**

Run: `forge test --match-path test/Calibration.t.sol -vv`
Expected: all 4 tests PASS; worked example fee is `270200`. If fuzz bound differs because of an unexpected edge case, inspect `bl/bu/sl/su` and adjust only the bound formula in the test, not the production math.

- [ ] **Step 6: Run full suite to ensure strict ordering did not break existing tests**

Run: `forge test -vv`
Expected: legacy suite PASS (existing pools use width 40% and spacing 60, so `buyUpper < sellLower`).

- [ ] **Step 7: Commit**

```bash
git add src/libraries/BandTicks.sol test/Calibration.t.sol
(check-portable-paths --staged || true)
git commit -m "feat: add Q96 band calibration helpers and strict band ordering"
```

---

### Task 2: Dynamic-fee hook config, sqrtPrice override, three LP zones, fixtures

**Files:**
- Modify: `src/EndsLimitHook.sol`
- Modify: `test/EndToEndBase.sol`
- Modify: `test/EndsLimit.t.sol`
- Modify: `test/Boundary.t.sol`
- Modify: `test/Flash.t.sol`
- Modify: `script/DeployAnvil.s.sol`
- Modify: `script/AnvilSwapFixtures.s.sol`
- Modify: `script/AnvilSwapSuccess.s.sol`
- Modify: `script/AnvilSwapVerify.s.sol`

**Interfaces:**
- Consumes: `BandTicks.calibratedFeePips`, `BandTicks.anchorQ96`, `LPFeeLibrary`, `StateLibrary.getSlot0`.
- Produces:
  - `EndsLimitHook.configureRange(PoolKey calldata key, uint256 pLow, uint256 pHigh, uint16 edgeBps, uint24 normalFeePips)`
  - errors `NotDynamicFee()`, `WrongHook()`, `FeeTooHigh()`, `BadNormalFee()`
  - `BandState` fields (order matters for tuple getter): `initSqrtPriceX96`, `buyUpperSqrt`, `sellLowerSqrt`, `normalFeePips`, `calibratedFeePips`, `edgeBps`, `buyLower`, `buyUpper`, `sellLower`, `sellUpper`, `configured`
  - `event RangeConfigured(PoolId indexed id, uint256 pLow, uint256 pHigh, uint16 edgeBps, uint160 initSqrtPriceX96, int24 buyLower, int24 buyUpper, int24 sellLower, int24 sellUpper, uint24 normalFeePips, uint24 calibratedFeePips)`
  - `EndToEndBase` helpers: `_swapAndMeasure(...) returns (uint24 fee, BalanceDelta delta)`, `_addMidBand(uint128)`, `_midLiq(uint256)`, `_midPosLiq()`, `_storedFees()`, `NORMAL_FEE_PIPS = 3000`, dynamic-fee `endsKey`.

- [ ] **Step 1: Update `EndToEndBase.sol` first (test fixture)**

Add imports:

```solidity
import {Vm} from "forge-std/Vm.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
```

Add constant next to `EDGE_BPS`:

```solidity
    uint24 internal constant NORMAL_FEE_PIPS = 3000;
```

In `_setUpPool`, change `fee: 3000` to `fee: LPFeeLibrary.DYNAMIC_FEE_FLAG` and configure with fee:

```solidity
        endsKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: SPACING,
            hooks: IHooks(hookAddr)
        });

        // configure BEFORE initialize — init price is forced to pLow*(1+edge)
        hook.configureRange(endsKey, pLow, pHigh, EDGE_BPS, NORMAL_FEE_PIPS);
        manager.initialize(endsKey, initSqrt);
```

Add helpers before `_swap` (or after `_slotSqrt`):

```solidity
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
```

- [ ] **Step 2: Replace `src/EndsLimitHook.sol` with dynamic-fee implementation**

```solidity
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

        uint160 sellLowerSqrt = TickMath.getSqrtPriceAtTick(sellLower);

        s.initSqrtPriceX96 = initSqrt;
        s.buyUpperSqrt = initSqrt;
        s.sellLowerSqrt = sellLowerSqrt;
        s.normalFeePips = normalFeePips;
        s.calibratedFeePips = calFee;
        s.edgeBps = edgeBps;
        s.buyLower = buyLower;
        s.buyUpper = buyUpper;
        s.sellLower = sellLower;
        s.sellUpper = sellUpper;
        s.configured = true;

        emit RangeConfigured(
            id,
            pLow,
            pHigh,
            edgeBps,
            initSqrt,
            buyLower,
            buyUpper,
            sellLower,
            sellUpper,
            normalFeePips,
            calFee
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
```

- [ ] **Step 3: Update `test/EndsLimit.t.sol`**

Add import:

```solidity
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
```

Replace `nextHookBits` / `nextFee` with:

```solidity
    uint160 internal hookNonce = 1;
```

Replace `_freshHook`:

```solidity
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
```

Update every `configureRange` call in this file to pass `NORMAL_FEE_PIPS` as the fifth argument.

Replace `test_addLiquidity_onlyEndBands` with:

```solidity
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
```

Add config validation tests to `EndsLimit.t.sol`:

```solidity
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

    function test_configure_storesFeesAndThresholds() public {
        (EndsLimitHook hk, PoolKey memory key) = _freshHook();
        (int24 bl, int24 bu, int24 sl, int24 su, uint160 expectedInit) =
            BandTicks.bandsFromRange(P_LOW, P_HIGH, EDGE_BPS, SPACING);
        uint24 cal = BandTicks.calibratedFeePips(bl, bu, sl, su);
        hk.configureRange(key, P_LOW, P_HIGH, EDGE_BPS, NORMAL_FEE_PIPS);

        (
            uint160 initStored,
            uint160 buyUpperSqrtStored,
            uint160 sellLowerSqrtStored,
            uint24 normalStored,
            uint24 calStored,
            uint16 edgeStored,
            int24 blStored,
            int24 buStored,
            int24 slStored,
            int24 suStored,
            bool configuredStored
        ) = hk.bands(key.toId());

        assertEq(initStored, expectedInit);
        assertEq(buyUpperSqrtStored, TickMath.getSqrtPriceAtTick(bu));
        assertEq(sellLowerSqrtStored, TickMath.getSqrtPriceAtTick(sl));
        assertEq(normalStored, NORMAL_FEE_PIPS);
        assertEq(calStored, cal);
        assertEq(edgeStored, EDGE_BPS);
        assertEq(blStored, bl);
        assertEq(buStored, bu);
        assertEq(slStored, sl);
        assertEq(suStored, su);
        assertTrue(configuredStored);
    }
```

- [ ] **Step 4: Update `test/Boundary.t.sol` middle-band cases**

Replace `test_boundary_rejectLiquidityInMiddle` with these two tests:

```solidity
    /// Partial middle ranges cannot receive LP; only exact three zone spans can.
    function test_boundary_rejectPartialMiddleLiquidity() public {
        int24 midLow = buyUpper;
        int24 midHigh = buyUpper + SPACING * 2;
        if (midHigh > sellLower) midHigh = sellLower;
        assertTrue(midHigh > midLow, "need a middle span");

        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: midLow, tickUpper: midHigh, liquidityDelta: 1e18, salt: bytes32("MID")
            }),
            ""
        );
    }

    /// Exact middle band `[buyUpper, sellLower]` is an allowed optional LP zone.
    function test_boundary_allowsExactMidBand() public {
        uint128 mid = _midLiq(10_000 ether);
        _addMidBand(mid);
        assertEq(_midPosLiq(), mid);
    }
```

- [ ] **Step 5: Update `test/Flash.t.sol` middle-band case**

Replace `test_cannotAddMiddleLiquidity_inAttackTx` with:

```solidity
    /// Attack tx may add only exact middle band; partial mid ranges still revert.
    function test_onlyExactMiddleBandLiquidityAllowed_inAttackTx() public {
        uint128 mid = _midLiq(10_000 ether);
        _addMidBand(mid);
        assertEq(_midPosLiq(), mid);

        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(
            endsKey,
            ModifyLiquidityParams({
                tickLower: buyUpper,
                tickUpper: buyUpper + SPACING * 2,
                liquidityDelta: 1e18,
                salt: bytes32("FLASHMID")
            }),
            ""
        );
    }
```

- [ ] **Step 6: Update script compile surface**

`script/DeployAnvil.s.sol`: add `import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";`, add `uint24 constant NORMAL_FEE_PIPS = 3000;`, change key `fee: 3000` to `fee: LPFeeLibrary.DYNAMIC_FEE_FLAG`, and change `hook.configureRange(key, 2500, 3500, EDGE_BPS);` to `hook.configureRange(key, 2500, 3500, EDGE_BPS, NORMAL_FEE_PIPS);`.

`script/AnvilSwapFixtures.s.sol`: add `import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";`, add `uint24 constant NORMAL_FEE_PIPS = 3000;`, change key `fee: 3000` to `fee: LPFeeLibrary.DYNAMIC_FEE_FLAG`, change `hook.configureRange(key, 2500, 3500, EDGE_BPS);` to `hook.configureRange(key, 2500, 3500, EDGE_BPS, NORMAL_FEE_PIPS);`.

`script/AnvilSwapSuccess.s.sol`: add `import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";` and change both `fee: 3000` occurrences to `fee: LPFeeLibrary.DYNAMIC_FEE_FLAG`.

Implementation note: `script/AnvilSwapSuccess.s.sol` was removed because the single-pool `scripts/anvil-swap-verify.sh` now performs and asserts both swaps.

`script/AnvilSwapVerify.s.sol`: replace the second log line with:

```solidity
        console2.log("configureRange takes normalFeePips; pools use LPFeeLibrary.DYNAMIC_FEE_FLAG");
```

- [ ] **Step 7: Run tests and build**

Run: `forge test -vv && forge build`
Expected: all tests PASS (legacy `Boundary`, `EndsLimit`, `ComparePaths`, `Flash` plus new config tests). Note: `test_initPrice_isPLowTimesOnePlusEdge_notMid` still asserts init tick `buyUpper` and human init 2550.

- [ ] **Step 8: Commit**

```bash
git add src/EndsLimitHook.sol test/EndToEndBase.sol test/EndsLimit.t.sol test/Boundary.t.sol test/Flash.t.sol script/DeployAnvil.s.sol script/AnvilSwapFixtures.s.sol script/AnvilSwapSuccess.s.sol script/AnvilSwapVerify.s.sol
(check-portable-paths --staged || true)
git commit -m "feat: dynamic-fee EndsLimitHook with sqrtPrice fee selection and mid zone"
```

---

### Task 3: Fee schedule, boundary states, split/overcharge, mapping tests

**Files:**
- Test: `test/FeeSchedule.t.sol` (new)

**Interfaces:**
- Consumes: `EndToEndBase` helpers `_swapAndMeasure`, `_storedFees`, `_addMidBand`, `_midLiq`, `NORMAL_FEE_PIPS`; `BandTicks.anchorQ96`, `BandTicks.humanFromTick`, `BandTicks.calibratedFeePips`.
- Produces: executable specification of the fee matrix and price mapping.

- [ ] **Step 1: Write `test/FeeSchedule.t.sol`**

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

import {EndToEndBase} from "./EndToEndBase.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract FeeScheduleTest is EndToEndBase {
    using StateLibrary for IPoolManager;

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
        (uint24 fee,) = _swapAndMeasure(false, int256(1e15), _pBuyUpper());
        assertEq(fee, calFee, "exact-out from below buyUpper calibrated");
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
```

- [ ] **Step 2: Run new tests**

Run: `forge test --match-path test/FeeSchedule.t.sol -vv`
Expected: all tests PASS. If `assertEq(_slotTick(), buyUpper - 1)` fails type-wise, wrap as `int24(buyUpper - 1)` / `int24(sellLower - 1)` in the test only. If an exchange-rate assertion fails, inspect the decoded `Swap` fee and event `delta` signs; do not weaken production logic.

- [ ] **Step 3: Run full suite**

Run: `forge test -vv`
Expected: all tests PASS.

- [ ] **Step 4: Commit**

```bash
git add test/FeeSchedule.t.sol
(check-portable-paths --staged || true)
git commit -m "test: fee schedule, boundaries, split behavior, and calibrated price mapping"
```

---

### Task 4: Adversarial tests — boundary flip, split mitigation, JIT LP, protocol fee

**Files:**
- Test: `test/FeeAdversarial.t.sol` (new)

**Interfaces:**
- Consumes: `EndToEndBase` helpers, `FullMath`, `PoolManager.setProtocolFeeController`, `PoolManager.setProtocolFee`, `StateLibrary.getFeeGrowthInside`.
- Produces: regression tests for spec §7 and §10–§11.

- [ ] **Step 1: Write `test/FeeAdversarial.t.sol`**

```solidity
// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {EndToEndBase} from "./EndToEndBase.sol";
import {BandTicks} from "../src/libraries/BandTicks.sol";

contract FeeAdversarialTest is EndToEndBase {
    using StateLibrary for IPoolManager;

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
```

- [ ] **Step 2: Run adversarial tests**

Run: `forge test --match-path test/FeeAdversarial.t.sol -vv`
Expected: all 4 tests PASS. If `getFeeGrowthInside` tuple order differs in this pinned v4-core, verify `lib/v4-core/src/libraries/StateLibrary.sol` and adjust the destructuring; do not change hook logic.

- [ ] **Step 3: Run full suite**

Run: `forge test -vv`
Expected: all tests PASS.

- [ ] **Step 4: Commit**

```bash
git add test/FeeAdversarial.t.sol
(check-portable-paths --staged || true)
git commit -m "test: boundary flip, JIT LP fee capture, and protocol fee stacking"
```

---

### Task 5: Update scripts, README, liquidity guide, and prior spec notes

**Files:**
- Modify: `scripts/anvil-swap-verify.sh`
- Modify: `docs/liquidity-play.md`
- Modify: `README.md`
- Modify: `docs/specs/2026-11-12-init-price-and-zones.md`
- Modify: `docs/specs/2026-11-12-flash-loans.md`
- Modify: `docs/specs/2026-11-11-admin-range-design.md`

**Interfaces:**
- Consumes: fixture log labels `FIX_main_*` from `script/AnvilSwapFixtures.s.sol`; dynamic fee key flag `8388608`.
- Produces: runnable anvil verification script and docs matching the shipped behavior.

- [ ] **Step 1: Rewrite `scripts/anvil-swap-verify.sh`**

```bash
#!/usr/bin/env bash
# Deploy the dynamic-fee fixture on anvil, then cast-send swaps on the single main pool.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RPC="${RPC_URL:-http://127.0.0.1:8545}"
PK="${PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}"
LOG="$ROOT/broadcast/anvil-swap-verify.log"
REPORT_SNIP="$ROOT/broadcast/anvil-swap-tx-summary.md"
cd "$ROOT"

if ! curl -s -X POST "$RPC" -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' | grep -q result; then
  echo "anvil not running on $RPC" >&2
  exit 1
fi

echo "=== deploy fixtures ==="
forge script script/AnvilSwapFixtures.s.sol:AnvilSwapFixtures --rpc-url "$RPC" --broadcast -vv \
  | tee "$LOG"

pick() { rg -o "FIX_main_$1[[:space:]]+0x[0-9a-fA-F]+" "$LOG" | awk '{print $2}' | tail -1; }
pick_u() { rg -o "FIX_main_$1[[:space:]]+[0-9]+" "$LOG" | awk '{print $2}' | tail -1; }

CALLER=$(pick caller)
C0=$(pick c0)
C1=$(pick c1)
HOOK=$(pick hook)
SELL_LIM=$(pick_u sellLim)
BUY_LIM=$(pick_u buyLim)

echo "caller=$CALLER hook=$HOOK sellLim=$SELL_LIM buyLim=$BUY_LIM"

# v4 dynamic fee flag = 0x800000 = 8388608
KEY="($C0,$C1,8388608,60,$HOOK)"

send_ok() {
  local label="$1"; shift
  local out hash status
  out=$(cast send "$@" --private-key "$PK" --rpc-url "$RPC" 2>&1)
  hash=$(echo "$out" | rg -o 'transactionHash[[:space:]]+0x[0-9a-fA-F]+' | awk '{print $2}' | head -1)
  status=$(echo "$out" | rg -o 'status[[:space:]]+[0-9]+' | awk '{print $2}' | head -1)
  echo "$label hash=$hash status=$status"
  echo "| $label | \`$hash\` | $status (success expected) |" >> "$REPORT_SNIP"
}

: > "$REPORT_SNIP"
echo "## Anvil swap txs (cast)" >> "$REPORT_SNIP"
echo "" >> "$REPORT_SNIP"
echo "| case | tx | status |" >> "$REPORT_SNIP"
echo "|---|---|---|" >> "$REPORT_SNIP"

# Low zone: user sells token0 into buy band (normal fee).
send_ok "low_zone_sell_eth" \
  "$CALLER" "swap((address,address,uint24,int24,address),bool,int256,uint160)" \
  "$KEY" true -1000000000000000000 "$BUY_LIM"

# Reverse upward from below buyUpper pays calibrated fee.
send_ok "reverse_buy_from_low_calibrated" \
  "$CALLER" "swap((address,address,uint24,int24,address),bool,int256,uint160)" \
  "$KEY" false -1000000000000000000 "$SELL_LIM"

echo "Wrote $REPORT_SNIP"
cat "$REPORT_SNIP"
```

Run: `chmod +x scripts/anvil-swap-verify.sh && bash -n scripts/anvil-swap-verify.sh`
Expected: no syntax errors.

- [ ] **Step 2: Update `docs/liquidity-play.md`**

Replace the middle-zone table row and lifecycle/pricing notes with dynamic-fee wording:

```markdown
# EndsLimitHook 玩法（校准动态费率版）

## 统一说法

- **低区 / 买带**：用户卖 ETH；池子（LP）买 ETH（付出 USDT）
- **高区 / 卖带**：用户买 ETH；池子（LP）卖 ETH（收入 USDT）
- 下文「买带 / 卖带」都按 **LP 视角**命名

## 为什么不是中点开池

中点开池若再拒中间单 ⇒ 价格冻死。init 钉在 **`pLow×(1+edge)`**（如 2500→**2550**）：买带上沿，买带 LP ≈ **100% USDT**，等着在低区收用户卖来的 ETH。

## 区间（例 edge=2%，tickSpacing=60）

| 区 | 价格 | 谁对谁 | LP 带 |
|---|---|---|---|
| 低区（LP 买 ETH） | 穿过 `[2500, 2550]` 往下 | 用户卖 ETH → LP 买 ETH | `[buyLower, buyUpper]`（可加仓） |
| 中间 | `(buyUpper, sellLower)` | 可穿价 | `[buyUpper, sellLower]`（可选加仓，整段） |
| 高区（LP 卖 ETH） | 穿过 `[3430, 3500]` 往上 | 用户买 ETH → LP 卖 ETH | `[sellLower, sellUpper]`（可加仓） |

## 费率规则（按 swap 起始 sqrtPrice，整笔同一费率）

- 池子使用 v4 dynamic fee (`LPFeeLibrary.DYNAMIC_FEE_FLAG`)；hook 在 `beforeSwap` 对每笔 swap 返回 `OVERRIDE_FEE_FLAG`。
- **上行**（用户买 ETH，`zeroForOne=false`）：起始 `sqrtPrice < buyUpperSqrt` 时收 **校准高费率**（反手回补低区）；否则收 **normalFeePips**。
- **下行**（用户卖 ETH，`zeroForOne=true`）：起始 `sqrtPrice > sellLowerSqrt` 时收 **校准高费率**（反手回补高区）；否则收 **normalFeePips**。
- 恰好等于边界 `sqrtPrice == buyUpperSqrt` / `sellLowerSqrt` 时，两个方向都按 normal 费率（边界处无法发生反向带内成交）。
- 校准费率使整段回补的有效成交价落到对侧带锚点：`fee = 1e6 - floor(A_buyQ96 * 1e6 / A_sellQ96)`，例 2500–3500 / edge 2% / spacing 60 → `270200`（27.02%）。

## USDT 换完之后，价格停在哪？

买带是集中流动性 `[buyLower, buyUpper]`：

| 现价 | 该仓位资产 |
|---|---|
| **≥ buyUpper（刚 init）** | ≈ **100% USDT**，0 ETH |
| 在 (buyLower, buyUpper) 内 | USDT + ETH 混合（部分成交） |
| **≤ buyLower（带下沿及以下）** | ≈ **100% ETH**，USDT ≈ 0（仅粉尘舍入） |

用户不断在低区卖 ETH，把买带里的 USDT 吃光后，价格会停在（或略低于）**下沿 ≈ 2500**，**不是 2550**。
2550 是「全是 USDT、还没开始买」的起点；2500 才是「USDT 换完、全是 ETH」的终点。

带下若没有别的 LP，再往下卖会因无流动性而难成交（或穿到其他池外流动性，本 hook 策略带内已空）。

## 跨区大单与拆单

- 费率在 **swap 起始价** 定一次，跨区整笔同费率；从低区一路买穿中间到高区会整笔按校准高费率收费（不会少收，但可能多收）。
- 需要避免多收：大单拆成两笔，第一笔 `sqrtPriceLimitX96 = buyUpperSqrt`（上行）或 `sellLowerSqrt`（下行），第二笔从边界起按 normal 费率成交。
- 注意 `limit == 当前 sqrtPrice` 会触发 v4 `PriceLimitAlreadyExceeded`；第一笔未耗尽时第二笔仍会按校准费率重新判定。

## 生命周期

1. 管理员 `configureRange(key, pLow, pHigh, edgeBps, normalFeePips)`（先于 initialize；要求 dynamic fee key 且 hooks=本 hook）
2. `initialize`（强制 init = `sqrt(buyUpper)`）
3. 用户/LP 加买带、可选中间带、卖带
4. 低区收 ETH →（可选）撤出转到卖带 → 高区出 ETH
```

- [ ] **Step 3: Update `README.md`**

```markdown
# EndsLimitHook

Uniswap v4 hook：每池管理员锁定 range 与费率；**初始价强制为 `pLow×(1+edge)`**（非中点）；LP 只能加在买带、可选中间带、卖带三段；中间可穿价；反手回补按起始 `sqrtPrice` 收**校准动态费率**。

**统一说法（LP 视角命名）：**

- **低区 / 买带**：用户卖 ETH，池子（LP）买 ETH
- **高区 / 卖带**：用户买 ETH，池子（LP）卖 ETH

规格：
- [docs/specs/2026-12-16-calibrated-dynamic-fee-design.md](docs/specs/2026-12-16-calibrated-dynamic-fee-design.md)
- [docs/specs/2026-11-11-admin-range-design.md](docs/specs/2026-11-11-admin-range-design.md)
- [docs/specs/2026-11-12-init-price-and-zones.md](docs/specs/2026-11-12-init-price-and-zones.md)
- [docs/specs/2026-11-12-flash-loans.md](docs/specs/2026-11-12-flash-loans.md)
玩法：[docs/liquidity-play.md](docs/liquidity-play.md)

## 机制

1. 管理员 `configureRange(key, pLow, pHigh, edgeBps, normalFeePips)`（**先于** `initialize`）
   - 池子必须是 dynamic fee：`key.fee = LPFeeLibrary.DYNAMIC_FEE_FLAG`；`key.hooks` 必须是本 hook（否则 `NotDynamicFee` / `WrongHook`）
   - `edgeBps ∈ (0, 200]`；宽度 ≥5%；严格 `buyLower < buyUpper < sellLower < sellUpper`
   - 买带 `[buyLower, buyUpper]`，卖带 `[sellLower, sellUpper]`，中间带 `[buyUpper, sellLower]`
   - 锁定 init = `sqrt(buyUpper)` ≈ `pLow×(1+edge)`（例 **2550**：此时买带 ≈100% USDT）
   - `calibratedFeePips = 1e6 - floor(A_buyQ96*1e6/A_sellQ96)`，要求 ≤ 90%；`normalFeePips < calibratedFeePips`
   - 例：pLow=2500, pHigh=3500, edge=200, spacing=60 → 校准费率 270200（27.02%），normal 可设 3000
2. `initialize` 必须用该 init sqrt，否则 `BadInitPrice`
3. 加仓只允许精确三段：`[buyLower, buyUpper]`、`[buyUpper, sellLower]`、`[sellLower, sellUpper]`
4. `beforeSwap` 按 swap 起始 `sqrtPriceX96` 选费率并总是返回 `OVERRIDE_FEE_FLAG`：
   - 上行（`zeroForOne=false`）：`sqrtPriceX96 < buyUpperSqrt` → calibrated，否则 normal
   - 下行（`zeroForOne=true`）：`sqrtPriceX96 > sellLowerSqrt` → calibrated，否则 normal
   - 等于边界时两个方向都 normal
5. 大单跨区整笔收取起始费率；需要省费时按边界 `sqrtPriceLimitX96` 拆成两笔
6. hook 不自建 LP、不托管资金；flash/atomic 路径下无 hook 本金损失（见规格 §7、§10）
7. 买带 USDT 被吃光后，现价在带**下沿 ≈ pLow（2500）**，不是 2550

## 测试

```bash
bash scripts/install-libs.sh
forge test -vv
```
```

- [ ] **Step 4: Add superseded notes to prior specs**

Append/update in `docs/specs/2026-11-12-init-price-and-zones.md` after the `Status:` line:

```markdown
Fee behavior superseded by `2026-12-16-calibrated-dynamic-fee-design.md`: pool uses dynamic fee, reverse fills pay calibrated fee, and exact middle band `[buyUpper, sellLower]` is an allowed optional LP range.
```

Append/update in `docs/specs/2026-11-12-flash-loans.md` after the date line:

```markdown
Fee behavior updated by `2026-12-16-calibrated-dynamic-fee-design.md` (see its §7, §10, §11 for calibrated-fee, boundary-flip, and JIT LP considerations).
```

Append in `docs/specs/2026-11-11-admin-range-design.md` under `## Updated by 2026-11-12` as a new bullet:

```markdown
- `configureRange` now takes `(key, pLow, pHigh, edgeBps, normalFeePips)` and requires a dynamic-fee pool key; exact middle band `[buyUpper, sellLower]` is also allowed. See `2026-12-16-calibrated-dynamic-fee-design.md`.
```

- [ ] **Step 5: Portable path self-check**

Run: `check-portable-paths --staged` before staging? Run `check-portable-paths --path docs` and `check-portable-paths --staged` after `git add`. Expected: no violations (if the binary exists; otherwise skip with a note).

- [ ] **Step 6: Final verification**

Run:

```bash
forge test -vv
forge build
bash -n scripts/anvil-swap-verify.sh
git status --short
```

Expected: all tests PASS, build succeeds, script syntax OK, only intended files changed.

- [ ] **Step 7: Commit**

```bash
git add scripts/anvil-swap-verify.sh docs/liquidity-play.md README.md docs/specs/2026-11-11-admin-range-design.md docs/specs/2026-11-12-init-price-and-zones.md docs/specs/2026-11-12-flash-loans.md docs/plans/2026-12-16-calibrated-dynamic-fee.md
(check-portable-paths --staged || true)
git commit -m "docs: update scripts and docs for calibrated dynamic fee"
```

---

## Self-Review Notes (filled by plan author)

- Spec coverage:
  - §3 dynamic fee setup → Task 2 (hook config + `beforeSwap` override), Task 3 (`test_overrideAlwaysApplied_storedLpFeeZero`).
  - §4 config/bounds/Q96/worked example → Task 1 (`test_workedExample_feeAndTicks`, fuzz), Task 2 config error tests.
  - §5 sqrtPrice fee selection + preemptive tick states → Task 2 `_beforeSwap`, Task 3 matrix + preempted boundary + ±1 wei tests.
  - §6 effective price + mapping bound → Task 3 full traversal anchor tests + partial fill widened-band tests.
  - §7 split/overcharge/boundary flip/JIT → Task 3 split tests; Task 4 flip/split/JIT tests.
  - §8 LP zones → Task 2 hook `_beforeAddLiquidity` + `EndsLimit/Boundary/Flash` tests.
  - §9 invariants I1–I6 → I1 overrides/zero stored fee; I2 fee matrix; I3 anchor tests; I4 unchanged hook permissions/no custody; I5 strict ordering Task 1; I6 calibration formula Task 1.
  - §10 flash/atomic → existing `Flash.t.sol` still runs under dynamic base + Task 4 adversarial tests.
  - §11 notes (protocol fee, Q96, preemptive tick, 100% exclusion) → Task 3/4, Task 1, Task 2 bounds.
  - §13 test plan / §14 files → Tasks 1–5.
- Placeholder scan: no TBD/TODO; every code step has concrete code. Note: the `test_FeeAdversarial` growth0 unused statements are intentional silences; compiler warnings only.
- Type consistency: `configureRange` 5-arg signature used everywhere; `BandState` field order matches `_storedFees()` destructuring (11 slots: 3 skipped, normal, calibrated, 6 skipped); `_swapAndMeasure` returns `(uint24, BalanceDelta)` used consistently; `anchorQ96` returns `uint160`, `calibratedFeePips` returns `uint24`.
