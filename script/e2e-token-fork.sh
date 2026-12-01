#!/usr/bin/env bash
set -euo pipefail

# End-to-end run of the token product against a local anvil fork of Base
# mainnet: every step is a real transaction, the CLI and the allocations API
# are the ones used in production.
#
#   BASE_RPC_URL=<archive-capable Base RPC> ./script/e2e-token-fork.sh
#
# Needs Foundry >= 1.8.4 and `pnpm install`. Set FOUNDRY_BIN to the directory
# holding forge/cast/anvil if they are not on PATH. The token is paired with a
# crypto index, so this run does not depend on stock-market hours.
#
#   E2E_LAUNCH=v4 ./script/e2e-token-fork.sh
#
# launches the token through Bankr's own contracts (Launch v4) instead,
# quoted in WETH, and runs a token-v4 deal. It forks by default from the block
# whose WETH price the launch's start tick was taken at.

BIN="${FOUNDRY_BIN:-./.tools/foundry-v1.9.0}"
PORT="${E2E_PORT:-8548}"
RPC="http://127.0.0.1:$PORT"
STATE="deployments/e2e-token-fork.json"
EPOCH="deployments/e2e-token-epoch.json"

USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
BBULL=0x4dA646F0D27bEc4731e92429e5073E89C94585B4
POOL_MANAGER=0x498581fF718922c3f8e6A244956aF099B2652b2b   # holds millions of USDC
WARMUP=60                                                    # as in E2ETokenFork.s.sol
WETH=0x4200000000000000000000000000000000000006
export E2E_LAUNCH="${E2E_LAUNCH:-doppler}"
if [ "$E2E_LAUNCH" = v4 ]; then
    QUOTE=$WETH
    # The launch's start tick must fall in the bounds Bankr's factory sets from WETH's price.
    E2E_FORK_BLOCK="${E2E_FORK_BLOCK:-64363830}"
else
    QUOTE=$BBULL
fi

# anvil's development accounts, from its well-known mnemonic
MNEMONIC="test test test test test test test test test test test junk"
key() { "$BIN/cast" wallet private-key "$MNEMONIC" "$1"; }
CREATOR_KEY=$(key 0)
AGENT_KEY=$(key 1)
KEEPER_KEY=$(key 5)
MEMBER=$("$BIN/cast" wallet address "$(key 2)")
TRADER=$("$BIN/cast" wallet address "$(key 3)")
CREATOR=$("$BIN/cast" wallet address "$CREATOR_KEY")

mkdir -p deployments
rm -f "$STATE" "$EPOCH" "$EPOCH.rebuilt"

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

# The index trades only while every stock in it has a fresh price. Say so here,
# instead of failing later inside a swap with an error nobody can read.
LENS=0x0E19BDeB4EF2443413926b9Daa72E484f63BB72b
if [ "$E2E_LAUNCH" != v4 ] && ! "$BIN/cast" call "$LENS" "navUsdE18(address)(uint256,uint256,uint256,bool)" "$BBULL" --rpc-url "$RPC" | tail -1 | grep -q true; then
    echo "the index has a stock without a fresh price at this block, so it cannot be traded." >&2
    echo "fork a block where it could: E2E_FORK_BLOCK=<number> $0" >&2
    exit 1
fi

# Chain time moves by this script's steps, not by how long the machine takes
# over them: one second a block, and `advance` for the waits. A run is then the
# same on a slow machine as on a fast one, and the index's prices are as fresh
# at each step as the steps themselves say.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_setBlockTimestampInterval 1 >/dev/null
# Fee estimates look ten blocks back. With that many blocks of its own the
# node answers by itself; otherwise it asks the upstream for the history of
# the blocks before the fork, which is served for recent blocks only.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_mine 0xc >/dev/null

# Test USDC for the trader, taken from the v4 PoolManager.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_setBalance "$POOL_MANAGER" 0x56BC75E2D63100000 >/dev/null
"$BIN/cast" send "$USDC" "transfer(address,uint256)" "$TRADER" 5000000000 --from "$POOL_MANAGER" --unlocked --rpc-url "$RPC" >/dev/null

advance() {
    local now
    now=$("$BIN/cast" block latest --field timestamp --rpc-url "$RPC")
    "$BIN/cast" rpc --rpc-url "$RPC" evm_setNextBlockTimestamp $((now + $1)) >/dev/null
    "$BIN/cast" rpc --rpc-url "$RPC" evm_mine >/dev/null
}

# A stage that passes in simulation can still fail on the chain. The script
# output names the transaction and nothing else: show what it ran into.
explain_failure() {
    local hash
    hash=$(printf '%s\n' "$1" | sed -n 's/.*Transaction Failure: \(0x[0-9a-f]\{64\}\).*/\1/p' | head -1)
    [ -n "$hash" ] || return 0
    echo "--- the failed transaction, $hash:"
    "$BIN/cast" run "$hash" --rpc-url "$RPC" 2>&1 | grep -E "Revert|revert|Error|OutOfGas|← \[" | tail -12 || true
}

