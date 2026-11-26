#!/usr/bin/env bash
set -euo pipefail

# End-to-end run against a local anvil fork of Base mainnet: every step is a real
# transaction, mined under the fork's own block and transaction gas limits.
#
#   BASE_RPC_URL=<archive-capable Base RPC> ./script/e2e-fork.sh
#
# Needs Foundry >= 1.8.4 (Base's stock tokens are native precompiles) and
# `pnpm install`. Set FOUNDRY_BIN to the directory holding forge/cast/anvil if
# they are not on PATH.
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

# Bankr's indexes of stocks trade only while their prices are fresh, which is
# during the US market session. Outside it, fork a block from inside one:
# E2E_FORK_BLOCK=<number>. The upstream node has to serve that block's state.
"$BIN/anvil" --fork-url "$BASE_RPC_URL" ${E2E_FORK_BLOCK:+--fork-block-number "$E2E_FORK_BLOCK"} \
    --hardfork base:Cobalt --port "$PORT" --auto-impersonate --silent &
ANVIL_PID=$!
trap 'kill $ANVIL_PID 2>/dev/null || true' EXIT

for _ in $(seq 1 100); do
    "$BIN/cast" block-number --rpc-url "$RPC" >/dev/null 2>&1 && break
    sleep 0.3
done
# The node that answers has to be the one started here: with the port taken,
# anvil exits, and what follows (time jumps, impersonation, deployments) would
# be done to whatever else listens there.
kill -0 "$ANVIL_PID" 2>/dev/null || { echo "anvil did not start: is port $PORT in use?" >&2; exit 1; }
echo "anvil fork of Base at block $("$BIN/cast" block-number --rpc-url "$RPC")"

# Chain time moves by this script's steps, not by how long the machine takes
# over them: one second a block, and `advance` for the waits. A run is then the
# same on a slow machine as on a fast one, and the index's prices are as fresh
# at each step as the steps themselves say.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_setBlockTimestampInterval 1 >/dev/null
# Fee estimates look ten blocks back. With that many blocks of its own the
# node answers by itself; otherwise it asks the upstream for the history of
# the blocks before the fork, which is served for recent blocks only.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_mine 0xc >/dev/null

# Test USDC for the four accounts, taken from the v4 PoolManager.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_setBalance "$POOL_MANAGER" 0x56BC75E2D63100000 >/dev/null
fund() {
    "$BIN/cast" send "$USDC" "transfer(address,uint256)" "$1" "$2" --from "$POOL_MANAGER" --unlocked --rpc-url "$RPC" >/dev/null
}
fund "$FOUNDER" 2000000000
fund "$OWNER" 151500324
fund "$TRADER" 5000000000

advance() {
    local now
    now=$("$BIN/cast" block latest --field timestamp --rpc-url "$RPC")
    "$BIN/cast" rpc --rpc-url "$RPC" evm_setNextBlockTimestamp $((now + $1)) >/dev/null
    "$BIN/cast" rpc --rpc-url "$RPC" evm_mine >/dev/null
}
tick() { advance 2; }

# A stage that passes in simulation can still fail on the chain. The script
# output names the transaction and nothing else: show what it ran into.
explain_failure() {
    local hash
    hash=$(printf '%s\n' "$1" | sed -n 's/.*Transaction Failure: \(0x[0-9a-f]\{64\}\).*/\1/p' | head -1)
    [ -n "$hash" ] || return 0
    echo "--- the failed transaction, $hash:"
    "$BIN/cast" run "$hash" --rpc-url "$RPC" 2>&1 | grep -E "Revert|revert|Error|OutOfGas|← \[" | tail -12 || true
}

# An approval sent with too little gas for an evaluator's start fails as a
# whole, and the kernel wants gas in hand for the hooks it guarantees. A
# wallet's gas estimate finds that by itself. forge sets the limit from what
# its simulation used, which can be too little, so the stage that approves the
# deal asks for a wider margin (third argument, in percent).
stage() {
    local out
    echo
    echo "=== $1: $2"
    out=$("$BIN/forge" script script/E2EFork.s.sol:E2EFork --sig "$1()" --rpc-url "$RPC" --broadcast --slow \
        --gas-estimate-multiplier "${3:-130}" 2>&1) || {
        printf '%s\n' "$out" | grep -E "Error|error|revert" | tail -4
        explain_failure "$out"
        exit 1
    }
    printf '%s\n' "$out" | grep -E "Error|error|revert|ONCHAIN EXECUTION COMPLETE|Paid:|gas used|plan in notice" | grep -v "^$" | tail -4
    tick
}

stage stage1 "deploy kernel, Bankr index module and a DAC"
stage stage2 "DAC proposals: approve the module, admit an agent"
stage stage3 "founder creates a stock index, agent opens the deal, founder offers the roles"
stage stage4 "DAC activates the deal; public buys and holds; fees collected; swap proposed" 400
stage stage5 "agents pass the swap; DAC is asked to cancel it"

echo
"$BIN/forge" script script/E2EFork.s.sol:E2EFork --sig "check5()" --rpc-url "$RPC" 2>&1 | grep -E "plan in notice|Error|revert" || true

