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
