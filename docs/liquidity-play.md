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
