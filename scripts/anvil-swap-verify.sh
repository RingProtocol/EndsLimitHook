#!/usr/bin/env bash
# Deploy the dynamic-fee fixture on anvil, then cast-send swaps on the single main pool.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RPC="${RPC_URL:-http://127.0.0.1:8545}"
PK="${PRIVATE_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}"
LOG="$ROOT/broadcast/anvil-swap-verify.log"
REPORT_SNIP="$ROOT/broadcast/anvil-swap-tx-summary.md"
cd "$ROOT"
mkdir -p "$ROOT/broadcast"

if ! curl -s -X POST "$RPC" -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}' | grep -q result; then
  echo "anvil not running on $RPC" >&2
  exit 1
fi
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }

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
NORMAL_FEE=$(pick_u normalFee)
CAL_FEE=$(pick_u calFee)
SPACING=$(pick_u spacing)
SWAP_TOPIC=$(cast keccak "Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)")

echo "caller=$CALLER hook=$HOOK sellLim=$SELL_LIM buyLim=$BUY_LIM normalFee=$NORMAL_FEE calFee=$CAL_FEE spacing=$SPACING"

# v4 dynamic fee flag = 0x800000 = 8388608
KEY="($C0,$C1,8388608,$SPACING,$HOOK)"

send_ok() {
  local label="$1"
  local expected_fee="$2"
  shift 2
  local out hash status receipt data fee_hex fee
  if ! out=$(cast send "$@" --private-key "$PK" --rpc-url "$RPC" 2>&1); then
    echo "$out" >&2
    echo "$label cast send failed" >&2
    exit 1
  fi
  hash=$(echo "$out" | rg -o 'transactionHash[[:space:]]+0x[0-9a-fA-F]+' | awk '{print $2}' | head -1)
  status=$(echo "$out" | rg -o 'status[[:space:]]+[0-9]+' | awk '{print $2}' | head -1)
  receipt=$(cast receipt "$hash" --json --rpc-url "$RPC")
  data=$(echo "$receipt" | jq -r --arg t "$SWAP_TOPIC" '.logs[] | select(.topics[0] == $t) | .data' | head -1)
  if [ -z "$data" ] || [ "$data" = "null" ]; then
    echo "no Swap log for $label" >&2
    exit 1
  fi
  fee_hex="${data: -8}"
  fee=$((16#$fee_hex))
  echo "$label hash=$hash status=$status fee=$fee expectedFee=$expected_fee"
  echo "| $label | \`$hash\` | $status | $fee (expected $expected_fee) |" >> "$REPORT_SNIP"
  if [ "$status" != "1" ] || [ "$fee" != "$expected_fee" ]; then
    echo "FAILED $label status=$status fee=$fee expectedFee=$expected_fee" >&2
    exit 1
  fi
}

: > "$REPORT_SNIP"
echo "## Anvil swap txs (cast)" >> "$REPORT_SNIP"
echo "" >> "$REPORT_SNIP"
echo "| case | tx | status | swap fee (pips) |" >> "$REPORT_SNIP"
echo "|---|---|---|---|" >> "$REPORT_SNIP"

# Low zone: user sells token0 into buy band (normal fee).
send_ok "low_zone_sell_eth" "$NORMAL_FEE" \
  "$CALLER" "swap((address,address,uint24,int24,address),bool,int256,uint160)" \
  "$KEY" true -1000000000000000000 "$BUY_LIM"

# Reverse upward from below buyUpper pays calibrated fee.
send_ok "reverse_buy_from_low_calibrated" "$CAL_FEE" \
  "$CALLER" "swap((address,address,uint24,int24,address),bool,int256,uint160)" \
  "$KEY" false -1000000000000000000 "$SELL_LIM"

echo "Wrote $REPORT_SNIP"
cat "$REPORT_SNIP"
