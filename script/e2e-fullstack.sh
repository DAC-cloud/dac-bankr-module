#!/usr/bin/env bash
set -euo pipefail

# The module together with the whole DAC.cloud stack, on one local fork of Base
# mainnet. Nothing is stubbed and nothing is called behind a tool's back:
#
#   chain       anvil fork of Base, with the live Bankr and Doppler contracts
#   kernel      deployed by the kernel's own script (DeployProtocol)
#   module      deployed by this repository's own script (Deploy.s.sol)
#   indexer     DAC.cloud's Envio indexer, reading the fork
#   backend     DAC.cloud's backend: wallet login, RPC and GraphQL for its CLI
#   dac         the DAC core CLI: creates the DAC and the deal, votes, vetoes
#   bnkr-index  this module's CLI, and its allocations API on PostgreSQL
#
# The run: a token is launched on Bankr with a fee proxy as its fee recipient;
# its holders form a DAC around it; an agent proposes a token deal from a file
# this module's CLI wrote, and the DAC approves it; fees are collected and a
# holder-rewards epoch is built, verified, published and claimed; an agent
# passes a proposal to hand the fee proxy to an address of its own, and the DAC
# vetoes it inside the wait the deal imposes; the agent's rewards unlock from
# the DAC's approval. At the end the chain, the DAC.cloud indexer and the
# allocations API are each asked what happened.
#
#   BASE_RPC_URL=<archive-capable Base RPC> ./script/e2e-fullstack.sh
#
# Needs: Docker, bun, Foundry >= 1.8.4, `pnpm install`, and checkouts of
# dac-cloud-indexer, dac-cloud-backend and dac-cloud-sdk (built) beside this
# repository, or named by DAC_INDEXER_DIR, DAC_BACKEND_DIR and DAC_SDK_DIR.
#
# Everything it starts is its own: containers named bnkr-fullstack-*, private
# copies of the indexer and the backend, ports from the FS_* variables below.
# A DAC.cloud stack already running on this machine is left alone, and all of
# it is removed at the end (FS_KEEP=1 leaves it up, to look around).
#
# The index the token is paired with trades only while every asset in it has a
# fresh price. If it has not, fork a block where it had: E2E_FORK_BLOCK=<n>.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

BIN="${FOUNDRY_BIN:-./.tools/foundry-v1.9.0}"
INDEXER_DIR="${DAC_INDEXER_DIR:-$ROOT/../dac-cloud-indexer}"
BACKEND_DIR="${DAC_BACKEND_DIR:-$ROOT/../dac-cloud-backend}"
SDK_DIR="${DAC_SDK_DIR:-$ROOT/../dac-cloud-sdk}"
DAC_CLI="$SDK_DIR/packages/cli/dist/index.js"

PORT="${FS_PORT:-8549}"
PG_PORT="${FS_PG_PORT:-55432}"
HASURA_PORT="${FS_HASURA_PORT:-18080}"
REDIS_PORT="${FS_REDIS_PORT:-16379}"
BACKEND_PORT="${FS_BACKEND_PORT:-13500}"
INDEXER_PORT="${FS_INDEXER_PORT:-19898}"
API_PORT="${FS_API_PORT:-18792}"

RPC="http://127.0.0.1:$PORT"
BACKEND="http://localhost:$BACKEND_PORT"
GRAPHQL="http://127.0.0.1:$HASURA_PORT/v1/graphql"
API="http://127.0.0.1:$API_PORT"
NET=bnkr-fullstack
PG=bnkr-fullstack-postgres
HASURA=bnkr-fullstack-hasura
REDIS=bnkr-fullstack-redis

USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
BBULL=0x4dA646F0D27bEc4731e92429e5073E89C94585B4
LENS=0x0E19BDeB4EF2443413926b9Daa72E484f63BB72b
PERMIT2=0x000000000022D473030F116dDEE9F6B43aC78BA3
POOL_MANAGER=0x498581fF718922c3f8e6A244956aF099B2652b2b # holds millions of USDC
STATE="deployments/e2e-token-fork.json"                  # what E2ETokenFork.s.sol reads
MODULE_FILE="deployments/fullstack-module.json"
MANIFEST="deployments/8453/protocol.json" # where the kernel's script writes
WARMUP=60                                 # seconds a DAC proposal waits before the vote
EXECUTION_DELAY=21600                     # six hours: how long a handover waits for the DAC's veto

for tool in docker bun node pnpm python3 curl rsync; do
    command -v "$tool" >/dev/null || { echo "$tool is needed" >&2; exit 1; }
