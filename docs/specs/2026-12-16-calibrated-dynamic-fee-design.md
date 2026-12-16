# EndsLimitHook — calibrated dynamic-fee design

Date: 2026-12-16
Status: implemented and verified (2026-12-16)
Scope: replaces the "reverse fill ≤ edge" behavior of the current EndsLimitHook with fee gating; band geometry and forced init stay.

## 1. Goal / non-goal

Goal:

- Low / buy band: LP buys token at low prices; if price later rises back through the buy band, the reverse fill (LP sells token in the low band) is charged a calibrated fee so that its **effective** execution price is the high band's price level.
- High / sell band: symmetric. LP sells token at high prices; if price falls back through the sell band, the reverse fill (LP buys token in the high band) is charged the calibrated fee so that its **effective** execution price is the low band's price level.
- Middle band: normal fee in both directions; LPs may provide two-way liquidity or leave it empty.
- No hook-custodied liquidity, no `modifyLiquidity` in callbacks, no vault, no keeper. The hook stays non-custodial and stateless on the swap path.
- Implementation vehicle: v4 dynamic-fee pool; `beforeSwap` returns an LP fee override.

Non-goal for this phase:

- Physically moving tokens from the buy band to the sell band (hook-owned liquidity + `modifyLiquidity` design; future option).
- Eliminating the fee on single swaps that cross several zones (mitigated by splitting swaps, §7).
- Protocol fee policy, upgradeability, cross-pool routing.

## 2. Zones and naming

`token0` = asset (e.g. ETH), `token1` = quote (e.g. USDT); human price `P = token1 / token0`.
Band names are from the LP perspective (unchanged from README).

| zone | price / tick range (example, edge 2%) | normal LP action |
|---|---|---|
| low / buy band | `[pLow, pLow*(1+edge)]` ≈ `[2500, 2550]` | user sells token, LP buys token |
| mid band | `[buyUpper, sellLower)` ≈ `[2550, 3430)` | two-way; optional LP; may be empty |
| high / sell band | `[pHigh*(1-edge), pHigh]` ≈ `[3430, 3500]` | user buys token, LP sells token |

## 3. Pool setup (dynamic fee)

- `PoolKey.fee` MUST be `LPFeeLibrary.DYNAMIC_FEE_FLAG = 0x800000` (`Uniswap/v4-core`@`d153b048868a60c2403a3ef5b2301bb247884d46`, `src/libraries/LPFeeLibrary.sol:15`). A dynamic-fee pool's stored initial LP fee is 0 (`LPFeeLibrary.sol:51-53`).
- Only dynamic-fee pools accept a `beforeSwap` fee override (`src/libraries/Hooks.sol:263`). The override value is `feePips | OVERRIDE_FEE_FLAG (0x400000)` (`LPFeeLibrary.sol:19`); without the override flag the pool falls back to the stored fee (0 for a fresh dynamic pool).
- Hook permissions stay `beforeInitialize`, `beforeAddLiquidity`, `beforeSwap` only. All delta-return and custody permissions stay false.
- No `afterInitialize` and no `updateDynamicLPFee`: every swap must receive an override from `beforeSwap` (see invariant I1).
- `configureRange` validates `key.fee.isDynamicFee()` and `address(key.hooks) == address(this)`.
- Because `fee` is part of `PoolKey`, dynamic-fee pool ids differ from the current static-fee deployments; front-ends/routers/indexers must support dynamic-fee pools.

## 4. Admin config and calibration

```solidity
function configureRange(
    PoolKey calldata key,
    uint256 pLow,
    uint256 pHigh,
    uint16 edgeBps,
    uint24 normalFeePips
) external onlyOwner
```

Validation and effects:

- One-time per `PoolId`, before `initialize` (`AlreadyConfigured`, owner-only as today).
- `BandTicks.bandsFromRange` keeps edge/width checks and tick alignment; ordering becomes strict: `buyLower < buyUpper < sellLower < sellUpper`, otherwise `BandOrder` (the mid band must have positive width).
- New errors: `NotDynamicFee()`, `WrongHook()`, `FeeTooHigh()`, `BadNormalFee()`.
- Fee bounds:
  - `calibratedFeePips <= MAX_CALIBRATED_FEE_PIPS = 900_000` (90%), else `FeeTooHigh()`.
  - `normalFeePips < calibratedFeePips`, else `BadNormalFee()` (implies `normalFeePips < 1_000_000 = MAX_LP_FEE`, `LPFeeLibrary.sol:25`).