# The kernel guarantees a deal's close hook five million of gas, however little
# the hook then uses, and an approval sent with too little gas for an
# evaluator's start fails as a whole. A wallet's gas estimate finds both by
# itself. forge sets the limit from what its simulation used, which can be too
# little: the approval asks for a wider margin (third argument, in percent),
# and the evaluation that closes the deal names its gas in the script. A
# Launch v4 pool does the same: Bankr's fee ledger wants gas in hand for its
# accrual inside every swap, so the stages that trade ask for the margin too.
stage() {
    local out
    echo
    echo "=== $1: $2"
    out=$("$BIN/forge" script script/E2ETokenFork.s.sol:E2ETokenFork --sig "$1()" --rpc-url "$RPC" --broadcast --slow \
        --gas-estimate-multiplier "${3:-130}" 2>&1) || {
        printf '%s\n' "$out" | grep -E "Error|error|revert" | tail -4
        explain_failure "$out"
        exit 1
    }
    printf '%s\n' "$out" | grep -E "Error|error|revert|ONCHAIN EXECUTION COMPLETE|Paid:|gas used" | grep -v "^$" | tail -4
    advance 2
}

read_state() { python3 -I -c "import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])" "$STATE" "$1"; }
write_state() {
    python3 -I -c "
import json, sys
path, key, value = sys.argv[1:4]
state = json.load(open(path))
state[key] = value
json.dump(state, open(path, 'w'), indent=2)" "$STATE" "$1" "$2"
}
balance() { "$BIN/cast" call "$1" "balanceOf(address)(uint256)" "$2" --rpc-url "$RPC" | cut -d' ' -f1; }
# What the CLI prints is kept, to find the transactions it sent at the end.
CLI_LOG="deployments/e2e-token-cli.log"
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

stage stage1 "deploy the DAC kernel and the Bankr index module"
MODULE=$(read_state module)

echo
echo "=== the creator makes a fee proxy"
PROXY=$(PRIVATE_KEY=$CREATOR_KEY cli token proxy create --module "$MODULE" | tee >(cat >&2) | sed -n 's/^proxy //p')
write_state proxy "$PROXY"
advance 2

stage stage2 "a trader buys the index; the token is launched with the proxy as fee recipient"
TOKEN=$(read_state token)

# Bankr's launch protections: an 80% opening fee and a 2% balance cap, gone within minutes.
advance 600

stage stage3 "people buy and sell the token" 400

echo
echo "=== the token and the proxy, as the CLI sees them"
cli token show "$TOKEN" --account "$PROXY"
cli token proxy show "$PROXY" --token "$TOKEN"

echo
echo "=== no DAC yet: anyone can trigger the payout, and the creator is paid"
PRIVATE_KEY=$KEEPER_KEY cli token proxy collect "$PROXY" "$TOKEN"
echo "  creator now holds $(balance "$QUOTE" "$CREATOR") of the quote token (raw)"
advance 2

stage stage4 "the creator forms a DAC on the token; a holder wraps to vote"
DAC=$(read_state dac)
stage stage5 "DAC proposals: approve the module, admit an agent"
advance $((WARMUP + 2))
stage stage6 "the holders pass both"

echo
echo "=== the creator names the DAC on the proxy"
PRIVATE_KEY=$CREATOR_KEY cli token proxy allow "$PROXY" "$DAC"
advance 2

echo
echo "=== the CLI writes the deal's terms from the chain: the very terms the agent proposes next"
# It tells the launch path by itself. The proxy's fee share and the token's
# quote are read; the rest is what the agent names.
cli deal-file token --module "$MODULE" --dac "$DAC" --name "check" --token "$TOKEN" --proxy "$PROXY" \
    --vesting-locked 15000000000 --holder-fee-share 2000 --claim-delay 3600 --lock-roles \
    --rewards-limit 60000000 --unlock-days 60 --close-when-done --out deployments/e2e-token-deal.json >/dev/null
if [ "$E2E_LAUNCH" = v4 ]; then
    KIND=$("$BIN/cast" sig "createBnkrTokenV4Deal()")
    FEE_SHARE=583300000000000000
else
    KIND=$("$BIN/cast" sig "createBnkrTokenDeal()")
    FEE_SHARE=950000000000000000
fi
EXPECTED=$("$BIN/cast" abi-encode "f((address,address,address,uint256,address,uint256,uint16,uint64,(uint64,bool)))" \
    "($TOKEN,$PROXY,$QUOTE,$FEE_SHARE,0x0000000000000000000000000000000000000000,15000000000000000000000000000,2000,3600,(0,true))")
python3 -I -c "
import json, sys
f = json.load(open(sys.argv[1]))
assert f['dealKind'] == sys.argv[2], ('deal kind', f['dealKind'], sys.argv[2])
assert f['dealConfig'].lower() == sys.argv[3].lower(), 'terms differ from what the agent proposes'
print('  ' + sys.argv[4] + ' deal, the same terms as the scripted proposal')" deployments/e2e-token-deal.json "$KIND" "$EXPECTED" "$E2E_LAUNCH"