done
[ -n "${BASE_RPC_URL:-}" ] || { echo "set BASE_RPC_URL" >&2; exit 1; }
[ -f "$DAC_CLI" ] || { echo "the DAC core CLI is not built: $DAC_CLI (npm run build in dac-cloud-sdk)" >&2; exit 1; }
[ -f "$INDEXER_DIR/config.yaml" ] || { echo "no DAC.cloud indexer at $INDEXER_DIR" >&2; exit 1; }
[ -f "$BACKEND_DIR/src/server.ts" ] || { echo "no DAC.cloud backend at $BACKEND_DIR" >&2; exit 1; }
# The kernel's script writes its manifest where a real deployment's would be.
[ ! -e "$MANIFEST" ] || { echo "$MANIFEST exists: is it a real deployment's? Move it away first" >&2; exit 1; }

# Copies, configs and logs go into a fresh directory (under FS_WORK_ROOT if set).
WORK="$(mktemp -d "${FS_WORK_ROOT:-${TMPDIR:-/tmp}}/bnkr-fullstack.XXXXXX")"
PIDS=()

# ─── Plumbing ────────────────────────────────────────────────────────────────

# anvil's development accounts, from its well-known mnemonic
MNEMONIC="test test test test test test test test test test test junk"
key() { "$BIN/cast" wallet private-key "$MNEMONIC" "$1"; }
CREATOR_KEY=$(key 0)
AGENT_KEY=$(key 1)
MEMBER_KEY=$(key 2)
KEEPER_KEY=$(key 5)
DEPLOYER_KEY=$(key 9)
AGENT=$("$BIN/cast" wallet address "$AGENT_KEY")
MEMBER=$("$BIN/cast" wallet address "$MEMBER_KEY")
TRADER=$("$BIN/cast" wallet address "$(key 3)")
KEEPER=$("$BIN/cast" wallet address "$KEEPER_KEY")

step() {
    echo
    echo "=== $*"
}
fail() {
    echo "FAILED: $*" >&2
    exit 1
}

# Stops a process this script started, with whatever it started in turn.
stop_tree() {
    local child
    for child in $(pgrep -P "$1" 2>/dev/null || true); do stop_tree "$child"; done
    kill "$1" 2>/dev/null || true
}
cleanup() {
    local status=$?
    if [ -n "${FS_KEEP:-}" ]; then
        echo
        echo "left running (FS_KEEP): chain $RPC, backend $BACKEND, GraphQL $GRAPHQL, allocations API $API"
        echo "files in $WORK; stop with: kill ${PIDS[*]:-}; docker rm -f $PG $HASURA $REDIS; docker network rm $NET"
        exit "$status"
    fi
    for pid in "${PIDS[@]:-}"; do [ -n "$pid" ] && stop_tree "$pid"; done
    docker rm -f "$PG" "$HASURA" "$REDIS" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    rm -f "$MANIFEST" "$MODULE_FILE"
    rmdir "$(dirname "$MANIFEST")" 2>/dev/null || true
    # The copies of the indexer and the backend go either way. After a failure
    # the logs and configs stay, so that what went wrong can be read.
    rm -rf "$WORK/indexer" "$WORK/backend"
    if [ "$status" -eq 0 ]; then
        rm -rf "$WORK"
    else
        echo "logs of the failed run: $WORK" >&2
    fi
    exit "$status"
}
trap cleanup EXIT

wait_for() { # wait_for <what> <command...>; two minutes, or WAIT_TRIES half-seconds
    local what=$1
    shift
    for _ in $(seq 1 "${WAIT_TRIES:-240}"); do
        "$@" >/dev/null 2>&1 && return 0
        sleep 0.5
    done
    fail "$what did not come up"
}

# Reads one value out of a JSON document on stdin: jget dealAddress
jget() {
    python3 -I -c '
import json, sys
value = json.load(sys.stdin)
for part in sys.argv[1].split("."):
    value = value[int(part)] if isinstance(value, list) else value[part]
print(value)' "$1"
}
call() { "$BIN/cast" call "$@" --rpc-url "$RPC" | awk '{print $1}'; }
# Token amounts do not fit the shell's 64-bit arithmetic: minus <a> <b>
minus() { python3 -I -c 'import sys; print(int(sys.argv[1]) - int(sys.argv[2]))' "$1" "$2"; }

# Chain time moves by this script's steps, not by how long the machine takes
# over them: one second a block, and `advance` for the waits.
advance() {
    local now
    now=$("$BIN/cast" block latest --field timestamp --rpc-url "$RPC")
    "$BIN/cast" rpc --rpc-url "$RPC" evm_setNextBlockTimestamp $((now + $1)) >/dev/null
    "$BIN/cast" rpc --rpc-url "$RPC" evm_mine >/dev/null
}

graphql() { # graphql '<query>': asked as anybody would, without a secret
    curl -s "$GRAPHQL" -H 'content-type: application/json' --data "$(python3 -I -c 'import json,sys; print(json.dumps({"query": sys.argv[1]}))' "$1")"
}
# On a chain that only moves when this script sends something, the indexer
# polls slowly. This waits until it has reached the head.
await_indexer() {
    local head progress=""
    head=$("$BIN/cast" block-number --rpc-url "$RPC")
    for _ in $(seq 1 240); do
        progress=$(graphql '{ _meta { progressBlock } }' | sed -n 's/.*"progressBlock":\([0-9-]*\).*/\1/p')
        [ "${progress:-0}" -ge "$head" ] && return 0
        sleep 0.5
    done
    fail "the indexer did not reach block $head (it is at ${progress:-?})"
}

