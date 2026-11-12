#!/usr/bin/env bash
set -euo pipefail

# End-to-end run against a local anvil fork of Base mainnet: every step is a real
# transaction, mined under the fork's own block and transaction gas limits.
#
#   BASE_RPC_URL=<archive-capable Base RPC> ./script/e2e-fork.sh
#
# Needs Foundry >= 1.8.4 (Base's stock tokens are native precompiles). Set
# FOUNDRY_BIN to the directory holding forge/cast/anvil if they are not on PATH.
# Run during the US market session, so every stock has a live price.

BIN="${FOUNDRY_BIN:-./.tools/foundry-v1.9.0}"
PORT="${E2E_PORT:-8546}"
RPC="http://127.0.0.1:$PORT"
STATE="deployments/e2e-fork.json"

USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
POOL_MANAGER=0x498581fF718922c3f8e6A244956aF099B2652b2b   # holds millions of USDC
FOUNDER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266          # anvil dev accounts 0..3
AGENT=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
OWNER=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
TRADER=0x90F79bf6EB2c4f870365E785982E1f101E93b906

mkdir -p deployments
rm -f "$STATE"

"$BIN/anvil" --fork-url "$BASE_RPC_URL" --hardfork base:Cobalt --port "$PORT" --auto-impersonate --silent &
ANVIL_PID=$!
trap 'kill $ANVIL_PID 2>/dev/null || true' EXIT

for _ in $(seq 1 100); do
    "$BIN/cast" block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
    sleep 0.3
done
echo "anvil fork of Base at block $("$BIN/cast" block-number --rpc-url "$RPC")"

# Test USDC for the four accounts, taken from the v4 PoolManager.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_setBalance "$POOL_MANAGER" 0x56BC75E2D63100000 >/dev/null
fund() {
    "$BIN/cast" send "$USDC" "transfer(address,uint256)" "$1" "$2" --from "$POOL_MANAGER" --unlocked --rpc-url "$RPC" >/dev/null
}
fund "$FOUNDER" 2000000000
fund "$OWNER" 151500324
fund "$TRADER" 5000000000

tick() {
    "$BIN/cast" rpc --rpc-url "$RPC" evm_increaseTime 2 >/dev/null
    "$BIN/cast" rpc --rpc-url "$RPC" evm_mine >/dev/null
}

stage() {
    echo
    echo "=== $1: $2"
    "$BIN/forge" script script/E2EFork.s.sol:E2EFork --sig "$1()" --rpc-url "$RPC" --broadcast --slow 2>&1 \
        | grep -E "Error|error|revert|ONCHAIN EXECUTION COMPLETE|Paid:|gas used|plan in notice" | grep -v "^$" | tail -4
    tick
}

stage stage1 "deploy kernel, Bankr index module and a DAC"
stage stage2 "DAC proposals: approve the module, admit an agent"
stage stage3 "founder creates a stock index, agent opens the deal, founder offers the roles"
stage stage4 "DAC activates the deal; public buys, stakes; fees collected; swap proposed"
stage stage5 "agents pass the swap; DAC is asked to cancel it"

echo
"$BIN/forge" script script/E2EFork.s.sol:E2EFork --sig "check5()" --rpc-url "$RPC" 2>&1 | grep -E "plan in notice|Error|revert" || true

stage stage6 "DAC message cancels the plan"

echo
echo "=== final state"
"$BIN/forge" script script/E2EFork.s.sol:E2EFork --sig "verify()" --rpc-url "$RPC" 2>&1 | grep -A20 "== Logs ==" || {
    echo "verification failed"
    exit 1
}
