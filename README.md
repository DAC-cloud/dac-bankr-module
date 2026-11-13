# DAC × Bankr index module

A [DAC.cloud](https://dac.cloud) module that puts a Bankr index under DAC governance. A deal contract holds the index's two control roles, its rebalancer and its fee recipient, and uses them only through governance. Index holders are paid rewards without ever moving their index token.

## What is here

| Path | What it is |
| --- | --- |
| `src/` | The module's contracts (Solidity, Foundry) |
| `test/` | Unit tests, and fork tests against live Bankr contracts on Base |
| `script/` | Shared deployment sequence and the end-to-end run on a local fork |
| `packages/core` | TypeScript library: transfer history → time-weighted balances → Merkle epoch; proposal and claim encoders |
| `packages/cli` | `bnkr-index`: inspect an index or deal, build and publish reward epochs, claim |
| `packages/backend` | Small public API that serves published allocations and ready-made claim transactions |

### Contracts

- `BnkrIndexManagerDeal` takes over an existing index. The owner offers the rebalancer role at Bankr; the deal accepts it inside the DAC's approval, and only if the live index matches the terms the DAC voted on.
- `BnkrIndexDeal` creates the index inside `createDealProposal`, paid by a sponsor who authorized `(dac, proposer, amount)` on the module factory.
- `IndexHolderRewards` holds the holders' budget and pays it out by Merkle epochs. Anything sent to it is budget. Each epoch covers the blocks since the previous one, sets its amounts aside, and can never pay more than that. Claims open after a challenge window and pay the holder whoever sends the transaction.
- `TimeUnlockEvaluator` unlocks a deal's rewards with time alone (cliff, then linear).
- `BnkrIndexModuleFactory`, `BnkrIndexProposalFactory` wire the two deal kinds, the evaluator and the quorum rules into the kernel.

Staked agents act through typed proposals (`BnkrProposalType`); the DAC itself can cancel a plan or an epoch, or move the roles out, with `DEAL_MESSAGE` kinds (`BnkrDealMessage`).

## Requirements

- **Foundry ≥ 1.8.4.** Base's stock tokens are B20 native precompiles; older Foundry cannot execute them in a fork. `foundry.toml` selects `hardfork = "base:Cobalt"`.
- **The kernel** at `lib/dac-cloud-contracts` (currently a symlink to a sibling checkout of `dac-cloud-contracts`).
- **Node 22+ and pnpm** for the TypeScript packages.
- **`BASE_RPC_URL`**: an archive-capable Base RPC. With an Alchemy URL the tooling reads transfer history through `alchemy_getAssetTransfers`; with any other RPC it falls back to `eth_getLogs`.

## Running

```bash
export BASE_RPC_URL=...

forge test                 # contracts: unit tests + fork tests at a pinned Base block
pnpm install
pnpm test                  # TypeScript; also rewrites test/fixtures/epoch.json, which a Forge test reads
./script/e2e-fork.sh       # everything as real transactions on a local anvil fork
```

`e2e-fork.sh` needs live stock prices, so run it during the US market session.

## Holder rewards, step by step

```bash
# 1. Work out who held the index since the last epoch and what each is owed.
pnpm bnkr-index epoch build --rewards <rewards> --token <token>=all --uri <api>/v1/8453/<rewards>/epochs --out epoch.json

# 2. Let holders see it before the vote.
UPLOAD_TOKEN=... pnpm bnkr-index epoch upload epoch.json --api <api>

# 3. Publish it by staked-agent proposal.
PRIVATE_KEY=... pnpm bnkr-index epoch propose epoch.json --deal <deal>
PRIVATE_KEY=... pnpm bnkr-index proposal vote <deal> <id>
PRIVATE_KEY=... pnpm bnkr-index proposal execute <deal> <id>

# Anyone can recompute an epoch from the chain and compare.
pnpm bnkr-index epoch verify epoch.json

# 4. After the challenge window: show what a holder is owed, or send the claim for them.
pnpm bnkr-index claim <holder> --rewards <rewards> --api <api>
PRIVATE_KEY=... pnpm bnkr-index claim <holder> --rewards <rewards> --api <api> --send
```

How an allocation is computed: for the epoch's block range, every account's balance of the index token is weighted by the seconds it was held (from the token's `Transfer` history); each token's total is split in proportion, rounding down. The zero address, the index itself, the deal, the rewards contract, Uniswap's PoolManager and Bankr's hook are never holders.

## Allocations API

`packages/backend` is a read-mostly HTTP service. It holds no keys and moves no money.

| Route | Returns |
| --- | --- |
| `GET /health` | `{ "ok": true }` |
| `GET /v1/:chainId/:rewards/epochs` | Known allocation files with their on-chain state |
| `GET /v1/:chainId/:rewards/epochs/:root` | One full allocation file |
| `GET /v1/:chainId/:rewards/accounts/:account` | What the account is owed, with proofs, and a `transaction` (`to`, `data`, `value`, `chainId`) that claims everything claimable |
| `POST /v1/:chainId/:rewards/epochs` | Stores a file. Needs `Authorization: Bearer $UPLOAD_TOKEN` unless the file's root is already published on-chain |

Environment: `RPC_URL` (required), `DATABASE_URL` (PostgreSQL; without it files stay in memory), `UPLOAD_TOKEN`, `PORT`.

Deploying on Railway: `railway.toml` builds `packages/backend/Dockerfile` from the repository root. Add a Postgres service, reference its `DATABASE_URL`, and set `RPC_URL` and `UPLOAD_TOKEN`.

## Status

New, unaudited code. Bankr's contracts are used as deployed; their trust assumptions apply.