# This module's CLI, against the fork.
# What it prints is kept, to find the transactions it sent at the end.
cli() { BASE_RPC_URL="$RPC" pnpm -s bnkr-index "$@" | tee -a "$WORK/cli.log"; }
# The ERC-8021 suffix of DAC.cloud's Base Builder Code: the code, its length, schema 0, the marker.
BUILDER_CODE_SUFFIX=62635f35676c35653877320b0080218021802180218021802180218021
attributed() { "$BIN/cast" tx "$1" input --rpc-url "$RPC" | grep -q "${BUILDER_CODE_SUFFIX}\$"; }
# The DAC core CLI as one of the actors, through the backend: dac <actor> <args...>
# It looks DACs, deals and proposals up in the indexer, so the indexer has to
# have seen what the step before did.
dac() {
    local who=$1
    shift
    await_indexer
    node "$DAC_CLI" --config "$WORK/$who.env" "$@"
}
# A DAC CLI call that has to be refused: refused <words expected in the answer> <actor> <args...>
refused() {
    local expected=$1 out
    shift
    if out=$(dac "$@" 2>&1); then fail "should have been refused: dac $*"; fi
    printf '%s\n' "$out" | grep -q "$expected" || fail "refused, but not with $expected: $out"
}

write_state() {
    python3 -I -c '
import json, sys
path, key, value = sys.argv[1:4]
state = json.load(open(path))
state[key] = int(value) if value.isdigit() else value
json.dump(state, open(path, "w"), indent=2)' "$STATE" "$1" "$2"
}
# The parts no CLI covers (launching a token on Bankr, trading) are stages of
# the Solidity script the token run uses.
stage() {
    local out
    out=$("$BIN/forge" script script/E2ETokenFork.s.sol:E2ETokenFork --sig "$1()" --rpc-url "$RPC" --broadcast --slow 2>&1) || {
        printf '%s\n' "$out" | grep -E "Error|error|revert" | tail -6
        fail "$1"
    }
    advance 2
}

# ─── The chain ───────────────────────────────────────────────────────────────

step "a fork of Base"
"$BIN/anvil" --fork-url "$BASE_RPC_URL" ${E2E_FORK_BLOCK:+--fork-block-number "$E2E_FORK_BLOCK"} \
    --hardfork base:Cobalt --port "$PORT" --auto-impersonate --silent &
ANVIL_PID=$!
PIDS+=("$ANVIL_PID")
wait_for "the fork" "$BIN/cast" block-number --rpc-url "$RPC"
# The node that answers has to be the one started here: with the port taken,
# anvil exits, and what follows would be done to whatever else listens there.
kill -0 "$ANVIL_PID" 2>/dev/null || fail "anvil did not start: is port $PORT in use?"
echo "at block $("$BIN/cast" block-number --rpc-url "$RPC"), chain $("$BIN/cast" chain-id --rpc-url "$RPC")"
"$BIN/cast" rpc --rpc-url "$RPC" anvil_setBlockTimestampInterval 1 >/dev/null
# Fee estimates look ten blocks back: with that many blocks of its own the node
# answers by itself instead of asking the upstream for history it may not serve.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_mine 0xc >/dev/null
"$BIN/cast" call "$LENS" "navUsdE18(address)(uint256,uint256,uint256,bool)" "$BBULL" --rpc-url "$RPC" | tail -1 | grep -q true ||
    fail "the index has an asset without a fresh price at this block, so it cannot be traded. Fork a block where it could: E2E_FORK_BLOCK=<number>"

step "the kernel, by its own deployment script"
PRIVATE_KEY=$DEPLOYER_KEY PERMIT2_ADDRESS=$PERMIT2 "$BIN/forge" script \
    lib/dac-cloud-contracts/script/deploy/DeployProtocol.s.sol:DeployProtocol --rpc-url "$RPC" --broadcast --slow >"$WORK/deploy-kernel.log" 2>&1 ||
    { tail -5 "$WORK/deploy-kernel.log"; fail "kernel deployment"; }
mkdir -p "$WORK/deployments/8453"
mv "$MANIFEST" "$WORK/deployments/8453/protocol.json"
rmdir "$(dirname "$MANIFEST")" 2>/dev/null || true
manifest() { jget "$1" <"$WORK/deployments/8453/protocol.json"; }
echo "DAC factory $(manifest dacFactory), core module $(manifest coreModuleFactory)"