- `initSqrtPriceX96` is still `TickMath.getSqrtPriceAtTick(buyUpper)`; `_beforeInitialize` still requires `sqrtPriceX96 == s.initSqrtPriceX96`, else `BadInitPrice`.
- `BandState` adds `uint24 normalFeePips`, `uint24 calibratedFeePips`, and the two fee thresholds `uint160 buyUpperSqrt = sqrtP(buyUpper)` (same value as `initSqrtPriceX96`) and `uint160 sellLowerSqrt = sqrtP(sellLower)`; `RangeConfigured` emits both fees.

Calibration formula (computed once in `configureRange`, stored):

- `sqrtP(t) = TickMath.getSqrtPriceAtTick(t)`; human price `P(t) = sqrtP(t)^2 / 2^192`.
- Band anchor = geometric mean of the tick-aligned band-edge prices, kept at Q96 scale (`A * 2^96`) so there is no truncation to whole price units:
  - `A_buyQ96  = FullMath.mulDiv(sqrtP(buyLower), sqrtP(buyUpper), 2^96)`
  - `A_sellQ96 = FullMath.mulDiv(sqrtP(sellLower), sqrtP(sellUpper), 2^96)`
- `calibratedFeePips = 1_000_000 - FullMath.mulDiv(A_buyQ96, 1_000_000, A_sellQ96)`.
  - i.e. `f_cal = 1 - A_buy / A_sell`, equivalently `1 - f_cal = A_buy / A_sell` (`A_buy = A_buyQ96 / 2^96`).
  - Q96 scale keeps rounding error at ≤ 1 pip. Truncating anchors to whole price units (e.g. `2521` instead of `2521.4978`) would inject hundreds of pips of error and can floor to 0 for low-price / low-decimal tokens.
  - Flooring the ratio rounds the fee up by at most 1 pip (`1e-6`).
- Anchors are raw `token1/token0` price units (same scale as `P`; the ratio `A_buy/A_sell` is scale-invariant; equal decimals assumed for the human values shown).

Worked example (`pLow = 2500`, `pHigh = 3500`, `edgeBps = 200`, `tickSpacing = 60`):

| item | value |
|---|---|
| ticks `buyLower / buyUpper / sellLower / sellUpper` | `78240 / 78420 / 81360 / 81600` |
| tick-aligned prices | `2498.91 / 2544.29 / 3413.84 / 3496.76` |
| `A_buyQ96 / 2^96`, `A_sellQ96 / 2^96` | `2521.4978`, `3455.0514` |
| `calibratedFeePips` | `270200` (27.02%) |
| low-band upward effective price range | `[3424.1, 3486.3]` vs sell band `[3413.8, 3496.8]` |
| high-band downward effective price range | `[2491.4, 2551.9]` vs buy band `[2498.9, 2544.3]` |

The effective endpoints can overshoot the opposite band edge by `1.0001^{|n_b - n_s|/2} - 1`, where `n_b`, `n_s` are the tick-aligned band tick widths (rounded tick widths differ by at most about one `tickSpacing`, plus a few ticks from the 1±edge price asymmetry). In practice this is about `1.0001^(tickSpacing/2) - 1`: 0.30% at spacing 60, ~1.0% at spacing 200; the example shows 0.30% on the high-band downward side. A full-band traversal's average execution price lands exactly on the opposite anchor (`A_sell` for low-band upward, `A_buy` for high-band downward) before fee-pip rounding.

## 5. Fee schedule (`beforeSwap`)

`_beforeSwap` stays a view callback. It reads the current `slot0.sqrtPriceX96` (via `StateLibrary.getSlot0(key.toId())`), picks the fee from `(sqrtPriceX96, params.zeroForOne)`, and returns:

```solidity
bool calibrated = params.zeroForOne
    ? sqrtPriceX96 > s.sellLowerSqrt
    : sqrtPriceX96 < s.buyUpperSqrt;
uint24 feePips = calibrated ? s.calibratedFeePips : s.normalFeePips;
return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, feePips | LPFeeLibrary.OVERRIDE_FEE_FLAG);
```