stage stage6 "DAC message cancels the plan"

# ─── Holder rewards: allocations API and CLI ─────────────────────────────────
# From here on nothing is scripted in Solidity: the CLI reads the fork like any
# chain, and the API is the same server that runs in production.

read_state() { python3 -I -c "import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$STATE" "$1"; }
DEAL=$(read_state deal)
REWARDS=$("$BIN/cast" call "$DEAL" "rewards()(address)" --rpc-url "$RPC")
# anvil's development accounts 0 and 1, from its well-known mnemonic
MNEMONIC="test test test test test test test test test test test junk"
FOUNDER_KEY=$("$BIN/cast" wallet private-key "$MNEMONIC" 0)
AGENT_KEY=$("$BIN/cast" wallet private-key "$MNEMONIC" 1)
API_PORT="${E2E_API_PORT:-8791}"
API="http://127.0.0.1:$API_PORT"
UPLOAD_TOKEN="e2e-upload-token-for-the-fork"
EPOCH="deployments/e2e-epoch.json"
# What the CLI prints is kept, to find the transactions it sent at the end.
CLI_LOG="deployments/e2e-cli.log"
rm -f "$CLI_LOG"
cli() { pnpm -s bnkr-index --rpc "$RPC" "$@" | tee -a "$CLI_LOG"; }

# Every transaction the CLI sends has to end in DAC.cloud's Base Builder Code:
# an ERC-8021 suffix (the code, its length, schema 0, the marker). Read back
# from the chain, for every transaction of the run.
BUILDER_CODE_SUFFIX=62635f35676c35653877320b0080218021802180218021802180218021
check_attribution() {
    local sent hash
    sent=$(grep -oE "0x[0-9a-f]{64} \(block" "$CLI_LOG" | cut -d' ' -f1 | sort -u)
    [ -n "$sent" ] || { echo "the CLI sent no transaction?"; exit 1; }
    for hash in $sent; do
        "$BIN/cast" tx "$hash" input --rpc-url "$RPC" | grep -q "${BUILDER_CODE_SUFFIX}\$" ||
            { echo "$hash does not carry the builder code"; exit 1; }
    done
    echo "  all $(echo "$sent" | wc -l) of them"
}

echo
echo "=== allocations API"
# Started as one process, so stopping it by pid leaves nothing behind.
HOST=127.0.0.1 RPC_URL="$RPC" PORT="$API_PORT" UPLOAD_TOKEN="$UPLOAD_TOKEN" node --import tsx packages/backend/src/server.ts >/dev/null 2>&1 &
API_PID=$!
trap 'kill $ANVIL_PID $API_PID 2>/dev/null || true' EXIT
curl -s --retry 40 --retry-delay 1 --retry-connrefused -o /dev/null "$API/health"
echo "listening on $API"

echo
echo "=== the deal, as the CLI sees it"
cli deal "$DEAL"

# An epoch ends at a block that is final. On a local node that is 64 blocks
# behind the head, so let the trades above become final first.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_mine 0x60 >/dev/null

echo
echo "=== build the epoch: who held the index, for how long"
cli epoch build --rewards "$REWARDS" --token "$USDC=all" --uri "$API/v1/8453/$REWARDS/epochs/{root}" --out "$EPOCH"
UPLOAD_TOKEN="$UPLOAD_TOKEN" cli epoch upload "$EPOCH" --api "$API"

echo
echo "=== the agents propose to publish it"
PROPOSAL_ID=$(PRIVATE_KEY=$AGENT_KEY cli epoch propose "$EPOCH" --deal "$DEAL" | tee >(cat >&2) | sed -n 's/^proposal id //p')
tick

echo
echo "=== before the vote, anyone can work it out again from the chain and hold the proposal to it"
# The fork's epochs are minutes long, where `epoch verify` takes an hour for the
# least: a shorter one is accepted by saying so.
cli epoch verify "$EPOCH" --deal "$DEAL" --proposal "$PROPOSAL_ID" --min-length 1

echo
echo "=== the agents pass it"
PRIVATE_KEY=$AGENT_KEY cli proposal vote "$DEAL" "$PROPOSAL_ID"
PRIVATE_KEY=$AGENT_KEY cli proposal execute "$DEAL" "$PROPOSAL_ID"

echo
echo "=== the holder, during the challenge window (from the API)"
curl -s "$API/v1/8453/$REWARDS/accounts/$TRADER" | python3 -I -c "import json,sys; d=json.load(sys.stdin); print('  totals:', d['totals']); print('  transaction:', d['transaction'])"

# One hour later the window is over.
advance 3600

echo
echo "=== a keeper claims for the holder, from the files the API serves"
PRIVATE_KEY=$FOUNDER_KEY cli claim "$TRADER" --rewards "$REWARDS" --api "$API" --send

echo
echo "=== the transactions the CLI sent carry DAC.cloud's Base Builder Code"
check_attribution

echo
echo "=== final state"
"$BIN/forge" script script/E2EFork.s.sol:E2EFork --sig "verify()" --rpc-url "$RPC" 2>&1 | grep -A20 "== Logs ==" || {
    echo "verification failed"
    exit 1
}