step "the module, by its own deployment script"
# The record of the run goes with the run's other files: `broadcast/` in the
# repository is where a real deployment's record sits, under this very chain id.
FOUNDRY_BROADCAST="$WORK/broadcast" CORE_MODULE=$(manifest coreModuleFactory) DEPLOYMENT_FILE=$MODULE_FILE "$BIN/forge" script script/Deploy.s.sol:Deploy \
    --rpc-url "$RPC" --broadcast --slow --private-key "$DEPLOYER_KEY" >"$WORK/deploy-module.log" 2>&1 ||
    { tail -5 "$WORK/deploy-module.log"; fail "module deployment"; }
MODULE=$(jget module <"$MODULE_FILE")
echo "module factory $MODULE"

# ─── The DAC.cloud stack ─────────────────────────────────────────────────────

step "databases, GraphQL engine and cache, in containers of their own"
docker rm -f "$PG" "$HASURA" "$REDIS" >/dev/null 2>&1 || true
docker network create "$NET" >/dev/null 2>&1 || true
docker run -d --name "$PG" --network "$NET" -p "127.0.0.1:$PG_PORT:5432" \
    -e POSTGRES_USER=bnkr -e POSTGRES_PASSWORD=bnkr -e POSTGRES_DB=allocations postgres:16-alpine >/dev/null
# Over TCP: while the image still sets itself up, a first server answers on the socket only.
wait_for "PostgreSQL" docker exec -e PGPASSWORD=bnkr "$PG" psql -h 127.0.0.1 -U bnkr -d allocations -qc "select 1"
docker exec "$PG" psql -U bnkr -d allocations -qc "CREATE DATABASE envio" -c "CREATE DATABASE dacbackend" >/dev/null
docker run -d --name "$HASURA" --network "$NET" -p "127.0.0.1:$HASURA_PORT:8080" \
    -e HASURA_GRAPHQL_DATABASE_URL="postgres://bnkr:bnkr@$PG:5432/envio" -e HASURA_GRAPHQL_ADMIN_SECRET=testing \
    -e HASURA_GRAPHQL_UNAUTHORIZED_ROLE=public -e HASURA_GRAPHQL_STRINGIFY_NUMERIC_TYPES=true \
    -e HASURA_GRAPHQL_ENABLE_CONSOLE=false -e HASURA_GRAPHQL_ENABLED_LOG_TYPES=startup hasura/graphql-engine:v2.43.0 >/dev/null
docker run -d --name "$REDIS" -p "127.0.0.1:$REDIS_PORT:6379" redis:7-alpine >/dev/null
wait_for "Hasura" curl -sf "http://127.0.0.1:$HASURA_PORT/healthz"

step "DAC.cloud's indexer, reading the fork"
rsync -a --exclude .git --exclude .idea --exclude .pnpm-store --exclude .claude --exclude '.env' --exclude '.env.*' "$INDEXER_DIR/" "$WORK/indexer/"
rm -rf "$WORK/indexer/.envio/cache"
python3 -I - "$WORK/indexer/config.yaml" "$(manifest dacFactory)" "$(manifest blockNumber)" "$RPC" <<'EOF'
import pathlib, re, sys
path, factory, block, rpc = sys.argv[1:5]
config = pathlib.Path(path).read_text()
head = config[: config.index("chains:\n")]
contracts = re.findall(r"^  - name: (\w+)\s*$", head, re.M)
assert "DACFactory" in contracts, "the indexer's config names no DACFactory contract"
# The chains are written anew, whichever ones the checkout is set up for: one
# chain, the fork, from the block the kernel was deployed at. Base is a chain
# Envio would read from its hosted HyperSync, which knows nothing of a fork:
# `for: sync` makes the node the source. Only the factory has an address; the
# indexer finds every other contract from the factory's events.
chains = f"chains:\n  - id: 8453\n    start_block: {block}\n    rpc:\n      url: {rpc}\n      for: sync\n    contracts:\n"
for name in contracts:
    addresses = f"\n          - {factory}" if name == "DACFactory" else " []"
    chains += f"      - name: {name}\n        address:{addresses}\n"
pathlib.Path(path).write_text(head + chains)
EOF
# RPC_URL_8453: the indexer's own reads of the chain (a proposal's quorum,
# whether the DAC can challenge it). Without it they are silently left out.
(cd "$WORK/indexer" && RPC_URL_8453="$RPC" ENVIO_PG_HOST=127.0.0.1 ENVIO_PG_PORT="$PG_PORT" ENVIO_PG_USER=bnkr \
    ENVIO_PG_PASSWORD=bnkr ENVIO_PG_DATABASE=envio HASURA_GRAPHQL_ENDPOINT="http://127.0.0.1:$HASURA_PORT/v1/metadata" \
    HASURA_GRAPHQL_ADMIN_SECRET=testing ENVIO_INDEXER_PORT="$INDEXER_PORT" ENVIO_TUI=false TUI_OFF=true \
    exec ./node_modules/.bin/envio start -r) >"$WORK/indexer.log" 2>&1 &
