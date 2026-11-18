# DAC × Bankr index module

A [DAC.cloud](https://dac.cloud) module that puts a Bankr index, and the tokens paired with it, under DAC governance.

- **An index.** A deal contract holds the index's two control roles, its rebalancer and its fee recipient, and uses them only through governance. Index holders are paid rewards without ever moving their index token.
- **A token paired with an index.** A deal takes over what the token's creator earns: the trading fees and the vested allocation. This is what lets a token's community form a DAC on the token itself and run the index it is paired with.

## What is here

| Path | What it is |
| --- | --- |
| `src/` | The module's contracts (Solidity, Foundry) |
| `test/` | Unit tests, and fork tests against live Bankr contracts on Base |
| `script/` | Deployment (`Deploy.s.sol`), the wiring it shares with the tests, and the end-to-end runs on a local fork |
| `packages/core` | TypeScript library: transfer history → time-weighted balances → Merkle epoch; proposal and claim encoders |
| `packages/cli` | `bnkr-index`: inspect an index, token or deal, hand a token's income over, build and publish reward epochs, claim |
| `packages/backend` | Small public API that serves published allocations and ready-made claim transactions |

### Contracts

- `BnkrIndexManagerDeal` takes over an existing index. The owner offers the rebalancer role at Bankr; the deal accepts it inside the DAC's approval, and only if the live index matches the terms the DAC voted on. Before offering anything to a deal, check that it is what it says: `bnkr-index deal <deal> --dac <the DAC you mean>` shows whether that DAC lists it.
- `BnkrIndexDeal` creates the index inside `createDealProposal`, paid by a sponsor who authorized `(dac, proposer, amount)` on the module factory.
- `BnkrTokenDeal` takes over a Bankr token's creator income through a `BnkrFeeProxy`. It attaches inside the DAC's approval, and only if the proxy then holds what the terms promise. Trading fees are split between the token's holders and the DAC treasury; vested tokens go to the treasury whole.
- `BnkrFeeProxy` is the address a token is launched to before any DAC exists. It passes everything it earns to its owner: the creator at first, later the deal of the DAC the creator named.
- `IndexHolderRewards` holds the holders' budget and pays it out by Merkle epochs. Anything sent to it is budget. Each epoch covers the blocks since the previous one and names them, so a proposal made for other blocks is refused; it sets its amounts aside, and can never pay more than that. Claims open after a challenge window and pay the holder whoever sends the transaction; a claim that was paid already is passed over, so a batch does not fail because somebody else sent one of its claims first.
- `TimeUnlockEvaluator` unlocks a deal's rewards with time alone (cliff, then linear).
- `BnkrIndexModuleFactory`, `BnkrIndexProposalFactory` wire the three deal kinds, the evaluator and the quorum rules into the kernel. The factory also creates the fee proxies, so a deal can tell a genuine one.

Staked agents act through typed proposals (`BnkrProposalType`). The DAC itself can cancel a plan or an epoch, publish an epoch, or move the roles or the proxy out, with `DEAL_MESSAGE` kinds (`BnkrDealMessage`): none of that depends on a deal still having agents.

Handing an index's roles, or a token's fee proxy, to somebody else cannot be undone: Bankr has no way back. Two terms guard that step, and every deal states them when it is created (`GovernanceTerms`):

- **`executionDelay`.** A proposal that hands a role or the proxy on (`SET_FEE_RECIPIENT`, `TRANSFER_REBALANCER`, `TRANSFER_PROXY`) waits this long, from the vote that passed it, before it can be executed. That is the DAC's time to veto it (`CAST_VETO_DEAL`, on a deal created with `vetoEnabled`). It is never zero and at most half of the deal's execution window, so a proposal that has waited can still be executed. Nothing else waits: rebalances, the mode, the holders' share, reward epochs and funding are executable as soon as they have passed. A later proposal or the DAC can put most of that right; moving the deal's idle funds into the holders' budget (`FUND_REWARDS`) cannot be undone, though it can only ever reach the holders.
- **`lockRoles`.** A deal created with this option can never hand its roles, or its fee proxy, to anybody: its agents have no such proposal and the DAC no such message. Once the kernel has closed the deal, anyone can send them back where they came from (`bnkr-index reclaim <deal>`): the index to whoever handed it over, the proxy, as good as new, to whoever held it before. The deal then manages nothing more, but its holders' rewards go on: the DAC, and agents who stayed, still publish and cancel epochs.

## Requirements

- **Foundry ≥ 1.8.4.** Base's stock tokens are B20 native precompiles; older Foundry cannot execute them in a fork. `foundry.toml` selects `hardfork = "base:Cobalt"`.
- **The dependencies**, which are git submodules under `lib/`: the DAC.cloud kernel, and the OpenZeppelin and forge-std commits the kernel is built against. The kernel's own nested submodules are not needed.

  ```bash
  git submodule update --init
  ```
- **Node 22+ and pnpm** for the TypeScript packages.
- **`BASE_RPC_URL`**: an archive-capable Base RPC. With an Alchemy URL the tooling reads transfer history through `alchemy_getAssetTransfers`; with any other RPC it falls back to `eth_getLogs`. `.env.example` lists every variable the repository reads.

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

## Deploying

The module is deployed once per kernel, on Base mainnet: Bankr's and Doppler's addresses are fixed in `script/common/Deployers.sol`.

```bash
CORE_MODULE=<the kernel's core module factory> \
  forge script script/Deploy.s.sol --rpc-url base --broadcast --private-key <deployer key>
```

It deploys the three deal implementations, the proposal factory, the rewards factory and the module factory, prints the addresses and writes them to `deployments/base.json`. Nothing it deploys has an owner or can be upgraded. A DAC starts using the module by approving the module factory with an `ADD_MODULE` proposal.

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

The first moves the fee rights to the proxy, for good. The second lets the proxy move the vested tokens as they unlock, and stays in that account's hands: it can withdraw the allowance, and `bnkr-index deal` then shows what is no longer covered. A deal on such terms activates only while the allowance covers everything still locked. Whatever that account does afterwards can hold back the vested tokens only; the fees keep reaching the deal.

Things to know before using a proxy:

- **One proxy per token.** Once a deal owns the proxy it collects for its own token only.
- **Hand the proxy over with `allow`,** not with `transferOwnership`. A deal that was given the proxy directly refuses to activate with it. Whoever handed it over takes it back with `bnkr-index reclaim <deal>`; after the approval deadline anyone can send it back.
- **Before a DAC attaches, anyone can trigger a payout** to the owner. Afterwards only the owning deal can: it splits what arrives during its own `claim`.
- **Who can move the proxy on is a term of the deal.** Without `lockRoles`, the DAC can with a `DEAL_MESSAGE` proposal (`TRANSFER_PROXY`), and so can the deal's agents, whose proposal waits the deal's execution delay first: to a deal that follows, or to any address. With `lockRoles` nobody can; the proxy goes back to whoever held it before, once the kernel has closed the deal.
- **Write the vesting term for the day of the approval.** `vestingLocked` is what must not have vested yet when the deal activates. Vesting runs with time, so name what will be left once the vote is over; terms that already cannot be met are refused when the deal is proposed.
- **The deal checks the pool, not the launch.** It requires a locked pool quoted in a Bankr index. A token launched outside Bankr's standard configuration can be built so that its pool leaves the locked state later, which ends the fee income (vested tokens keep coming). Look at how a token was launched before voting on it.

## Holder rewards, step by step

```bash
# 1. Work out who held the index since the last epoch and what each is owed.
pnpm bnkr-index epoch build --rewards <rewards> --token <token>=all --uri <api>/v1/8453/<rewards>/epochs/{root} --out epoch.json

# 2. Let holders see it before the vote.
UPLOAD_TOKEN=... pnpm bnkr-index epoch upload epoch.json --api <api>

# 3. Publish it by staked-agent proposal.
PRIVATE_KEY=... pnpm bnkr-index epoch propose epoch.json --deal <deal>
PRIVATE_KEY=... pnpm bnkr-index proposal vote <deal> <id>
PRIVATE_KEY=... pnpm bnkr-index proposal execute <deal> <id>

# Anyone can work an epoch out again from the chain and compare, before the vote or after.
# Name the deal: the file alone could point at a contract of its builder's making.
# Exits non-zero unless it is VERIFIED.
pnpm bnkr-index epoch verify epoch.json --deal <deal> --proposal <id>

# 4. After the challenge window: show what a holder is owed, or send the claims for them.
pnpm bnkr-index claim <holder> --rewards <rewards> --api <api>
PRIVATE_KEY=... pnpm bnkr-index claim <holder> --rewards <rewards> --api <api> --send

# If an epoch's file is ever lost, anyone can build it again from the chain.
pnpm bnkr-index epoch rebuild --rewards <rewards> --epoch <n> --out epoch.json
```

`epoch build` ends the epoch at the newest block that is final (about twenty minutes behind the head on Base), unless `--to-block` says otherwise: a root published for blocks that are later reorganised would describe a history that did not happen.

`claim --send` sends at most a hundred claims per transaction, as many transactions as it takes. A transaction is all or nothing, so if one would fail (a token that refuses to pay this holder, say) its claims are tried one by one: what can be paid is sent, the rest is named. `--token <address>` claims in one token only.

How an allocation is computed: for the epoch's block range, every account's balance of the index token is weighted by the seconds it was held (from the token's `Transfer` history); each token's total is split in proportion, rounding down. The zero and dead addresses, the index itself, the deal, the rewards contract, Uniswap's PoolManager, Bankr's hook and Doppler's contracts are never holders.

The same steps pay the holders of a token under a token deal. There a balance of the DAC's wrapped main token counts as a balance of the token, so wrapping to vote costs a holder nothing. Beyond the addresses above, the token contract (it holds the unvested allocation), the fee proxy, the DAC treasury and the wrapper are never holders.

What keeps this honest:

- **The history is checked against the token.** Before anything is computed, every balance the transfer history gives must be the one the token reports, and together they must add up to its supply, both at the block before the epoch starts and at its last block. A history that starts too late or was cut short fails; it does not quietly pay the wrong holders. What this cannot see is two lost records inside the epoch that cancel each other out.
- **`epoch verify` takes nothing that decides who is paid from the file.** The rewards contract is the one behind the deal the verifier names. The token, what counts as holding it and who is left out are read from that contract and its deal, as they stood at the epoch's last block; the block range and totals are compared with what the contract recorded, and with the proposal if one is named. A file that leaves out more addresses than the deal's rules do fails until each is accepted by name (`--accept-exclusion <address>`).
- **A wrong root is contained.** It can misdirect only what its own epoch set aside, and the deal's agents or the DAC can cancel it during the challenge window.
- **A lost file is not a lost epoch.** The allocations behind a published root can be built again from the chain by anyone (`epoch rebuild`), and the API accepts them from anyone.

Rounding leaves at most one unit per holder and token unallocated. That dust, like any allocation nobody ever claims, stays set aside in the rewards contract for good.

## Allocations API

`packages/backend` is a read-mostly HTTP service. It holds no keys and moves no money.

| Route | Returns |
| --- | --- |
| `GET /health` | `{ "ok": true }` |
| `GET /v1/:chainId/:rewards/epochs` | Known allocation files with their on-chain state, and under `missing` the live epochs the service has no file for |
| `GET /v1/:chainId/:rewards/epochs/:root` | One full allocation file |
| `GET /v1/:chainId/:rewards/accounts/:account` | What the account is owed, with proofs, and the transactions that claim it: `transactions` (each `to`, `data`, `value`, `chainId`, at most a hundred claims), of which `transaction` is the first. `?token=<address>` narrows them to one token. Totals tell `claimable`, `pending` (in a challenge window), `claimed`, and `proposed` (in a file whose epoch is not published, and may never be) |
| `POST /v1/:chainId/:rewards/epochs` | Stores a file; see below |

A claim transaction is all or nothing: if it would fail, because a token refuses to pay the account, ask again with `?token=` for the others.

Uploads. With `Authorization: Bearer $UPLOAD_TOKEN` a file can be stored before the vote, so holders can inspect a proposed epoch, and can replace an earlier file for the same root. Without the token, anybody can supply the allocations behind a root that is live on a rewards contract the service already serves, and nothing else. Either way the file has to hash to its own root, and once the root is on-chain its block range and totals have to be the ones the contract recorded. What is stored is a clean copy: known fields only.

The service serves a rewards contract once it has been given a file for it with the token. For any other address it answers from its store and makes no call to the chain, so nobody can spend its RPC quota or its storage on a contract of their own. It has no rate limit of its own; put one in front of it.

Environment:

| Variable | |
| --- | --- |
| `RPC_URL` | Base RPC (required; `BASE_RPC_URL` works too) |
| `DATABASE_URL` | PostgreSQL. Required when `NODE_ENV=production`, as in the container; elsewhere files stay in memory without it |
| `UPLOAD_TOKEN` | The upload secret, at least 16 characters. Without it nothing can be uploaded for a contract the service does not serve yet |
| `PORT` | Port to listen on (default 8080) |
| `ALLOW_MEMORY_STORE` | `1` lets the service run without a database when `NODE_ENV=production`; files are then lost on every restart |

Deploying on Railway: `railway.toml` builds `packages/backend/Dockerfile` from the repository root. Add a Postgres service, reference its `DATABASE_URL`, and set `RPC_URL` and `UPLOAD_TOKEN`.

## Writing your own module

This repository doubles as a worked example of a DAC.cloud module that governs an outside protocol. The patterns worth copying:

- **Typed proposals.** Agents get proposal types, never calldata: `BnkrProposalType` lists them, `_beforeCreateProposal` rejects what cannot work before anybody votes (for a rebalance it dry-runs Bankr's own checks), and `_executeModuleManagementProposal` builds each external call from the proposal's fields. Quorum and veto rules per type live in `BnkrIndexProposalFactory`.
- **`DEAL_MESSAGE` kinds.** `_onMessageDeal` gives the DAC's own voters a direct lever over a deal (`BnkrDealMessage`), and returns false for anything it does not know, so the kernel rejects it.
- **Activation that cannot leave a deal empty-handed.** `_beforeApprove` takes the roles or the proxy in the same transaction as the DAC's approval and reverts unless the deal ends up holding what its terms promise.
- **Income the kernel can see.** Money goes back to the treasury through `DealCell.transferCapital`, the path an evaluator counts as revenue (`BnkrRewardsDealBase`).
- **Controlled contracts.** Anything that holds main token on the way to somebody else is registered with `_registerRelatedContract`, so it neither votes nor counts as votable supply.
- **A factory that implements `IModuleFactory` itself** when it has to know who is asking for a deal (`BnkrIndexModuleFactory`), and a linked library when a deal outgrows the contract size limit (`BnkrIndexLib`).
- **A wait before execution, for what cannot be undone.** The kernel lets a passed proposal be executed at once, which is right for day-to-day management. `BnkrRewardsDealBase` makes the few irreversible types wait without getting in the kernel's way: the check sits in `_executeModuleManagementProposal`, so an early call reverts as a whole and the proposal stays executable; the wait runs from the proposal's `resolutionTime`, which the kernel sets in the vote that passes it; and the wait is kept to half of `executionValidityDuration`, checked when the deal is created and again in `_afterCreateProposal`, so nothing can expire while it waits.
- **One wiring for tests and scripts** (`script/common/Deployers.sol`), fork tests against the live protocol at a pinned block, and an end-to-end script that sends every step as a real transaction.

## Security and status

New, unaudited code. [`SECURITY.md`](SECURITY.md) says how to report a vulnerability, what the contracts trust, who can do what, and the known limits. Bankr's and Doppler's contracts are used as deployed; their trust assumptions apply.

Not yet confirmed with a live launch: that Bankr accepts a contract as the fee recipient of a launch (its docs treat multisigs as ordinary recipients, and nothing on-chain prevents it). Launches with Bankr's "quote-only fees" option keep the creator's fee share on a different contract and are not supported.

Released under the [MIT licence](LICENSE).