| `slot0.sqrtPriceX96` at swap start | `zeroForOne` | typical fill | fee |
|---|---|---|---|
| `< buyUpperSqrt` | `false` (price up) | LP sells token into the low band (reverse) | `calibratedFeePips` |
| `< buyUpperSqrt` | `true` (price down) | LP buys token in the low band (normal); empty space downward | `normalFeePips` |
| `[buyUpperSqrt, sellLowerSqrt]` | `false` (price up) | mid LP sells / crosses empty middle / high band sells (normal) | `normalFeePips` |
| `[buyUpperSqrt, sellLowerSqrt]` | `true` (price down) | mid LP buys / crosses empty middle / low band buys (normal) | `normalFeePips` |
| `> sellLowerSqrt` | `false` (price up) | LP sells token in the high band (normal); empty space upward | `normalFeePips` |
| `> sellLowerSqrt` | `true` (price down) | LP buys token in the high band (reverse) | `calibratedFeePips` |

Boundary convention (`buyUpperSqrt = sqrtP(buyUpper)`, `sellLowerSqrt = sqrtP(sellLower)`):

- `sqrtPriceX96 == buyUpperSqrt`: top of the low band = bottom of the mid band. An upward swap starting here gets `normalFeePips` (it cannot fill the low band); a downward swap gets `normalFeePips` (normal LP buy).
- `sqrtPriceX96 == sellLowerSqrt`: bottom of the high band. A downward swap starting here gets `normalFeePips`: the high-band position has zero quote at its lower edge, and v4 crosses the tick (removing its liquidity) before any fill, so it cannot sell the high-band inventory. An upward swap gets `normalFeePips` (normal LP sell).
- Why `sqrtPriceX96`, not `tick`: v4 preemptively decrements the stored tick on downward tick crossings (`src/libraries/Pool.sol:409-434`, line 431: `result.tick = zeroForOne ? step.tickNext - 1 : step.tickNext`). The states `(sqrtPriceX96 = buyUpperSqrt, tick = buyUpper - 1)` and `(sqrtPriceX96 = sellLowerSqrt, tick = sellLower - 1)` are reachable after a downward swap ends exactly at a boundary sqrt price. A tick comparison (`tick < buyUpper`) would charge those states the calibrated fee even though they cannot fill the reverse band, and would wrongly treat a split swap as still gated. The sqrt-price comparison is exact at the boundary and matches what the pool can actually fill.
- The conditions are strict (`<` / `>`), not "price inside the band". This also blocks the bypass where price is parked below `buyLower` or above `sellUpper` (empty tick space) and a swap starts there at normal fee: those prices are still `< buyUpperSqrt` / `> sellLowerSqrt`.

## 6. Why the fee is calibrated (effective price)

v4 charges the swap fee on the input currency (`src/libraries/SwapMath.sol:64-82`; exact-out grosses up the fee on input, `SwapMath.sol:103-104`). With fee `f`, pool execution average price `P_avg` over the filled range:

- upward swap (input quote, LP sells): trader pays `Q` quote for `Q*(1-f)/P_avg` token, so `P_eff = P_avg / (1 - f)`.
- downward swap (input token, LP buys): trader sells `Q` token for `Q*(1-f)*P_avg` quote, so `P_eff = P_avg * (1 - f)`.

The same formulas hold for exact-out swaps. With `1 - f_cal = A_buy / A_sell`:

- Low band upward fill: `P_eff = P_avg * A_sell / A_buy`. Since `P_avg` lies in `[P(buyLower), P(buyUpper)]`, `P_eff` maps into the high band range up to tick-rounding overshoot `1.0001^{|n_b - n_s|/2} - 1` (§4). A full-band traversal has `P_avg = A_buy` (constant-liquidity property of full-range traversal), so `P_eff = A_sell` exactly before rounding.
- High band downward fill: `P_eff = P_avg * A_buy / A_sell`, mapping `P_avg ∈ [P(sellLower), P(sellUpper)]` into the buy band range with the same overshoot bound.

Economic meaning: a low-band reverse fill is only attractive to a taker once the external price has reached the high band's price level, and the LP is paid that effective high-band price (fee included). A high-band buyback only triggers once the external price has dropped to the low band's price level, and the LP pays that effective low-band price. In between, the calibrated fee is an economic wall, not a revert.

Fee token and accounting:

- Low-band upward swaps take the fee in quote (token1); high-band downward swaps take the fee in token (token0). This matches the compensation direction for the LP giving up asset / receiving asset.
- Fees accrue pro-rata to in-range liquidity along the swap path via `feeGrowthGlobal` (`src/libraries/Pool.sol:400-406`). They are not auto-compounded; LPs collect via their position.
- If a protocol fee is enabled by the PoolManager owner, `swapFee = calculateSwapFee(lpFee)` (`Pool.sol:307`); the effective fee is then slightly different from the nominal override and the calibration becomes approximate. Default protocol fee is 0, and protocol-fee policy is out of scope; this is documented and covered by a note/test.