PIDS+=($!)
indexed() { graphql '{ _meta { isReady } }' | grep -q '"isReady":true'; }
# Its first start registers every table with Hasura, one call each: a minute or two, sometimes more.
WAIT_TRIES=1200 wait_for "the indexer (see $WORK/indexer.log)" indexed
await_indexer
echo "ready, at block $(graphql '{ _meta { progressBlock } }' | sed -n 's/.*"progressBlock":\([0-9-]*\).*/\1/p')"

step "DAC.cloud's backend"
# A copy without the checkout's own .env, which bun would load.
rsync -a --exclude .git --exclude .idea --exclude .claude --exclude '.env' --exclude '.env.*' "$BACKEND_DIR/" "$WORK/backend/"
for migration in $(ls "$WORK"/backend/src/db/migrations/*.sql | sort); do
    docker exec -i "$PG" psql -U bnkr -d dacbackend -q -v ON_ERROR_STOP=1 <"$migration" >/dev/null
done
(cd "$WORK/backend" && NODE_ENV=development PORT="$BACKEND_PORT" LOG_LEVEL=warn PUBLIC_ORIGIN="$BACKEND" \
    DATABASE_URL="postgres://bnkr:bnkr@127.0.0.1:$PG_PORT/dacbackend" REDIS_URL="redis://127.0.0.1:$REDIS_PORT" \
    JWT_SECRET="$(head -c 36 /dev/urandom | base64 | tr -d '\n')" INDEXER_URL="$GRAPHQL" \
    CONTRACTS_DEPLOYMENTS_DIR="$WORK/deployments" CHAINS=8453 CHAIN_8453_RPC_URL="$RPC" OTEL_EXPORTER_OTLP_ENDPOINT= \
    RATE_LIMIT_AUTH_IP=100000 RATE_LIMIT_AUTH_WALLET=100000 RATE_LIMIT_RPC_MEMBER=100000 RATE_LIMIT_RPC_GUEST=100000 \
    RATE_LIMIT_GRAPHQL_UPSTREAM=100000 RATE_LIMIT_GRAPHQL_WALLET=100000 RATE_LIMIT_DISCOVER_WALLET=100000 \
    CACHE_TTL_WALLET_SNAPSHOT_SEC=1 CACHE_TTL_ONCHAIN_BALANCES_SEC=1 CACHE_TTL_SESSION_SEC=1 CACHE_TTL_INVITATIONS_SEC=1 \
    exec bun src/server.ts) >"$WORK/backend.log" 2>&1 &
PIDS+=($!)
wait_for "the backend (see $WORK/backend.log)" curl -sf "$BACKEND/health"
echo "$(curl -s "$BACKEND/health")"

step "this module's allocations API, on PostgreSQL"
UPLOAD_TOKEN=$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n')
RPC_URL="$RPC" PORT="$API_PORT" UPLOAD_TOKEN="$UPLOAD_TOKEN" DATABASE_URL="postgres://bnkr:bnkr@127.0.0.1:$PG_PORT/allocations" \
    HOST=127.0.0.1 node --import tsx packages/backend/src/server.ts >"$WORK/api.log" 2>&1 &
PIDS+=($!)
wait_for "the allocations API" curl -sf "$API/health"

# Each actor signs in to the backend with its own key; the CLI keeps the session in its config file.
for actor in "creator:$CREATOR_KEY" "agent:$AGENT_KEY" "member:$MEMBER_KEY"; do
    printf 'DAC_PRIVATE_KEY=%s\nDAC_CHAIN_ID=8453\nDAC_API_URL=%s\n' "${actor#*:}" "$BACKEND" >"$WORK/${actor%%:*}.env"
    chmod 600 "$WORK/${actor%%:*}.env"
done

# ─── A token, launched to a fee proxy ────────────────────────────────────────

step "the creator makes a fee proxy (bnkr-index) and launches the token on Bankr with it as fee recipient"
"$BIN/cast" rpc --rpc-url "$RPC" anvil_setBalance "$POOL_MANAGER" 0x56BC75E2D63100000 >/dev/null
"$BIN/cast" send "$USDC" "transfer(address,uint256)" "$TRADER" 5000000000 --from "$POOL_MANAGER" --unlocked --rpc-url "$RPC" >/dev/null
PROXY=$(PRIVATE_KEY=$CREATOR_KEY cli token proxy create --module "$MODULE" | sed -n 's/^proxy //p')
advance 2
mkdir -p deployments
python3 -I - "$STATE" "$(manifest coreModuleFactory)" "$(manifest dacFactory)" "$MODULE" "$(jget proposalFactory <"$MODULE_FILE")" "$PROXY" <<'EOF'
import json, sys
path, core, factory, module, proposals, proxy = sys.argv[1:7]
zero = "0x" + "00" * 20
json.dump({"coreModule": core, "dacFactory": factory, "module": module, "proposalFactory": proposals, "proxy": proxy,
           "token": zero, "dac": zero, "wrapped": zero, "dealCell": zero, "deal": zero,
           "dealId": 0, "addModuleId": 0, "mintAgentId": 0, "approvalId": 0}, open(path, "w"), indent=2)
EOF
stage stage2 # a trader buys the index; the token is launched
TOKEN=$(jget token <"$STATE")
echo "proxy $PROXY, token $TOKEN"
advance 600 # Bankr's launch protections run out
stage stage3 # people buy and sell the token

# ─── A DAC around it ─────────────────────────────────────────────────────────

step "the creator forms a DAC on the token (dac create-existing-token)"
dac creator auth login >/dev/null
dac creator create-existing-token --name "Community Token" --description "The token's holders run the BBULL index" \
    --symbol COMME --underlying-token "$TOKEN" --treasury-seed-amount 100000000000000000000000000 \
    --quorum-percent 50 --high-quorum-percent 75 --blocking-percent 20 --voting-duration 604800 --qualification 0 \
    --execution-validity-duration 86400 --oracle-publish-deadline 0 --fallback-warmup-duration "$WARMUP" \
    --fallback-duration 259200 --blocking-on-high-quorum --auto-approve >"$WORK/dac.json"
DAC=$(jget dac <"$WORK/dac.json")
WRAPPED=$(jget wrappedMainToken <"$WORK/dac.json")
write_state dac "$DAC"
write_state wrapped "$WRAPPED"
echo "DAC $DAC"
advance 2

step "a holder wraps to vote (dac wrap), and the indexer knows the DAC"
dac member auth login >/dev/null
dac member wrap --dac "$DAC" --amount 200000000000000000000000000 --auto-approve >/dev/null
advance 2
[ "$(dac member view dac --dac "$DAC" | jget dac.mode)" = "EXISTING_TOKEN" ] || fail "the indexer does not have the DAC"

# Opens a DAC proposal as the holder, waits out the warmup, votes and executes it: pass_dac <type> <args...>
pass_dac() {
    local id
    id=$(dac member propose "$@" --dac "$DAC" | jget proposalId)
    advance $((WARMUP + 2))
    dac member vote proposal "$id" true --dac "$DAC" >/dev/null
    advance 2
    dac member execute "$id" --dac "$DAC" >/dev/null
    advance 2
    echo "DAC proposal $id: $* -> passed and executed"
}

step "the DAC approves the module and admits an agent (dac propose, vote, execute)"
pass_dac add-module "$MODULE"
pass_dac mint-agent-tokens 100000 "$AGENT"

# ─── The deal ────────────────────────────────────────────────────────────────

step "the creator names the DAC on the proxy; the deal's terms are written (bnkr-index) and proposed (dac deal create)"
PRIVATE_KEY=$CREATOR_KEY cli token proxy allow "$PROXY" "$DAC" >/dev/null
advance 2
cli deal-file token --module "$MODULE" --dac "$DAC" --name "COMME income" \
    --description "The token's trading fees and vested allocation, governed by its holders" \
    --token "$TOKEN" --proxy "$PROXY" --vesting-locked 15000000000 --holder-fee-share 2000 --claim-delay 3600 \
    --execution-delay "$EXECUTION_DELAY" --rewards-limit 60000000 --reward-pool 25 --evaluate-after 60 \
    --unlock-days 60 --out "$WORK/deal.json" | sed -n '1p'
dac agent auth login >/dev/null
dac agent deal create "$WORK/deal.json" --dac "$DAC" >"$WORK/deal-created.json"
DEAL=$(jget dealAddress <"$WORK/deal-created.json")
DEAL_CELL=$(jget dealCell <"$WORK/deal-created.json")
DEAL_ID=$(jget dealId <"$WORK/deal-created.json")
APPROVAL=$(jget dacProposalId <"$WORK/deal-created.json")
REWARDS=$(call "$DEAL" "rewards()(address)")
write_state deal "$DEAL"
write_state dealCell "$DEAL_CELL"
write_state dealId "$DEAL_ID"
echo "deal $DEAL, number $DEAL_ID of the DAC; its approval is DAC proposal $APPROVAL"
advance 2
dac agent deal stake 10000 --deal "$DEAL" --dac "$DAC" >/dev/null
advance 2
# Before anything is handed to a deal: is it the DAC's? (Fails if the DAC does not list it.)
cli deal "$DEAL" --dac "$DAC" | sed -n '1,2p'

step "the DAC approves the deal (dac vote, execute): the approval takes the proxy over"
advance $((WARMUP + 2))
dac member vote proposal "$APPROVAL" true --dac "$DAC" >/dev/null
advance 2
# A wallet's gas estimate, which this is, finds the gas the kernel wants in
# hand for the evaluator's activation hook. No margin is added here.
dac member execute "$APPROVAL" --dac "$DAC" >/dev/null
advance 2
[ "$(call "$PROXY" "owner()(address)")" = "$DEAL" ] || fail "the deal did not take the proxy over"
cli deal "$DEAL" --dac "$DAC" | sed -n '1p;5,6p'

# ─── Income and the holders' rewards ─────────────────────────────────────────

step "trading goes on; anyone has the deal collect (bnkr-index token claim)"
stage stage9
PRIVATE_KEY=$KEEPER_KEY cli token claim "$DEAL"
advance 2
# An epoch ends at a block that is final: on a local node, 64 blocks behind the head.
"$BIN/cast" rpc --rpc-url "$RPC" anvil_mine 0x60 >/dev/null

step "the epoch: built and uploaded (bnkr-index), proposed, voted and executed (dac deal propose, vote, execute)"
cli epoch build --rewards "$REWARDS" --token "$TOKEN=all" --token "$BBULL=all" \
    --uri "$API/v1/8453/$REWARDS/epochs/{root}" --out "$WORK/epoch.json" | sed -n '2,6p'
UPLOAD_TOKEN="$UPLOAD_TOKEN" cli epoch upload "$WORK/epoch.json" --api "$API" >/dev/null
TYPE=$(cli epoch propose "$WORK/epoch.json" --deal "$DEAL" --raw "$WORK/epoch-proposal.json" | sed -n 's/.*dac deal propose \(0x[0-9a-f]*\) .*/\1/p')
EPOCH_PROPOSAL=$(dac agent deal propose "$TYPE" --input "$WORK/epoch-proposal.json" --deal "$DEAL" | jget proposalId)
advance 2
# Before the vote, anyone can work it out again from the chain and hold the proposal to it.
cli epoch verify "$WORK/epoch.json" --deal "$DEAL" --proposal "$EPOCH_PROPOSAL" --min-length 1 | tail -1
dac agent deal vote proposal "$EPOCH_PROPOSAL" true --deal "$DEAL" >/dev/null
advance 2
dac agent deal execute "$EPOCH_PROPOSAL" --deal "$DEAL" >/dev/null
advance 2
cli epoch verify "$WORK/epoch.json" --deal "$DEAL" --min-length 1 | tail -2

# ─── A handover the DAC does not want ────────────────────────────────────────

step "an agent passes a proposal to hand the fee proxy to an address of its choosing"
TYPE=$(cli propose transfer-proxy "$KEEPER" --deal "$DEAL" --raw "$WORK/transfer.json" | sed -n 's/.*dac deal propose \(0x[0-9a-f]*\) .*/\1/p')
HANDOVER=$(dac agent deal propose "$TYPE" --input "$WORK/transfer.json" --deal "$DEAL" | jget proposalId)
advance 2
dac agent deal vote proposal "$HANDOVER" true --deal "$DEAL" >/dev/null
advance 2
# It has passed. It cannot be executed yet: the deal makes a handover wait.
refused "0x311615c9" agent deal execute "$HANDOVER" --deal "$DEAL" # ExecutionDelayNotPassed, as the DAC CLI shows a module's error
# This module's CLI says so in words, and when the wait ends.
if WAIT=$(cli proposal execute "$DEAL" "$HANDOVER" 2>&1); then fail "the handover was executed before its wait was over"; fi
printf '%s\n' "$WAIT" | grep "not yet" || fail "the module CLI did not explain the wait: $WAIT"

step "inside the wait, the DAC vetoes it (dac propose challenge-deal, vote, execute)"
CHALLENGE=$(dac member propose challenge-deal "$DEAL_ID" "$HANDOVER" --dac "$DAC" | jget proposalId)
# The wait runs out while the DAC still votes: the challenge holds the proposal by itself.
advance $((EXECUTION_DELAY + 100))
refused "ProposalNotExecutable" agent deal execute "$HANDOVER" --deal "$DEAL"
dac member vote proposal "$CHALLENGE" true --dac "$DAC" >/dev/null
advance 2
dac member execute "$CHALLENGE" --dac "$DAC" >/dev/null
advance 2
refused "ProposalNotExecutable" agent deal execute "$HANDOVER" --deal "$DEAL"
[ "$(call "$PROXY" "owner()(address)")" = "$DEAL" ] || fail "the proxy left the deal"
echo "vetoed: DAC proposal $CHALLENGE stopped deal proposal $HANDOVER; the proxy is still the deal's"

# ─── Claims, and the agents' rewards ─────────────────────────────────────────

step "the challenge window is over: a keeper claims for the holder, from the files the API serves"
BEFORE=$(call "$TOKEN" "balanceOf(address)(uint256)" "$MEMBER")
PRIVATE_KEY=$KEEPER_KEY cli claim "$MEMBER" --rewards "$REWARDS" --api "$API" --send
advance 2
PAID=$(minus "$(call "$TOKEN" "balanceOf(address)(uint256)" "$MEMBER")" "$BEFORE")
[ "$PAID" != 0 ] && [ "${PAID#-}" = "$PAID" ] || fail "the holder was not paid"

step "a month after the approval, the agent's rewards are evaluated and claimed (dac deal evaluate, claim)"
advance $((28 * 86400))
dac agent deal evaluate 0 --deal "$DEAL" --dac "$DAC" >/dev/null
advance 2
BEFORE=$(call "$WRAPPED" "balanceOf(address)(uint256)" "$AGENT")
dac agent deal claim 0 --deal "$DEAL" >/dev/null
advance 2
EARNED=$(minus "$(call "$WRAPPED" "balanceOf(address)(uint256)" "$AGENT")" "$BEFORE")
CONVERTED=$(call "$DEAL_CELL" "rewardsConvertedPct()(uint256)")

# ─── What each part of the stack says happened ───────────────────────────────

step "every transaction this module's CLI sent carries DAC.cloud's Base Builder Code"
SENT=$(grep -oE "0x[0-9a-f]{64} \(block" "$WORK/cli.log" | cut -d' ' -f1 | sort -u)
[ -n "$SENT" ] || fail "the CLI sent no transaction?"
for hash in $SENT; do
    attributed "$hash" || fail "$hash does not carry the builder code"
done
echo "all $(echo "$SENT" | wc -l) of them"
# The DAC core CLI tags its own since SDK 0.3.0. Said here, not required: it is not this repository's to decide.
if attributed "$(jget txHash <"$WORK/deal-created.json")"; then
    echo "and so does the DAC core CLI's (the deal's creation)"
else
    echo "the DAC core CLI's deal creation does not: is the SDK checkout built from 0.3.0 or later?"
fi

step "the chain, the DAC.cloud indexer and the allocations API"
await_indexer
graphql '{ Deal { dealNumericId kindSelector moduleFactoryAddress vetoEnabled active closed evaluatorCount
           dealProposals(order_by: {createdBlockNumber: asc}) { challengeable challenged proposal { proposalNumericId passed executed quorum } }
           evaluations { evaluationSequence } }
         DacModule { approved isCore factory { address } } }' >"$WORK/indexed.json"
