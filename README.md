# DAC × Bankr index module

A [DAC.cloud](https://dac.cloud) module that puts a Bankr index, and the tokens paired with it, under DAC governance.

- **An index.** A deal contract holds the index's two control roles, its rebalancer and its fee recipient, and uses them only through governance. Index holders are paid rewards without ever moving their index token.
- **A token paired with an index.** A deal takes over what the token's creator earns: the trading fees and the vested allocation. This is what lets a token's community form a DAC on the token itself and run the index it is paired with.

## What is here

| Path | What it is |
| --- | --- |
| `src/` | The module's contracts (Solidity, Foundry) |
| `test/` | Unit tests, and fork tests against live Bankr contracts on Base |
| `script/` | Shared deployment sequence and the end-to-end runs on a local fork |
| `packages/core` | TypeScript library: transfer history → time-weighted balances → Merkle epoch; proposal and claim encoders |
| `packages/cli` | `bnkr-index`: inspect an index, token or deal, hand a token's income over, build and publish reward epochs, claim |
| `packages/backend` | Small public API that serves published allocations and ready-made claim transactions |

### Contracts

- `BnkrIndexManagerDeal` takes over an existing index. The owner offers the rebalancer role at Bankr; the deal accepts it inside the DAC's approval, and only if the live index matches the terms the DAC voted on.
- `BnkrIndexDeal` creates the index inside `createDealProposal`, paid by a sponsor who authorized `(dac, proposer, amount)` on the module factory.
- `BnkrTokenDeal` takes over a Bankr token's creator income through a `BnkrFeeProxy`. It attaches inside the DAC's approval, and only if the proxy then holds what the terms promise. Trading fees are split between the token's holders and the DAC treasury; vested tokens go to the treasury whole.
- `BnkrFeeProxy` is the address a token is launched to before any DAC exists. It passes everything it earns to its owner: the creator at first, later the deal of the DAC the creator named.
- `IndexHolderRewards` holds the holders' budget and pays it out by Merkle epochs. Anything sent to it is budget. Each epoch covers the blocks since the previous one, sets its amounts aside, and can never pay more than that. Claims open after a challenge window and pay the holder whoever sends the transaction.
- `TimeUnlockEvaluator` unlocks a deal's rewards with time alone (cliff, then linear).
- `BnkrIndexModuleFactory`, `BnkrIndexProposalFactory` wire the three deal kinds, the evaluator and the quorum rules into the kernel. The factory also creates the fee proxies, so a deal can tell a genuine one.

Staked agents act through typed proposals (`BnkrProposalType`); the DAC itself can cancel a plan or an epoch, or move the roles or the proxy out, with `DEAL_MESSAGE` kinds (`BnkrDealMessage`).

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
./script/e2e-fork.sh       # an index deal, as real transactions on a local anvil fork
./script/e2e-token-fork.sh # a token launch, its community's DAC and the token deal, likewise
```

`e2e-fork.sh` needs live stock prices, so run it during the US market session. `e2e-token-fork.sh` uses a crypto index and runs at any time.

## A token paired with an index

A Bankr launch names one fee recipient. That address earns the creator's share of the trading fees (95% of the 0.7% pool fee, paid in the token and in the index it is paired with) and receives the vested 15% of the supply. The fee rights can be moved later; the vesting recipient can never be changed. A community's DAC, though, is created on a token that is already live. The fee proxy bridges the two.

```bash
# 1. The creator makes a proxy, then launches on Bankr with the proxy as fee recipient.
PRIVATE_KEY=... pnpm bnkr-index token proxy create --module <module factory>

# Until a DAC takes over, the creator is paid; anyone can trigger it.
pnpm bnkr-index token proxy show <proxy> --token <token>
PRIVATE_KEY=... pnpm bnkr-index token proxy collect <proxy> <token>

# 2. The DAC is created on the token (the kernel's existing-token flow). The creator names it.
PRIVATE_KEY=... pnpm bnkr-index token proxy allow <proxy> <dac>

# 3. An agent proposes a BNKR_TOKEN deal; the DAC's approval takes the proxy over.
#    From then on anyone can have the deal collect and pass the income on.
PRIVATE_KEY=... pnpm bnkr-index token claim <deal>
pnpm bnkr-index deal <deal>
```

Where the income goes:

| Income | To the token's holders | To the DAC treasury |
| --- | --- | --- |
| Trading fees, in the token and in the index | the governed share (`holderFeeShareBps`, at most half) | the rest |
| Vested tokens | nothing | all of it |

In a DAC created on the token, the treasury's part of the token arrives wrapped as the DAC's main token. Such a DAC cannot mint: its agents' rewards are paid from the treasury, so this income is what funds them.

A token that was launched to somebody's own account can be committed too, with two ordinary transactions from that account:

```bash
pnpm bnkr-index token commit <token> --proxy <proxy> --recipient <account>   # prints them; --send sends them
```

The first moves the fee rights to the proxy, for good. The second lets the proxy move the vested tokens as they unlock, and stays in that account's hands: it can withdraw the allowance, and `bnkr-index deal` then shows what is no longer covered. A deal on such terms activates only while the allowance covers everything still locked.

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

The same steps pay the holders of a token under a token deal. There a balance of the DAC's wrapped main token counts as a balance of the token, so wrapping to vote costs a holder nothing. The token contract (it holds the unvested allocation), the fee proxy, the DAC treasury, the wrapper and Doppler's contracts are never holders.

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

New, unaudited code. Bankr's and Doppler's contracts are used as deployed; their trust assumptions apply.

Not yet confirmed with a live launch: that Bankr accepts a contract as the fee recipient of a launch (its docs treat multisigs as ordinary recipients, and nothing on-chain prevents it). Launches with Bankr's "quote-only fees" option keep the creator's fee share on a different contract and are not supported.