## 7. v4 constraint: one fee per swap, fixed at the swap start price

Facts (verified against `Uniswap/v4-core`@`d153b048868a60c2403a3ef5b2301bb247884d46`):

- `PoolManager.swap` calls `beforeSwap` once (`src/PoolManager.sol:202`); the hook picks the fee once from the swap-start `sqrtPriceX96`.
- `lpFeeOverride` is read into one `lpFee` before the tick loop (`src/libraries/Pool.sol:303-307`); every step of that swap uses the same fee.
- With zero liquidity, `computeSwapStep` moves price to the target with `amountIn = 0`, `feeAmount = 0` (`SwapMath.sol:58-74` with zero-liquidity deltas), and the swap loop continues; so crossing empty ticks charges no fee and yields no output.

The phrase "one fee per swap, fixed at the start tick" is exact in v4, except the selector is the start `sqrtPriceX96` rather than the stored `tick` (§5 explains why the tick alone is not safe).

Consequences:

1. **No undercharge / no bypass.** An upward swap can only fill the low band if its start `sqrtPriceX96 < buyUpperSqrt` (upward swaps only increase sqrt price; low-band ticks are `< buyUpper`). A downward swap can only fill the high band if its start `sqrtPriceX96 > sellLowerSqrt` (at or below `sellLowerSqrt` the high-band position holds zero quote and is crossed before any fill; downward swaps only decrease sqrt price). Therefore every reverse fill in either band is executed by a swap that received `calibratedFeePips` for its whole amount. Parking price below `buyLower` or above `sellUpper` does not change the start-price condition (`< buyUpperSqrt` / `> sellLowerSqrt`), so it cannot buy a normal-fee reverse fill.
2. **Overcharge on single cross-zone swaps.** A single swap that starts on the gated side and continues across a fee boundary pays the calibrated fee on everything, including fills in the next zone that should be normal. Example: upward swap starting inside the low band and running through the mid and high band pays `calibratedFeePips` on the high-band fills too. This only overcharges (never undercharges); the extra fee goes to in-range LPs.
   - Fix for integrators: split at the boundary sqrt price.
     - Upward: swap A with limit `buyUpperSqrt` (calibrated fee on the low band only; ends at `sqrtPriceX96 == buyUpperSqrt`), then swap B starts at `buyUpperSqrt` and gets `normalFeePips`.
     - Downward: swap A with limit `sellLowerSqrt` (calibrated fee on the high band only; ends at `sqrtPriceX96 == sellLowerSqrt`), then swap B starts at `sellLowerSqrt` and gets `normalFeePips`.
   - Caveats: only split when current `sqrtPriceX96` is strictly on the gated side; a limit equal to the current price reverts `PriceLimitAlreadyExceeded` (`Pool.sol:324,333`). If swap A exhausts its amount before reaching the boundary, swap B still starts on the gated side and pays the calibrated fee; integrators should re-read the post-swap `sqrtPriceX96` / reached-boundary condition before setting the fee expectation or stopping.
   - Sophisticated arbitrage will split; naive single-swap routers pay the overcharge (to LPs) and should be documented.
3. **Fee-tier boundary flip (price manipulation).** Because the tier is a step function of `slot0.sqrtPriceX96`, a swap just before a victim's swap can move the start price across the boundary and flip the victim's **whole-swap** fee from normal to calibrated (or back).
   - Upward victim: tier flips from normal to calibrated if the start price ends up `< buyUpperSqrt` (price nudged 1 wei below the boundary, e.g. limit `buyUpperSqrt - 1`).
   - Downward victim: tier flips from normal to calibrated if the start price ends up `> sellLowerSqrt` (price nudged 1 wei above the boundary, e.g. limit `sellLowerSqrt + 1`).
   - Cost of the nudge can be near zero when the middle is empty: a swap can move price across zero-liquidity ticks with zero input and zero fee (`SwapMath` zero-liquidity step above) up to the boundary, and stepping 1 wei into the band costs only the tiny input for that 1-wei price step. If the mid band holds liquidity, the nudge requires swapping through that inventory and back (round-trip cost ≈ 2 × normalFee × mid notional + slippage; flash-loanable capital, but a real cost).
   - Impact: victim with a slippage guard reverts (griefing / gas burn); victim without a guard pays the calibrated fee (≈27% in the example) on the whole amount to in-range LPs. An attacker can capture part of that overcharged fee by adding JIT liquidity in the affected band just before the victim's swap and removing it right after in the same transaction (or by holding in-range LP). No hook or pool principal is stolen; the loss is bounded by the victim's slippage tolerance. Flash loans lower the capital cost when mid liquidity exists.
   - Mitigations:
     - Integrator swap splitting at boundaries (§7.2) plus tight slippage limits: a nudged victim's first micro-split pays the calibrated fee only on the tiny boundary sliver, then continues at normal fee; without splitting, the whole swap is exposed to the cliff. JIT LP then captures fee only on the sliver.
     - Mid band liquidity makes the nudge expensive (round-trip + slippage), but the hook cannot force it.
     - Optional hardening (not default, see §12): threshold buffer inside each band (leaks a slice at normal fee), or revert swaps whose price limit crosses a fee boundary (enforced split; adds revert/DoS surface), or hook-owned liquidity hard version.
   - Default position for v1: accept this as a documented residual risk, add tests pinning the behavior and the split mitigation, and state the integration requirement in docs.