curl -s "$API/v1/8453/$REWARDS/accounts/$MEMBER" >"$WORK/account.json"
python3 -I - "$WORK/indexed.json" "$WORK/account.json" "$MODULE" "$EPOCH_PROPOSAL" "$HANDOVER" "$PAID" "$EARNED" "$CONVERTED" <<'EOF'
import json, sys
indexed, account = (json.load(open(path)) for path in sys.argv[1:3])
module, epoch_id, handover_id, paid, earned, converted = sys.argv[3], *sys.argv[4:9]

def check(what, ok):
    print(("  ok    " if ok else "  WRONG ") + what)
    if not ok:
        check.failed = True
check.failed = False

assert "errors" not in indexed, indexed
(deal,) = indexed["data"]["Deal"]
proposals = {p["proposal"]["proposalNumericId"]: p for p in deal["dealProposals"]}
epoch, handover = proposals[epoch_id], proposals[handover_id]

print("the DAC.cloud indexer:")
check("has the deal as a token deal of this module, active, with the DAC's veto",
      deal["kindSelector"] == "0x8afbf703" and deal["moduleFactoryAddress"] == module.lower() and deal["active"] and deal["vetoEnabled"] and not deal["closed"])
check("lists the module as approved by the DAC",
      any(m["approved"] and not m["isCore"] and m["factory"]["address"] == module.lower() for m in indexed["data"]["DacModule"]))