stage stage7 "the agent proposes the token deal"
advance $((WARMUP + 2))
stage stage8 "the holders approve it; the approval takes the proxy over" 400
stage stage9 "more trading, now for the DAC" 400
DEAL=$(read_state deal)
REWARDS=$("$BIN/cast" call "$DEAL" "rewards()(address)" --rpc-url "$RPC")

echo
echo "=== a keeper has the deal collect: fees to holders and treasury"
PRIVATE_KEY=$KEEPER_KEY cli token claim "$DEAL"
advance 2

echo
echo "=== the deal, as the CLI sees it"
cli deal "$DEAL"

# ─── Holder rewards: allocations API and CLI ─────────────────────────────────

API_PORT="${E2E_API_PORT:-8792}"
API="http://127.0.0.1:$API_PORT"
UPLOAD_TOKEN="e2e-upload-token-for-the-fork"

echo
echo "=== allocations API"
# Started as one process, so stopping it by pid leaves nothing behind.
# REWARDS names the deal's rewards contract, so that its first file can come
# from one of the deal's own agents, signed, and not only from the operator.
HOST=127.0.0.1 RPC_URL="$RPC" PORT="$API_PORT" UPLOAD_TOKEN="$UPLOAD_TOKEN" REWARDS="$REWARDS" node --import tsx packages/backend/src/server.ts >/dev/null 2>&1 &
API_PID=$!
trap 'kill $ANVIL_PID $API_PID 2>/dev/null || true' EXIT
curl -s --retry 40 --retry-delay 1 --retry-connrefused -o /dev/null "$API/health"
echo "listening on $API"

# An epoch ends at a block that is final. On a local node that is 64 blocks
# behind the head, so let the trades above become final first.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_mine 0x60 >/dev/null

echo
echo "=== build the epoch: who held the token, wrapped or not, and for how long"
# A Doppler pool pays fees in the token and the index; a Launch v4 pool in its quote only.
EPOCH_TOKENS=(--token "$QUOTE=all")
[ "$E2E_LAUNCH" = v4 ] || EPOCH_TOKENS+=(--token "$TOKEN=all")
cli epoch build --rewards "$REWARDS" "${EPOCH_TOKENS[@]}" --uri "$API/v1/8453/$REWARDS/epochs/{root}" --out "$EPOCH"
# An outsider's file is not taken, nor read; the agent's, signed for with its key, is.
if PRIVATE_KEY=$KEEPER_KEY cli epoch upload "$EPOCH" --api "$API" >/dev/null 2>&1; then
    echo "an account without stake in the deal uploaded a file" >&2; exit 1
fi
PRIVATE_KEY=$AGENT_KEY cli epoch upload "$EPOCH" --api "$API"

echo
echo "=== the agents propose to publish it"
PROPOSAL_ID=$(PRIVATE_KEY=$AGENT_KEY cli epoch propose "$EPOCH" --deal "$DEAL" | tee >(cat >&2) | sed -n 's/^proposal id //p')
advance 2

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
echo "=== were the file ever lost, anyone could build it again from the chain: the very same file"
cli epoch rebuild --rewards "$REWARDS" --epoch 1 --uri "$API/v1/8453/$REWARDS/epochs/{root}" --out "$EPOCH.rebuilt"
cmp "$EPOCH" "$EPOCH.rebuilt" && echo "identical to the file the agents built"

echo
echo "=== the holder who wrapped to vote, during the challenge window (from the API)"
curl -s "$API/v1/8453/$REWARDS/accounts/$MEMBER" | python3 -I -c "import json,sys; d=json.load(sys.stdin); print('  totals:', d['totals'])"

# One hour later the window is over.
advance 3600

echo
echo "=== a keeper claims for the holder, from the files the API serves"
PRIVATE_KEY=$KEEPER_KEY cli claim "$MEMBER" --rewards "$REWARDS" --api "$API" --send

# ─── A month later: the vesting cliff has passed ─────────────────────────────

advance $((31 * 24 * 3600))

echo
echo "=== the deal collects again: the vested tokens go to the treasury"
PRIVATE_KEY=$KEEPER_KEY cli token claim "$DEAL"
advance 2

stage stage10 "the agent's rewards are evaluated and paid from the treasury"

# ─── Two months in: the deal ends ────────────────────────────────────────────

advance $((30 * 24 * 3600))
# Closing a deal passes the close hook and the return of each funding token.
stage stage11 "every reward is unlocked: the kernel closes the deal"

echo
echo "=== the deal ran with locked roles: nobody could hand the proxy on. It is closed now, and anyone sends the proxy back to its creator"
PRIVATE_KEY=$KEEPER_KEY cli reclaim "$DEAL"
advance 2
cli token proxy show "$PROXY" --token "$TOKEN"

echo
echo "=== the transactions the CLI sent carry DAC.cloud's Base Builder Code"
check_attribution

echo
echo "=== final state"
FINAL=$("$BIN/forge" script script/E2ETokenFork.s.sol:E2ETokenFork --sig "verify()" --rpc-url "$RPC" 2>&1) || {
    printf '%s\n' "$FINAL" | grep -E "Error|revert|require" | tail -4
    echo "verification failed"
    exit 1
}
printf '%s\n' "$FINAL" | grep -A20 "== Logs =="