## 8. LP and init behaviour

- `beforeAddLiquidity` allows exactly three ranges: `[buyLower, buyUpper]`, `[buyUpper, sellLower]`, `[sellLower, sellUpper]`; anything else reverts `RangeLocked`. Removing liquidity is not gated (as today).
- `_beforeInitialize` is unchanged: pool must be configured and `sqrtPriceX96 == initSqrtPriceX96` (init at `buyUpper`).
- The hook never calls `modifyLiquidity`, `take`, `settle`, `mint`, or `burn`; it holds no token balances or ERC-6909 claims.
- Mid band LP is optional. At init price `buyUpper` (bottom of the mid range), a full mid-band position is 100% token0.

## 9. Invariants

- **I1** Every swap on a configured pool receives a fee override with `OVERRIDE_FEE_FLAG` set; `feePips ∈ {normalFeePips, calibratedFeePips}`; `normalFeePips < calibratedFeePips <= 900_000 < MAX_LP_FEE (1_000_000)`. The hook never calls `updateDynamicLPFee`, and the stored dynamic-pool fee stays 0 (`LPFeeLibrary.sol:51-56`); a missing override flag would fall back to 0 fee.
- **I2** Every swap that can fill the low band in the LP-sell direction (`zeroForOne == false`, start `sqrtPriceX96 < buyUpperSqrt`) gets `calibratedFeePips`; every swap that can fill the high band in the LP-buy direction (`zeroForOne == true`, start `sqrtPriceX96 > sellLowerSqrt`) gets `calibratedFeePips`. No other swap gets `calibratedFeePips`.
- **I3** A full-band traversal's effective reverse-fill price equals the opposite band anchor before fee-pip rounding (`P_eff = A_sell` for low-band upward, `P_eff = A_buy` for high-band downward). Partial-fill mapped endpoints can overshoot the opposite band edges by `1.0001^{|n_b - n_s|/2} - 1` (about 0.30% at spacing 60, ~1.0% at spacing 200); the exact per-config deviation is covered by tests.
- **I4** Hook holds no funds, no positions, no claims; swap callbacks are view and perform no state writes, no external calls except reading `slot0`.
- **I5** Init sqrt price equals `TickMath.getSqrtPriceAtTick(buyUpper)`; LP ranges are only the three exact zone ranges `[buyLower, buyUpper]`, `[buyUpper, sellLower]`, `[sellLower, sellUpper]`.
- **I6** `calibratedFeePips = 1e6 - floor(A_buyQ96 * 1e6 / A_sellQ96)`, with `A_buyQ96 = floor(sqrtP(buyLower) * sqrtP(buyUpper) / 2^96)` and `A_sellQ96 = floor(sqrtP(sellLower) * sqrtP(sellUpper) / 2^96)`; `A_buyQ96 < A_sellQ96` is guaranteed by strict band ordering.

## 10. Flash-loan review

Hook has no custody and no custom accounting (`beforeSwapReturnDelta = afterSwapReturnDelta = false`, zero delta returned), so there is no hook balance/claim to drain and no delta accounting to inflate.