check("has the epoch proposal passed and executed", epoch["proposal"]["passed"] and epoch["proposal"]["executed"])
check("has the handover as one the DAC could challenge, challenged, passed by the agents and never executed",
      handover["challengeable"] and handover["challenged"] and handover["proposal"]["passed"] and not handover["proposal"]["executed"])
check("asked the higher quorum of the handover", int(handover["proposal"]["quorum"]) > int(epoch["proposal"]["quorum"]))
check("has the evaluation", len(deal["evaluations"]) == 1)

print("the allocations API (PostgreSQL):")
totals = account["totals"]
check("has nothing left to claim for the holder", all(t["claimable"] == "0" and t["pending"] == "0" for t in totals))
check("counts as claimed what the chain paid", any(t["claimed"] == paid for t in totals))

print("the chain:")
check(f"paid the holder {int(paid) / 1e18:.2f} tokens", int(paid) > 0)
# 60 days of unlocking counted from the DAC's approval, not from the proposal: a month in, about half.
check(f"unlocked {int(converted) / 1e16:.1f}% of the agents' rewards a month after the approval", 0.45e18 < int(converted) < 0.55e18)
# A quarter of what unlocks is the deal's own share, for its holders.
check(f"paid the agent {int(earned) / 1e18:.0f} of the DAC's main token: three quarters of that",
      abs(int(earned) - 60_000_000 * int(converted) * 3 // 4) < 10**18)
sys.exit(1 if check.failed else 0)
EOF

echo
echo "  FULL STACK OK"