| path | what attacker tries | result |
|---|---|---|
| Flash quote -> upward swap | Buy token cheap across empty middle | If start `sqrtPriceX96 < buyUpperSqrt`: pays calibrated fee. If start `>= buyUpperSqrt`: only high-band LP token is filled at high prices, normal fee. Empty ticks yield 0 output and 0 fee. No cheap token. |
| Flash token -> sell into low band -> buy back | Drain bid then reverse | Sell leg normal fee (LP buys); buy-back starts `< buyUpperSqrt` and pays calibrated fee; round trip loses spread + fees. |
| Flash token -> buy high band -> sell back | Mirror | Buy leg normal; sell-back starts `> sellLowerSqrt` and pays calibrated fee. Loses. |
| Atomic round trip inside one pool | Buy high band then sell back, or sell low band then buy back | Every reverse leg pays calibrated fee; loses spread + fees. |
| Flash -> add liquidity in mid/ends | Bypass geometry | Ranges locked to the three exact bands; normal LP economics; no hook custody to steal. |
| Flash -> nudge price 1 wei past a fee boundary before victim swap | Flip victim fee tier (grief / LP fee capture) | Possible; no hook/pool principal loss; loss bounded by victim slippage; see §7.3 for impact and mitigations. |
| Flash -> JIT add LP in band, nudge price, victim swaps, remove LP | Capture inflated fee from overcharged victim | Possible when victim does not split / has loose slippage; no principal loss; bounded by victim slippage and fee tier; splitting reduces capture to a sliver (see §7.3). |
| Flash -> price drive to push through band | Force fills / liquidations | Fills limited to band inventory and bounded by calibrated fee; no free round trip. |
| Multiple swaps in one unlock | Reuse a stale fee tier or avoid override | Each `PoolManager.swap` invokes `beforeSwap` separately and recomputes the fee from the current `slot0.sqrtPriceX96`; the override is per swap and never persisted (hook never calls `updateDynamicLPFee`; stored fee stays 0). |
| Reentrancy / read-only reentrancy | Exploit callback | `_beforeSwap` is view; only reads `slot0` through PoolManager extload; no state mutations, no token calls. |
| Donation / ERC-6909 tricks | Capture fees/inflate balances | No hook accounting; donations are standard pool behavior, no hook surface. |

Conclusion: no flash-loan path can drain the hook or break the calibrated pricing. The only flash-relevant hazards are griefing and LP-fee capture around a fee-tier boundary flip (including JIT LP capture) (§7.3); neither steals hook or pool principal, and both are bounded by the victim's slippage tolerance and mitigated by swap splitting.

## 11. Other risks / notes

- **Dynamic-fee pool integration**: `PoolKey.fee = DYNAMIC_FEE_FLAG` creates a different pool id; routers, aggregators, and quoters must support dynamic-fee pools and should split cross-zone swaps per §7.2.
- **Override is per swap, never persisted**: `lpFeeOverride` is read once per `PoolManager.swap` (`Pool.sol:303-307`); the hook never calls `updateDynamicLPFee` and the dynamic pool's stored fee stays 0 (`LPFeeLibrary.sol:51-56`). Multiple swaps in one unlock each recompute the fee from the price at their own start.
- **No-override fallback**: any code path returning without `OVERRIDE_FEE_FLAG` silently uses stored fee 0. Guard with tests that assert every swap's effective fee.
- **100% fee is excluded**: `calibratedFeePips <= 900_000` and `normalFeePips < calibratedFeePips`; an exact-out swap at 100% fee reverts `InvalidFeeForExactOut` (`Pool.sol:310-316`), and an exact-in swap at 100% moves no price. The 90% cap keeps both away from this edge and bounds worst-case calibration.
- **Precision**: fee is `uint24` pips (1e-6). Q96 anchors keep the calibration rounding error at ≤ 1 pip (rounding up, harmless for LPs). `BandTicks.humanFromTick` floors to whole price units and is a display/helper function only — calibration must go through the Q96 anchor formula, not `humanFromTick`. Low-price / low-decimal tokens are covered by tests.
- **Extreme ranges**: very wide `pHigh/pLow` drives `f_cal` above 90% and is rejected by `FeeTooHigh`; admin must narrow the range or choose a different design.
- **Exact-out**: valid at `f < 100%`; input is grossed up by `1/(1-f)`; users need normal slippage limits (their obligation, not hook-enforced).
- **Fee amount is constant per pool**: `calibratedFeePips` is computed once from configured band anchors, not from spot price. There is no oracle/spot manipulation of the fee value itself; only the tier selection depends on `slot0.sqrtPriceX96` (§7.3).
- **Preemptive tick decrement at boundaries**: the stored tick after a downward swap ending exactly at a tick is `tickNext - 1` (`Pool.sol:409-434`, line 431), while the sqrt price is exact. Fee selection therefore uses `sqrtPriceX96`, never `tick`; tests must pin the reachable boundary states: at `sqrtPriceX96 == buyUpperSqrt`, both `tick == buyUpper` and `tick == buyUpper - 1`; at `sqrtPriceX96 == sellLowerSqrt`, both `tick == sellLower` and `tick == sellLower - 1`.
- **Protocol fee**: if the PoolManager owner enables a protocol fee, `swapFee = calculateSwapFee(lpFee)` (`Pool.sol:307`) differs slightly from the nominal override; calibration becomes approximate. Default is 0 and policy is out of scope.
- **Admin**: one-time `configureRange`; owner key is trusted as today; no mid-swap reconfiguration.

## 12. Reviewer defaults (accepted for v1)

1. Boundary fee-flip (§7.3) accepted as a documented residual risk, with split guidance and tests.
2. Mid-band LP is allowed on the exact range `[buyUpper, sellLower]`.
3. Bounds enforced: `calibratedFeePips <= 900_000`, `normalFeePips < calibratedFeePips`.

## 13. Test plan (implementation phase)

- **Config / validation**
  - rejects non-dynamic pool fee (`NotDynamicFee`), wrong hook address, edge > 200 bps, width < 5%, ordering that leaves no mid band (`BandOrder`), `normalFeePips >= calibratedFeePips`, `calibratedFeePips > 900_000`, second configure, initialize before configure, wrong init price.
  - accepts valid config and emits expected fees/anchors.
- **Calibration math**
  - unit tests for anchors/fee against the worked example (tick-aligned spacing 60 and spacing 10); fuzz random valid ranges: `normal < calibrated <= 900_000`; fee pips rounding; exact Q96 formula check.
  - low-price / low-decimal token tests (e.g. 6-decimal quote, small `pLow`) proving the Q96 anchors never floor to 0 and fee stays within 1 pip of the exact ratio.
  - mapping fuzz across tick spacings (e.g. 10, 60, 120, 200): full traversal average `P_eff` equals opposite anchor; partial-fill endpoints stay within opposite band edges widened by `1.0001^{|n_b - n_s|/2}` (stored band tick widths).
  - exact-in and exact-out swaps: low-band upward swap effective price ≈ high band; high-band downward swap effective price ≈ buy band; partial fills.
- **Fee selection matrix**
  - for representative prices: below `buyLower`, inside low band, at `buyUpperSqrt`, inside mid, at `sellLowerSqrt`, inside high band, above `sellUpper`; both directions; assert exact fee charged (via swap accounting / fee growth or mock manager test).
  - reachable boundary states with preemptive tick decrement: `(sqrt = buyUpperSqrt, tick = buyUpper)` and `(sqrt = buyUpperSqrt, tick = buyUpper - 1)`; `(sqrt = sellLowerSqrt, tick = sellLower)` and `(sqrt = sellLowerSqrt, tick = sellLower - 1)`; plus 1-wei offsets `buyUpperSqrt ± 1`, `sellLowerSqrt ± 1`; assert normal at exact boundaries and calibrated strictly inside the gated side.
- **No bypass**
  - push price below `buyLower` through low band into empty ticks, then upward swap: still calibrated fee.
  - push price above `sellUpper`, then downward swap: still calibrated fee.
- **Single-swap overcharge & split behaviour**
  - one upward swap from inside low band through high band pays calibrated fee on the whole input (pin behavior).
  - two-swap split at `buyUpperSqrt` pays calibrated fee on low-band part and normal fee on the remainder; mirror for downward split at `sellLowerSqrt`.
  - split caveats: limit equal to current price reverts `PriceLimitAlreadyExceeded`; if swap A runs out of amount before the boundary, swap B still pays calibrated fee (re-evaluation test).
  - boundary-flip demonstration: a 1-wei nudge past the boundary in an empty middle flips the next swap's fee tier; JIT LP add/remove captures part of the overcharged fee; split mitigation bounds calibrated fee to the sliver.
- **Flash / atomic paths**
  - atomic round trips lose value; crossing empty middle yields no cheap fill and zero fee on empty steps; cannot add LP outside the three ranges; no hook balances; multiple swaps in one unlock each re-evaluate the fee from current price.
- **Override invariant**
  - fuzz/assert every swap in a configured pool uses `OVERRIDE_FEE_FLAG` and fee ≤ `MAX_LP_FEE`; normal fee 0 case accepted; confirm swap after config never falls back to stored fee 0 silently (`updateDynamicLPFee` never called, stored fee remains 0).
- **Legacy suite**
  - update `test/EndToEndBase.sol` fixtures to dynamic-fee pool keys and new `configureRange` signature; update `EndsLimit.t.sol`, `Boundary.t.sol`, `ComparePaths.t.sol`, `Flash.t.sol` expectations; anvil scripts expecting `SwapNotSupported`/static fee must be updated.

## 14. Files expected to change during implementation (not now)

- `src/EndsLimitHook.sol` — config signature/state/event, fee selection in `_beforeSwap`, validation.
- `src/libraries/BandTicks.sol` — calibration helper, strict band ordering if enforced there.
- `test/EndToEndBase.sol`, `test/*.t.sol`, new fee-calibration tests.
- `script/*.s.sol`, `scripts/anvil-swap-verify.sh`.
- `README.md`, `docs/liquidity-play.md`, prior specs marked superseded where fee behavior changes.

## 15. Review log

- 2026-12-16 draft written.
- 2026-12-16 self-review #1: fixed mid-band interval notation to `[buyUpper, sellLower)`; fixed atomic round-trip wording; added notes that fee value is not spot-dependent and that boundary-tick crossing bookkeeping must be pinned by tests. Math (anchors, fee pips, effective-price mapping) re-derived by hand and cross-checked with the numeric example. Independent review pending.
- 2026-12-16 independent adversarial review #1 (findings and resolutions):
  - Major: anchor formula truncated `sqrt(P_lo*P_hi)` to whole price units (`mulDiv(..., 2^192)`), injecting hundreds of pips of error and flooring to 0 for low-price / low-decimal tokens. Resolved: Q96 anchors (`mulDiv(sqrtP_lo, sqrtP_hi, 2^96)`) and fee from `A_buyQ96/A_sellQ96`; §4, I6, §11 precision note; tests added for low-price/low-decimal tokens.
  - Major: tick-based fee gate misclassifies reachable boundary states because v4 preemptively decrements `tick` on downward crossings (`Pool.sol:431`), and breaks upward split swaps (`PriceLimitAlreadyExceeded`). Resolved: fee rule now uses strict `sqrtPriceX96` comparisons against `buyUpperSqrt` / `sellLowerSqrt`; boundary convention, split limits, invariants, and tests updated.
  - Major: "±0.5%" mapping tolerance not general across tick spacings. Resolved: general bound `1.0001^{|n_b - n_s|/2} - 1` in terms of tick-aligned band widths (about `1.0001^(tickSpacing/2) - 1`: 0.30% at spacing 60, ~1.0% at spacing 200, plus a few ticks of 1±edge asymmetry); full-traversal anchor exactness stated separately; §4, §6, I3, §13 mapping fuzz updated.
  - Major: boundary-flip profit model understated JIT LP amplification. Resolved: §7.3 and §10 now include JIT add/remove fee capture; nudge cost with mid liquidity stated as round trip (~2×normalFee×mid notional + slippage); mitigation notes JIT captures only the sliver when split.
  - Minor: split swap A amount-exhaustion caveat added (§7.2); `PriceLimitAlreadyExceeded` limit-equals-current caveat added; multi-swap-in-one-unlock re-evaluation row added to §10; `updateDynamicLPFee` never called / stored fee 0 note added (I1, §10, §11); protocol-fee `swapFee = calculateSwapFee(lpFee)` approximation note added (§6, §11, tests); line refs corrected (`Pool.sol:310-316`, `LPFeeLibrary.sol:51-56`); `humanFromTick` flooring vs Q96 calibration noted (§11).
- 2026-12-16 self-review #2: re-checked revised spec for internal consistency (formula, fee table, boundary states, split limits, invariants, tests, flash table); no placeholders left. No code changes made; awaiting user review before writing-plans.
- 2026-12-16 implementation complete: Tasks 1–5 implemented; `forge build` and `forge test` pass (65 tests across 8 suites); stress fuzz 500 runs mapping / 2000 runs calibration pass. Anvil end-to-end (`scripts/anvil-swap-verify.sh`) confirms normal fee `3000` on low-zone sell and calibrated fee `270200` on reverse buy. Post-implementation independent review #2 found 3 Important follow-ups, all resolved: vacuous stored-fee test now reads the fresh hook (plus event / `AlreadyConfigured` / zero-normal-fee tests), calibration assertions now pin the exact Q96 formula and low-raw-price anchors, and mapping fuzz covers tick spacings 10/60/120/200 for full and partial traversals; obsolete `AnvilSwapSuccess` was removed and the fixture/script now pass fees and spacing without hardcoded expectations. Minor cleanups: spec status/defaults, stale reverse-fill wording, dead test variables, `sqrtPriceFromHuman` overflow guard.
