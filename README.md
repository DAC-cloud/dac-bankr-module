# DAC × Bankr index module

A [DAC.cloud](https://dac.cloud) module that puts a Bankr index, and the tokens paired with it, under DAC governance.

- **An index.** A deal contract holds the index's two control roles, its rebalancer and its fee recipient, and uses them only through governance. Index holders are paid rewards without ever moving their index token.
- **A Bankr token.** A deal takes over what the token's creator earns: the trading fees and the vested allocation. This is what lets a token's community form a DAC on the token itself, and run the index it is paired with if it is paired with one.

## What is here

| Path | What it is |
| --- | --- |
| `src/` | The module's contracts (Solidity, Foundry). `src/periphery` holds a flash filler for Bankr's rebalance auctions, which is no part of the module; `src/tooling` a probe the off-chain tooling runs inside a call, which nobody deploys |
| `test/` | Unit tests, and fork tests against live Bankr contracts on Base |
| `script/` | Deployment (`Deploy.s.sol`), the wiring it shares with the tests, and the end-to-end runs on a local fork |
| `packages/core` | TypeScript library: transfer history → time-weighted balances → Merkle epoch; proposal and claim encoders |
| `packages/cli` | `bnkr-index`: inspect an index, token or deal, hand a token's income over, run a rebalance plan, build and publish reward epochs, claim |
| `packages/backend` | Small public API that serves published allocations and ready-made claim transactions |

### Contracts

- `BnkrIndexManagerDeal` takes over an existing index. The owner offers the rebalancer role at Bankr; the deal accepts it inside the DAC's approval, and only if the live index matches the terms the DAC voted on. The index has to exist, under the rebalancer the terms name, when the deal is proposed: no deal can be written for an index that is yet to be made. Before offering anything to a deal, check that it is what it says: `bnkr-index deal <deal> --dac <the DAC you mean>` shows whether that DAC lists it, and which module's factory made it by the DAC's own record. A plan the owner proposed before handing the index over keeps running under the deal until its agents (`CANCEL_PLAN`) or the DAC (by message) cancel it: `bnkr-index index <vault>` shows one, and the DAC should look before it approves.
- `BnkrIndexDeal` creates the index inside `createDealProposal`, paid by a sponsor who authorized `(dac, proposer, amount)` on the module factory. The seed shares are the sponsor's: the deal holds them through Bankr's 24-hour lock on a new index's seed, and anyone can send them on afterwards (`bnkr-index claim-seed <deal>`).
- `BnkrTokenDeal` and `BnkrTokenV4Deal` take over a Bankr token's creator income through a `BnkrFeeProxy`: the first for a token Bankr launched through Doppler (paired with an index), the second for one launched through Bankr's own contracts (Launch v4, the Launch SDK). They share everything but how they read a launch (`BnkrTokenDealBase`). A deal attaches inside the DAC's approval, and only if the proxy then holds what the terms promise. Trading fees are split between the token's holders and the DAC treasury; vested tokens go to the treasury whole. `claim` passes everything on or nothing; `claimFees` and `claimToken` pass on one currency each, so that one which cannot move just now (a quote its issuer has paused, say) does not hold up the other.
- `BnkrFeeProxy` is the address a token is launched to before any DAC exists, through either launch path. It passes everything it earns to its owner: the creator at first, later the deal of the DAC the creator named. Its address follows from who made it and how many they made before, so nobody else can make the proxy at the address a creator is about to launch to.
- `IndexHolderRewards` holds the holders' budget and pays it out by Merkle epochs. Anything sent to it is budget. Each epoch covers the blocks since the previous one and names them, so a proposal made for other blocks is refused; it sets its amounts aside, and can never pay more than that. Claims open after a challenge window and pay the holder whoever sends the transaction; a claim that was paid already is passed over, so a batch does not fail because somebody else sent one of its claims first.
- `TimeUnlockEvaluator` unlocks a deal's rewards with time alone: evenly over so many days, or by a schedule of milestones, after a cliff if there is one. Its clock starts when the DAC approves the deal, not when the deal is proposed: the days a deal is voted on earn nothing. It closes the deal from a time its terms name, or never; with no schedule at all it does nothing but close the deal.
- `IndexPriceEvaluator` and `IndexBasketEvaluator`, for the two index deal kinds, unlock rewards with the index itself: the first as its price rises above where it stood at the DAC's approval, the second as it beats the basket it held then. See [Paying the agents for the index](#paying-the-agents-for-the-index).
- `BnkrIndexModuleFactory`, `BnkrIndexProposalFactory`, `BnkrIndexEvaluatorFactory` wire the four deal kinds, the evaluators and the quorum rules into the kernel. The module factory also creates the fee proxies, so a deal can tell a genuine one. The evaluator factory makes time unlocks through a `TimeUnlockEvaluatorFactory` it deploys itself, which keeps both under the contract size limit.

Staked agents act through typed proposals (`BnkrProposalType`). The DAC itself can cancel a plan or an epoch, publish an epoch, set an index's rebalancing mode, or move the roles or the proxy out, with `DEAL_MESSAGE` kinds (`BnkrDealMessage`): none of that depends on a deal still having agents.

Handing an index's roles, or a token's fee proxy, to somebody else cannot be undone: Bankr has no way back. Two terms guard that step, and every deal states them when it is created (`GovernanceTerms`):

- **`executionDelay`.** A proposal that hands a role or the proxy on (`SET_FEE_RECIPIENT`, `TRANSFER_REBALANCER`, `TRANSFER_PROXY`) waits this long, from the vote that passed it, before it can be executed. That is the DAC's time to veto it (`CAST_VETO_DEAL`). A veto the DAC has voted for holds from that vote on, whoever executes it and whether anybody does: the deal itself refuses the proposal (`Vetoed`). Under the kernel alone, a veto nobody executed inside the DAC's execution window would lapse. The kernel gives the DAC that veto only in a deal created with `vetoEnabled`, so the module refuses to create a deal that can hand its roles on without it. The wait is never zero and at most half of the deal's execution window, so a proposal that has waited can still be executed. Nothing else waits: rebalances, the mode, the holders' share, reward epochs and funding are executable as soon as they have passed. A later proposal or the DAC can put most of that right; moving the deal's idle funds into the holders' budget (`FUND_REWARDS`) cannot be undone, though it can only ever reach the holders.
- **`lockRoles`.** A deal created with this option can never hand its roles, or its fee proxy, to anybody: its agents have no such proposal and the DAC no such message. Once the kernel has closed the deal, anyone can send them back where they came from (`bnkr-index reclaim <deal>`): the index to whoever handed it over, its fee-recipient role to whoever held that, the proxy to whoever held it before, as good as new (or, if that was an earlier deal, still taken over). The deal then manages nothing more, but its holders' rewards go on: the DAC still publishes and cancels epochs, by message.
- **A closed deal takes no new proposal.** Once the kernel has closed a deal its stakers are free to leave, so whoever stayed would be the whole quorum. From then on the DAC runs the deal by message, until it appoints a liquidator (the kernel's `RECOVER_DEAL`), whose proposals the deal takes again.
- **A deal takes its index back.** A deal that handed its index on, to a deal that followed or to anybody else, accepts the rebalancer role again when the index's holder offers it (`takeBack`, which anyone can trigger). A deal with locked roles that followed another deal gives the index back this way when it ends.
- **An index is taken over between its trades, not inside one.** Bankr settles a trade of an index within one Uniswap unlock, and for that moment the vault's books are half-written and the index has no price. A DAC's approval of an index deal is refused from inside such a moment, and so is a reading by an index evaluator (`IndexUnsettled`). Otherwise whoever wrapped the approval in a trade of their own left the evaluators without a start, to be taken later at a moment of their choosing, and the DAC's funding uninvested.
- **A currency that cannot move does not keep a deal's roles for good.** When an index deal with locked roles has ended, `reclaim` claims each currency by itself, notes one that fails (`FeesNotClaimed`) and gives the roles back all the same; what the deal earned stays claimable for the DAC and the holders (`claimFees`, also on an ended deal), and it does not go to whoever receives the fee role. A token deal's `reclaim` makes the last claim first and does not give the proxy back without it, so that what the DAC earned is not left to the proxy's next owner; if that claim cannot be made at all, the DAC gives the proxy back by message (`RELEASE_PROXY`), knowing what stays behind.

## Requirements

- **Foundry ≥ 1.8.4.** Base's stock tokens are B20 native precompiles; older Foundry cannot execute them in a fork. `foundry.toml` selects `hardfork = "base:Cobalt"`.
- **The dependencies**, which are git submodules under `lib/`: the DAC.cloud kernel, and the OpenZeppelin and forge-std commits the kernel is built against. The kernel's own nested submodules are not needed.

  ```bash
  git submodule update --init
  ```
- **Node 22+ and pnpm** for the TypeScript packages.
- **Docker**, only for the allocations API's tests on PostgreSQL, its container image and the full-stack run.
- **`BASE_RPC_URL`**: an archive-capable Base RPC. With an Alchemy URL the tooling reads transfer history through `alchemy_getAssetTransfers`; with any other RPC it falls back to `eth_getLogs`. `.env.example` lists every variable the repository reads.

## Running

```bash
export BASE_RPC_URL=...

forge test                 # contracts: unit tests + fork tests at a pinned Base block
pnpm install
pnpm test                  # TypeScript; also checks the fixtures the Forge tests read (UPDATE_FIXTURES=1 rewrites them)
./script/e2e-fork.sh       # an index deal, as real transactions on a local anvil fork
./script/e2e-token-fork.sh # a token launch, its community's DAC and the token deal, likewise
./script/e2e-fullstack.sh  # the same product through the whole DAC.cloud stack; see below
```

The allocations API's tests run on its PostgreSQL store as well when given a database, each test file in a schema of its own:

```bash
docker run -d --name pg-test -e POSTGRES_PASSWORD=test -p 127.0.0.1:55432:5432 postgres:16-alpine
TEST_DATABASE_URL=postgres://postgres:test@127.0.0.1:55432/postgres pnpm test
```

Bankr's indexes trade only while every asset in them has a fresh price; for an index of stocks that is the US market session. The end-to-end scripts check this first and say so. To run them at any other time, fork a block from inside a session: `E2E_FORK_BLOCK=<number> ./script/e2e-fork.sh`. Chain time in these runs moves by the script's own steps, so a slow machine gets the same run as a fast one.

`e2e-fullstack.sh` runs the token product with everything DAC.cloud around it on one fork: the kernel deployed by its own script, this module by `Deploy.s.sol`, DAC.cloud's indexer and backend, the DAC core CLI for every step of governance (creating the DAC and the deal, voting, the DAC's veto of a handover, evaluation), and this module's CLI and allocations API for the rest. It needs Docker and checkouts of `dac-cloud-indexer`, `dac-cloud-backend` and `dac-cloud-sdk` beside this repository. Everything it starts has names and ports of its own and is removed at the end.

## Deploying

The module is live on Base mainnet since 2026-12-07 (block 67,387,418 on). [`deployments/base.json`](deployments/base.json) is the record; the sources of every contract are on Sourcify as exact matches.

| | |
| --- | --- |
| Module factory: what a DAC approves with `ADD_MODULE`, and what `--module` means when left out | `0xeac9B53B63B6fdaCDAbd76bD378f958F5c405DE3` |
| Proposal factory | `0xb7b089e494c68Ed58471F592B59B00d67aBe6613` |
| Rewards factory | `0x2470e1679C7Ba5032578D99a57BF4C2F8224c271` |
| Evaluator factory | `0xC347ad5a71b20d3C8F80d975FE0Cc719430013ef` |
| Deal implementations: index, manager, token, token v4 | `0xfd8a51DDBaA424F93dE7e344fffe0FB046Cde5e2`, `0x587B4f5e23C04563Ab7562716518F81AC09Cd938`, `0x94ac76Db97d423871c3d469f6d37380C6F372243`, `0xff29B471956A9CD6A21B21De0d7F9D9F079c69E7` |

The tooling has the module factory's address built in (`BASE_MAINNET.module` in `packages/core`): commands mean it wherever a module is to be named, and `bnkr-index deal`, `proposal vote`, `epoch verify` and `token proxy show` say whether a deal or a fee proxy was made by it. `--module <address>` names another deployment, on a fork say.

The module is deployed once per kernel: the addresses of the DAC.cloud kernel (deployed at block 64,324,990 from commit `18b3f57`, the one `lib/dac-cloud-contracts` pins), of Bankr's contracts (its indexes, its Launch v4 factory) and of Doppler are fixed in `script/common/Deployers.sol`. This is how it was deployed, and how a fork gets one of its own:

```bash
forge script script/Deploy.s.sol --rpc-url base --broadcast --private-key <deployer key>
```

It deploys the four deal implementations with the two libraries they link, the rewards, proposal and evaluator factories and the module factory: ten transactions, the largest about seven million gas. It prints the addresses and writes them to `deployments/base.json` (`DEPLOYMENT_FILE` names another file, for a run against a fork). That file is the record of the deployment and belongs in the repository; everything else under `deployments/` is ignored. Build with the kernel's compiler settings, which `foundry.toml` follows: the deals inherit the kernel's contracts. Publish the sources with the same run (`--verify` and an explorer key, or Sourcify afterwards), so that a DAC can read what it is asked to approve. Nothing it deploys has an owner or can be upgraded. A DAC starts using the module by approving the module factory with an `ADD_MODULE` proposal.

## A Bankr token

A Bankr launch names a fee recipient. That address earns the creator's share of the trading fees and receives the vested part of the supply. The fee rights can be moved later; the vesting recipient can never be changed. A community's DAC, though, is created on a token that is already live. The fee proxy bridges the two.

Bankr has launched tokens two ways, and each has its deal kind. The CLI tells them apart by itself (`bnkr-index token show <token>`) and writes the right one:

| | Doppler (until the end of November 2026) | Launch v4: Bankr's own contracts, the Launch SDK |
| --- | --- | --- |
| Deal kind | `BNKR_TOKEN` | `BNKR_TOKEN_V4` |
| Quoted in | a Bankr index | what Bankr lists (WETH, USDC, a stock token), or on a launchpad that allows it any contract at all; a deal names the quote or takes any (`--any-quote`) |
| Creator's fees | 95% of the 0.7% pool fee, in the token and the index | the fee recipients' part of the creators' bucket on Bankr's fee ledger, in the quote |
| Vesting | inside the token contract | in an escrow of the launch's own |
| Not taken | a pool that is not locked, or not quoted in the index | a launch that allows a community takeover |

A Launch v4 launch can allow a *community takeover*: Bankr's takeover authority can then move the creators' fees to somebody else after a public notice. A deal would promise the DAC an income a third party can take away, so no token deal takes such a token: it is refused when proposed and again when approved. The community can still form a DAC on the token itself, with the token as the wrapped main token; only the creator's income stays out of it.

A launch made to a contract has to say so on Launch v4: name the proxy as fee recipient and as vesting recipient with `allowCodeVestingRecipient` set. Bankr takes a contract as fee recipient only once it has restricted claims on its fees to itself, which every proxy does when it is made. A launch that binds a hook extension has to name the extension's payee as well, and not the proxy: left out, the payee is the first fee recipient, and the extension's fees are credited to it as claims at Uniswap's PoolManager (ERC-6909), which a proxy has no way to redeem.

```bash
# 1. The creator makes a proxy, then launches on Bankr with the proxy as fee recipient.
PRIVATE_KEY=... pnpm bnkr-index token proxy create

# Until a DAC takes over, the creator is paid; anyone can trigger it.
pnpm bnkr-index token proxy show <proxy> --token <token>
PRIVATE_KEY=... pnpm bnkr-index token proxy collect <proxy> <token>

# 2. The DAC is created on the token (the kernel's existing-token flow). The creator names it.
PRIVATE_KEY=... pnpm bnkr-index token proxy allow <proxy> <dac>

# 3. An agent proposes a token deal (BNKR_TOKEN or BNKR_TOKEN_V4, from how the token was launched):
#    this CLI writes its terms, the DAC core CLI creates it.
pnpm bnkr-index deal-file token --dac <dac> --name "..." \
  --token <token> --proxy <proxy> --vesting-locked <tokens> --holder-fee-share 2000 \
  --execution-delay 21600 --rewards-limit <main tokens> --unlock-days 60 --out deal.json
dac deal create deal.json --dac <dac>

# 4. The DAC's approval takes the proxy over. From then on anyone can have the deal
#    collect and pass the income on.
PRIVATE_KEY=... pnpm bnkr-index token claim <deal>
pnpm bnkr-index deal <deal> --dac <dac>
```

Where the income goes:

| Income | To the token's holders | To the DAC treasury |
| --- | --- | --- |
| Trading fees: in the token and the index (Doppler), in the quote (Launch v4) | the governed share (`holderFeeShareBps`, at most half) | the rest |
| Vested tokens | nothing | all of it |

In a DAC created on the token, the treasury's part of the token arrives wrapped as the DAC's main token. Such a DAC cannot mint: its agents' rewards are paid from the treasury, so this income is what funds them.

A token that was launched to somebody's own account can be committed too, with ordinary transactions from that account:

```bash
pnpm bnkr-index token commit <token> --proxy <proxy> --recipient <account>   # prints them; --send sends them
```

The proxy has to come from the module's own factory (the one deployed on Base, unless `--module` names another), and it has to be owned by the account committing (or by whoever `--owner` names, if that is meant): a contract can call itself a fee proxy of any factory, and the income goes to whoever owns the proxy. The first transaction moves the fee rights to the proxy, for good. The second lets the proxy move the vested tokens as they unlock, and stays in that account's hands: it can withdraw the allowance, and `bnkr-index deal` then shows what is no longer covered. A deal on such terms activates only while the allowance covers everything still locked. Whatever that account does afterwards can hold back the vested tokens only; the fees keep reaching the deal.

For a Launch v4 token that route is weaker still. Bankr's escrow lets only the beneficiary release its vest, so the proxy can pass on only what the account has released itself (`bnkr-index token release <token> --recipient <account>` prepares that transaction). Launching to a proxy in the first place avoids all of this. Its fee rights may also be in two buckets, the creators' and, on a launchpad that shares it, the early-trading surplus: `token commit` moves both.

Things to know before using a proxy:

- **One proxy per token.** Once a deal owns the proxy it collects for its own token only.
- **Hand the proxy over with `allow`,** not with `transferOwnership`. A deal that was given the proxy directly refuses to activate with it. Whoever handed it over takes it back with `bnkr-index reclaim <deal>`; after the approval deadline anyone can send it back.
- **Before a DAC attaches, anyone can trigger a payout** to the owner. Afterwards only the owning deal can: it splits what arrives during its own `claim`.
- **Who can move the proxy on is a term of the deal.** Without `lockRoles`, the DAC can with a `DEAL_MESSAGE` proposal (`TRANSFER_PROXY`), and so can the deal's agents, whose proposal waits the deal's execution delay first: to a deal that follows, or to any address. With `lockRoles` nobody can; the proxy goes back to whoever held it before, once the kernel has closed the deal: free of the takeover if that is its creator, still taken over if it is an earlier deal, which then collects and splits its income as before.
- **Write the vesting term for the day of the approval.** `vestingLocked` is what must not have vested yet when the deal activates. Vesting runs with time, so name what will be left once the vote is over; terms that already cannot be met are refused when the deal is proposed.
- **The deal checks the pool, not the launch.** A Doppler token's deal requires a locked pool quoted in the index. A token launched outside Bankr's standard configuration can be built so that its pool leaves the locked state later, which ends the fee income (vested tokens keep coming); and whoever controls such a token's Doppler hook can change the pool's fee while it stays locked. A Launch v4 token's deal requires a pool of Bankr's launch factory, quoted in the token the terms name (or any), whose launch allows no takeover; the factory's locker has no way to take the liquidity out. A Launch v4 extension adds a fee of its own to each trade and can refuse buys. Look at how a token was launched before voting on it.
- **The quote is part of what the DAC judges.** A Launch v4 token's fees are paid in what its pool is quoted in. Bankr lists a few quotes; every launchpad registered so far may also take one Bankr does not list, which can be any contract: worth nothing, or one that decides itself who can move it. `bnkr-index token show` and `bnkr-index deal` say when a quote is not on Bankr's list. A listed quote can stop too: a stock token's issuer can pause it, and USDC can refuse an address. A claim in that currency then waits, and the other currency is claimed by itself (`token claim --token`, `--fees`). A pool quoted in plain ETH is not taken.

## With the DAC core CLI

DACs, deals and votes are DAC.cloud's, and its CLI (`dac`, from `dac-cloud-sdk`) drives them. It knows the kernel's own deal kinds and proposal types; for a module's it takes them already encoded. This CLI writes those files:

```bash
# A deal of any of the module's kinds, as the file `dac deal create` takes
# (`token` writes whichever of the two token deal kinds the token's launch calls for).
pnpm bnkr-index deal-file token|manager|index --dac <dac> ... --out deal.json
dac deal create deal.json --dac <dac>

# Any staked-agent proposal of the module, as the file `dac deal propose` takes (--raw, on every propose command).
pnpm bnkr-index epoch propose epoch.json --deal <deal> --raw proposal.json
dac deal propose <type> --input proposal.json --deal <deal>      # the command line is printed for you
dac deal vote proposal <id> true --deal <deal>
dac deal execute <id> --deal <deal>

# The DAC's veto of a deal proposal, inside the wait a handover has to observe.
dac propose challenge-deal <deal number> <deal proposal id> --dac <dac>

# The DAC's own word to a deal: cancel a plan or an epoch, publish an epoch, set the mode,
# move a role or the proxy out, release an ended deal's proxy. This CLI writes the message
# and prints the command that proposes it; it sends nothing.
pnpm bnkr-index dac-message cancel-epoch <epoch> --deal <deal>
dac propose deal-message <deal number> <kind> <data> --dac <dac>
```

`deal-file` reads what it can from the chain (the proposal factory, the index a token is quoted in, the fee share a proxy holds, an index's fee terms and components as they are now) and counts deadlines from the chain's clock. It always asks for the DAC's veto: the DAC CLI's own default leaves it off, and the module then refuses any deal whose roles are not locked. It prints the terms it wrote back in words, and refuses a flag that belongs to another way of unlocking instead of leaving it out of the file.

The DAC has to approve a deal before the deal's approval deadline, and its vote on the deal starts only when the deal is created. `deal-file` therefore reads how long this DAC's votes take (one vote for a DAC with its own token; a warm-up and a vote, after an oracle's deadline if there is one, for a DAC on an existing token) and gives the approval that long and three days more, counted from the moment the file is written. `--approve-within <days>` sets another window; one that leaves the vote no time is refused. Create the deal soon after writing its file.

Two things to know about transactions that pass through the kernel:

- **Let the wallet estimate gas.** Where a deal is closed the kernel wants five million of gas in hand for the module's close hook, and a million for each funding token where capital is returned, however little is used; an approval of an index deal needs what investing the DAC's funding and its evaluators' start take, about half a million gas for each asset of the index (measured: 5.4 million for an index of seven stocks, 7.5 million for one of twelve assets with a basket evaluator; Base takes 16.7 million in one transaction). `eth_estimateGas` finds that; a limit set from the gas a simulation used does not, and the transaction fails with `InsufficientGas`. `forge script --broadcast` does the latter: give such a call `--gas-estimate-multiplier`.
- **Voting opens the second after a proposal is created.** A vote sent in the same second fails with `VotingNotStarted`; send it again.

`bnkr-index` names the module's and the kernel's contract errors when a call is refused. The DAC CLI shows a module's as four bytes: `0x311615c9` is `ExecutionDelayNotPassed`, and `bnkr-index proposal execute <deal> <id>` says when the wait ends.

## Paying the agents for the index

A deal's evaluator decides when its agents' rewards unlock, and when the deal ends. Time alone comes in two shapes:

```bash
# Everything, evenly, over 60 days from the DAC's approval; nothing in the first 14.
pnpm bnkr-index deal-file token ... --unlock-days 60 --unlock-cliff-days 14 --close-when-done

# By the calendar: a quarter of the rewards from day 90, half from day 180, all from day 360.
# --unlock-evenly makes the share grow from point to point instead of stepping up at each.
pnpm bnkr-index deal-file manager ... --unlock-schedule 90:25,180:50,360:100 --close-after-days 400
```

`--close-when-done` has an evaluation close the deal once the schedule has run, `--close-after-days` at a later time; without either the evaluator never closes the deal and leaves that to another one. Rewards a later tranche adds unlock for the part of the schedule that no evaluation has handed out yet: have the deal evaluated before a tranche is granted, or the new rewards also unlock for the time that passed since the last evaluation.

Beside time and the core module's revenue evaluator, an index deal can pay for what the index does:

```bash
# For the index going up: from 10% above its price at the DAC's approval, everything at 50%.
pnpm bnkr-index deal-file manager ... --unlock-on price --hurdle 10 --target 50 --curve square --close-after-days 365

# For management: for how much the index beats the basket it held at the DAC's approval.
pnpm bnkr-index deal-file manager ... --unlock-on basket --hurdle 5 --target 25 --close-after-days 365

# What an evaluation would unlock at this moment.
pnpm bnkr-index evaluator <evaluator>
```

- **The price is Bankr's own.** Both read the index's NAV per share through Bankr's lens: Chainlink feeds for stocks and majors, prices Bankr's signer pushes for the rest. That is the price the index itself mints and redeems at, so an evaluator adds no oracle to it and is worth as much as it is. The index has no market price anywhere else: its Uniswap v4 pool is empty, the hook buys and sells the basket.
- **The moment is picked, on purpose.** A reading is taken when somebody asks the kernel for an evaluation, and what it unlocked stays unlocked. Until the deal's evaluation deadline only its stakers can ask; after it, any holder of the DAC's token can (`deal-file` puts that deadline at the evaluator's close, or else at the deal's length; `--evaluate-after` sets another). The curve is what keeps this in proportion: `linear` pays in proportion to the way from the hurdle to the target, `square` and `cube` keep most of the rewards for a level near the target, and `--curve-coefficients` takes a polynomial of your own.
- **A gift to the index counts.** Bankr values an index by what its vault holds of its components. Whoever sends an index its own components, or buys shares and gives them up, has raised every share's price for real, and the holders can redeem it: the module takes that for a donation to them and lets it count. Agents can make up a loss or reach a level that way, by paying the other holders the difference; for an index they hold nearly alone that is little, so pay for an index's price where the DAC and outsiders own most of it. Anything else sent to a vault counts for nothing: a token the index does not hold (USDC included, unless it is a component), or a coin Bankr has not listed, which can never become one. More in [SECURITY.md](SECURITY.md).
- **`price` pays for the market as much as for the agents.** `basket` does not: it writes down what the index's shares could be redeemed for at the start, all of them together, and compares the index with what that basket is worth at the same moment. A market that rises or falls moves both alike.
- **An evaluator reads the index, not who manages it.** A deal that has handed its index on keeps unlocking its agents' rewards with that index until the deal is closed, and if the index went to a deal that follows, two deals' agents are paid for it. Give the first deal an end that comes with the handover.
- **`basket` needs a price for every asset it started with**, including one the index has long sold. A missing price is never taken for zero, or an asset without a price for an hour would look like a gain. An asset that loses its price for good therefore stops this evaluator from unlocking more. It suits indexes of assets that keep their price feeds.
- **No fresh price, no reading.** When Bankr has no complete NAV (a stock outside its session, a signer that stopped pushing), an evaluation unlocks nothing and can be asked for again later. The start is taken inside the DAC's approval, when the kernel activates the evaluator; if the index had no complete price in that block, the first complete reading afterwards is the start, and anyone can take it (`bnkr-index evaluator <evaluator> --start`).
- **Give the deal an end.** Only the kernel closes a deal, on an evaluator's word or when every reward is converted, and the second cannot be counted on: a tranche that adds rewards on the way keeps it from ever happening. `--close-after-days` makes an evaluation after that time close the deal; one with locked roles gives the index or the proxy back only then, so `deal-file` asks for it, whichever way the rewards unlock.

## Running a rebalance

A rebalance proposal (`bnkr-index propose rebalance`) only opens a plan at Bankr. The plan waits out a notice of 48 hours and then trades by auction: Bankr's rebalancer sells one component for another, a tranche at a time, at a price that starts above its reference and falls. Nobody is appointed to run any of that. Every step is open to anyone, and until somebody takes them the index stays as it was. These commands are how a deal's agents, or anybody else, take them:

```bash
bnkr-index plan show <vault>       # where the plan stands, what is left to trade, the running tranche, the next step
bnkr-index plan poke <vault>       # record the prices of everything the plan holds and wants
bnkr-index plan activate <vault>   # once the notice is over
bnkr-index plan start <vault>      # the next tranche: the rebalancer picks the pair and the size
bnkr-index plan fill <vault>       # fill it through the flash filler; --dry says what a fill would do now
bnkr-index plan end <vault>        # when every target is within its tolerance and every exit is sold
```

- **A plan that lapses changes nothing but the holdings.** The index takes a plan's targets only when the plan is ended as done (`plan end`): every target within a tenth of itself (or 25 bps), every exit sold down to nothing. A plan lapses 14 days after its notice, and one that lapses half-traded leaves the index holding the new basket under the old targets, by which it goes on buying. Whoever starts a plan's trades should see them through.
- **Record prices first, and for everything.** A tranche starts only between tokens whose price the rebalancer recorded 30 to 90 minutes before (`NoReferenceHistory` otherwise), and it records nothing by itself before the first tranche. `plan poke` records every component and every target. An earlier plan on Bankr lapsed with two of its three exits unsold: their prices were never recorded, and each new tranche passed them over.
- **The pace is Bankr's.** An active plan trades 5% of the index at once at the most, and as much again over each 24 hours (a tranche outside the stocks' session can count double). A change of a twelfth of the basket takes two days. `plan show` says how much can trade now.
- **The price.** A tranche runs 30 minutes in the stocks' session (45 or 60 outside it). Its ask starts 1% above the reference (2% or 3% outside the session), meets it after 15% of the time, and falls to a floor of 0.75% plus the venues' fees under it (2% plus fees outside the session). What a filler gains under the reference, the index's holders give up.
- **Filling takes a contract, and no capital.** A fill hands the filler the token the index sells and wants the token it buys before the call returns. `BnkrFlashFiller` (`src/periphery`) does that for anybody who calls it: it swaps the one for the other along the route Bankr's registry priced the auction on, pays the index its ask, and splits what is left between the index and the caller as the caller says (`--index-share <percent>`; nothing by default). A fill the venues do not pay for reverts, and `plan fill` says so, and when the ask will have fallen far enough, before it sends anything. It routes over Uniswap v3 and Slipstream venues; a pair whose route crosses a Uniswap v4 venue it does not fill.
- **Outside the session the order changes.** The rebalancer starts the pairs with the best prices first. In the session that is the plan's main trade; outside it, the pairs of two tokens that are priced around the clock come first, down to a tranche of a cent, and a pair with a stock after them, priced from its pool at weekends: an hour long, 3% over the reference at its start, and counted double against the day's turnover.
- **A step's gas moves from block to block** with the prices and pools it reads, by a few percent within a minute. The commands send with 30% over the node's estimate; a limit set to the estimate itself runs out.
- **Prices have to be live.** Starting and filling need a fresh price for both tokens. In the US session stocks have one from their feeds; outside it they depend on prices Bankr's signer pushes, which a fill wants no older than 30 seconds. For an index of stocks, run a plan in the session.
- **Bankr has a filler of its own**, run by its operators, that has filled tranches others started. It is not something to count on: a tranche that nobody fills ends empty, and its pair then waits and starts smaller.

The filler is no part of the module: no deal knows it, and a DAC approves nothing to use it. It has no owner and holds nothing between calls. It is deployed on Base at `0x76D2027014b9649384D9A81D8c3c646A0759cDa4` (2026-12-12, block 69,227,081; sources on Sourcify), which is the one `plan fill` means unless `--filler` names another; anybody can deploy one with `forge script script/DeployFiller.s.sol --rpc-url base --broadcast --private-key <key>`.

## Holder rewards, step by step

```bash
# 1. Work out who held the index since the last epoch and what each is owed.
pnpm bnkr-index epoch build --rewards <rewards> --token <token>=all --uri <api>/v1/8453/<rewards>/epochs/{root} --out epoch.json

# 2. Let holders see it before the vote. An agent with stake in the deal signs for the file.
PRIVATE_KEY=... pnpm bnkr-index epoch upload epoch.json --api <api>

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

`proposal vote` shows what is voted on before it signs: the proposal's address, its type by name, its target and data, and for a proposal of the module what it would do in words (a rebalance's basket, an epoch's blocks, totals and link, who a handover goes to). It signs only at a proposal that belongs to the deal named, in a DAC that lists that deal; `--dac <address>` holds it to the DAC you mean. A vote against is `--against`; a word too many on the command line is refused, not passed over.

`epoch build` ends the epoch at the newest block that is final (about twenty minutes behind the head on Base), unless `--to-block` says otherwise: a root published for blocks that are later reorganised would describe a history that did not happen.

`claim --send` sends at most a hundred claims per transaction, as many transactions as it takes. A transaction is all or nothing, so if one would fail (a token that refuses to pay this holder, say) its claims are tried one by one: what can be paid is sent, the rest is named. `--token <address>` claims in one token only.

How an allocation is computed: for the epoch's block range, every account's balance of the index token is weighted by the seconds it was held (from the token's `Transfer` history); each token's total is split in proportion, rounding down. Time is the chain's, in whole seconds, and Base makes five blocks a second: a second counts for whoever holds the balance after its last block. So a balance that came and went inside one second weighs nothing, and one held across the end of a second weighs that whole second, however briefly it was held.

Who is not a holder:

- **By name.** The zero and dead addresses, the index itself, the deal, the rewards contract, Uniswap's PoolManager, Bankr's hook, Doppler's contracts and Bankr's Launch v4 contracts (factory, fee ledger, hook, locker).
- **Found on the chain, at the epoch's last block.** A liquidity pool of the token, of the kind that names its two tokens (`token0`, `token1`: Uniswap V2 and V3, Aerodrome and their forks): what it holds belongs to its liquidity providers, and a payout sent to it is lost to everybody. Any contract the DAC's own treasury calls the DAC's: its deals, their rewards contracts. And any contract Bankr's launch factory calls its own (`isSuite`): a launch's vesting escrow, its holder rewards distributor, the tokens it launched. Every account with at least a ten-thousandth of the epoch's weight is asked, by the build and by whoever verifies alike, so both find the same accounts. An account is asked whether it is a pool through a probe that gives every question the same gas on every node (`src/tooling/PoolProbe.sol`, run inside a call): one that spends the gas or fails to answer is no pool, and takes nothing from the next account's question. An answer the node did not give is never read as "no": the build stops.
- **Named by whoever builds the epoch** (`--exclude <address>`): a contract that pools the token some other way, such as a lending market or a vault, which no rule finds. `epoch build` will not write a file in which a contract takes a hundredth of the epoch or more, however many payees stand above it, until it is told what that contract is: `--exclude` for one that holds for others, `--pay` for a holder in its own right (a multisig, a smart wallet). Whoever verifies says the same, by name: `--accept-exclusion <address>` for each address left out beyond the rules, `--accept-payee <address>` for each contract paid a hundredth or more.

A smallest payout keeps dust out of a file: `--min-payout <token>=<amount>`. A share below it is not paid and not set aside either, so it stays in the budget for a later epoch. A file holds at most 200,000 allocations (holders times reward tokens); past that the build refuses and asks for one. `epoch verify` works the same split out from the file's own floors and says, token by token, how much of the epoch's weight each leaves unpaid in that token; above one percent it has to be accepted (`--accept-unpaid <percent>`). A holder paid a unit of one token is still unpaid in another, so a second token hides nothing. Before an epoch is published its split also has to be worked out from no more than the budget: what a smallest payout withholds stays in the budget, and is not handed to the holders above it.

The same steps pay the holders of a token under a token deal. There a balance of the DAC's wrapped main token counts as a balance of the token, so wrapping to vote costs a holder nothing. Beyond the addresses above, the token contract (a Doppler token holds its unvested allocation; a Launch v4 token's escrow is found by the rule above), the fee proxy, the DAC treasury and the wrapper are never holders.

What keeps this honest:

- **The history is checked against the token.** Before anything is computed, every balance the transfer history gives must be the one the token reports, and together they must add up to its supply, both at the block before the epoch starts and at its last block; a history with nothing from before the epoch is held to a token that had no holder then. Inside the epoch, a record whose block or time cannot be the chain's is refused, and a spread of the epoch's blocks (the first, the last and up to sixteen in all) is held to the chain's own time and transfers for that block. A history that starts too late, was cut short or places a record wrongly fails; it does not quietly pay the wrong holders. What this cannot see is records lost or moved in blocks the spread does not reach, with the same balances at both ends.
- **`epoch verify` takes nothing that decides who is paid from the file.** The rewards contract is the one behind the deal the verifier names, and the deal has to be one its DAC lists (`--dac <address>` holds it to the DAC you mean): a contract that only answers as a deal can state any rules. The token, what counts as holding it and who is left out are read from that contract, its deal and the chain, as they stood at the epoch's last block; the block range and totals are compared with what the contract recorded, and with the proposal if one is named, its link included. A file that leaves out more addresses than the rules do fails until each is accepted by name (`--accept-exclusion <address>`).
- **`epoch verify` says what it does not judge.** How long the epoch is, how much of the budget it sets aside, and whom it pays most (and whether that is a contract) are printed beside the verdict: an epoch of one second that carries the whole budget pays whoever held through that second. An epoch shorter than an hour does not verify unless a shorter one is accepted (`--min-length <seconds>`), and neither does one that ends in blocks that are not final yet. Through an RPC that does not say which blocks are final, an epoch that ended within the last hour does not verify.
- **A wrong root is contained.** It can misdirect only what its own epoch set aside, and the deal's agents or the DAC can cancel it during the challenge window.
- **A lost file is not a lost epoch.** The allocations behind a published root can be built again from the chain by anyone (`epoch rebuild`; an epoch with a smallest payout needs it named again, as `epoch build` printed it). One of the deal's agents, or the service's operator, gives the file to the API.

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

A claim transaction is all or nothing: if it would fail, because a token refuses to pay the account, ask again with `?token=` for the others. A claim the epoch on record cannot pay (a token it did not set aside, or more than it set aside) is not handed out, and a listing states the totals on record once an epoch is published.

Uploads. A file's allocations are held to its root; the rest of what it says (its link, whom it leaves out, its counts) is the word of whoever supplied it, and the listing says whose (`suppliedBy`). So a file is taken from the people who answer for the epoch, and from nobody else:

- **An agent with stake in the deal** behind the rewards contract, who signs for that very file (EIP-712: the contract, the file's root, the hash of the body, a deadline at most an hour away; `bnkr-index epoch upload` does it with `PRIVATE_KEY`). Before the vote or after. The first file for a root is kept.
- **The operator**, with `Authorization: Bearer $UPLOAD_TOKEN`: any file, and over an earlier one for the same root, to correct it.

Whoever is neither gets a 401 before a byte of the body is read; so does a browser made to send one (only reading is allowed across origins, and a body has to be `application/json`). A signer's stake is read before anything else is asked of the chain, and a signature that brings code for an account not deployed yet (ERC-6492) is not looked into. One file is checked at a time, and a body with more parts than a full file can have is refused before it is parsed. A file whose root is not published is a proposal: an agent's is taken only if it starts where the contract's next epoch starts, each agent has room for four of them, and those that can no longer be published are let go when the next one arrives. A file has to hash to its own root, count the holders of the contract's own token, state the times of its own blocks, and, once the root is on-chain for its block range, the totals on record. What is stored is a clean copy: known fields only.

The service serves a rewards contract once its operator named it (`REWARDS`) or gave it a first file. For any other address it answers from its store and makes no call to the chain, so nobody can spend its RPC quota or its storage on a contract of their own. Each file's tree is stored beside it, so a proof is read, not worked out again. It has no rate limit of its own; put one in front of it.

Environment:

| Variable | |
| --- | --- |
| `RPC_URL` | Base RPC (required; `BASE_RPC_URL` works too) |
| `DATABASE_URL` | PostgreSQL. Required when `NODE_ENV=production`, as in the container; elsewhere files stay in memory without it |
| `UPLOAD_TOKEN` | The operator's secret, at least 16 characters: it starts the service for a rewards contract and corrects a file |
| `REWARDS` | Rewards contracts, comma-separated, whose first file may come from one of the deal's staked agents instead of the operator |
| `PORT` | Port to listen on (default 8080) |
| `HOST` | Interface to listen on (default: all of them, which a container needs; `127.0.0.1` keeps it to the machine) |
| `ALLOW_MEMORY_STORE` | `1` lets the service run without a database when `NODE_ENV=production`; files are then lost on every restart |

Deploying on Railway: `railway.toml` builds `packages/backend/Dockerfile` from the repository root. Add a Postgres service, reference its `DATABASE_URL`, and set `RPC_URL`, `UPLOAD_TOKEN` and `REWARDS`.

`bnkr-index claim --api` reads the epochs from the chain first and fetches only the files of epochs that stand there, each once and up to the size of a full file, whatever else a service lists.

## Attribution

Every transaction `bnkr-index` sends ends in DAC.cloud's [Base Builder Code](https://docs.base.org/specifications/builder-codes/overview), `bc_5gl5e8w2`, and so does every transaction this tooling prepares for somebody else to send: the claims the CLI prints and the allocations API returns, the two transactions of `token commit`, a proposal printed with `--dry`. The DAC core CLI does the same for the governance transactions it sends.

The code is an ERC-8021 suffix: a few bytes after the calldata that tell Base which app a transaction came from. Contracts do not read them, so a call does exactly what it did without them, for a few hundred gas more.

An app built on `packages/core` can name itself beside DAC.cloud, or send no code at all: the functions that prepare transactions take `builderCodes` (`[yourCode, DAC_CLOUD_BUILDER_CODE]`, or `false`), and `withBuilderCodes(data, codes)` ends any calldata the same way.

## Writing your own module

This repository doubles as a worked example of a DAC.cloud module that governs an outside protocol. The patterns worth copying:

- **Typed proposals.** Agents get proposal types, never calldata: `BnkrProposalType` lists them, `_beforeCreateProposal` rejects what cannot work before anybody votes (for a rebalance it dry-runs Bankr's own checks), and `_executeModuleManagementProposal` builds each external call from the proposal's fields. Quorum and veto rules per type live in `BnkrIndexProposalFactory`.
- **`DEAL_MESSAGE` kinds.** `_onMessageDeal` gives the DAC's own voters a direct lever over a deal (`BnkrDealMessage`), and returns false for anything it does not know, so the kernel rejects it.
- **Activation that cannot leave a deal empty-handed.** `_beforeApprove` takes the roles or the proxy in the same transaction as the DAC's approval and reverts unless the deal ends up holding what its terms promise.
- **Income the kernel can see.** Money goes back to the treasury through `DealCell.transferCapital`, the path an evaluator counts as revenue (`BnkrRewardsDealBase`).
- **Controlled contracts.** Anything that holds main token on the way to somebody else is registered with `_registerRelatedContract`, so it neither votes nor counts as votable supply.
- **A factory that implements `IModuleFactory` itself** when it has to know who is asking for a deal (`BnkrIndexModuleFactory`), and a linked library when a deal outgrows the contract size limit (`BnkrIndexLib`).
- **A wait before execution, for what cannot be undone.** The kernel lets a passed proposal be executed at once, which is right for day-to-day management. `BnkrRewardsDealBase` makes the few irreversible types wait without getting in the kernel's way: the check sits in `_executeModuleManagementProposal`, so an early call reverts as a whole and the proposal stays executable; the wait runs from the proposal's `resolutionTime`, which the kernel sets in the vote that passes it; and the wait is kept to half of `executionValidityDuration`, checked when the deal is created and again in `_afterCreateProposal`, so nothing can expire while it waits.
- **Hooks that cannot hold the kernel up.** The kernel returns each funding token in a call of its own and closes a deal whatever its close hook does. A module should do the same with what it moves in a hook: `_beforeWithdrawCapital` sends the DAC's index shares home inside `try`/`catch`, keeps them counted if they cannot move, and sends them after on the next call. Giving the roles back when a deal ends is a call of its own (`reclaim`), not a close hook.
- **A caught failure that is not the sender's to cause.** The kernel activates an evaluator with all the gas the approval carries and passes over a hook that fails for a reason of its own; one that ran out of gas reverts the approval. An evaluator that catches the failures of its own calls has to do the same, or a transaction sent with too little gas makes a price look missing. `IndexPerformanceEvaluator._enoughGas` is the rule in one line: a reading that failed and left less than an eighth of the gas in hand (a call out of gas leaves its caller a 64th) reverts with `InsufficientGas`. The activation hook itself reverts when it could not take the start, so that the kernel sees it and reports it.
- **An evaluator that measures from the approval.** `TimeUnlockEvaluator` reads `IDealCell.approvedAt()` at every evaluation, so the days a deal is voted on earn nothing and an evaluator added to a live deal starts when it is created.
- **An evaluator that ends the deal itself.** The kernel closes a deal once all its rewards are converted, but it rescales what was converted when a tranche adds rewards, and an evaluator that keeps its own count never gets it back to all. Each of the module's evaluators closes the deal from a time its terms name, and a deal overrides `_beforeCreateProposal` to refuse new proposals once it is closed: the kernel lets the stakers leave then, and whoever stayed would be the quorum.
- **Terms the DAC.cloud tooling can carry.** The DAC core CLI creates a third-party deal from a selector and pre-encoded terms. `packages/core/src/deals.ts` encodes them, and a test on each side of a shared fixture (`deals.test.ts`, `DealFixture.t.sol`) fails when a struct changes on one side only.
- **One wiring for tests and scripts** (`script/common/Deployers.sol`), fork tests against the live protocol at a pinned block, end-to-end scripts that send every step as a real transaction, and one that runs the module inside the whole DAC.cloud stack (`e2e-fullstack.sh`).

## Security and status

New, unaudited code. [`SECURITY.md`](SECURITY.md) says how to report a vulnerability, what the contracts trust, who can do what, and the known limits. Bankr's and Doppler's contracts are used as deployed; their trust assumptions apply.

Not yet confirmed with a live launch: that Bankr accepts a contract as the fee recipient of a launch (its docs treat multisigs as ordinary recipients, and nothing on-chain prevents it). Launches with Bankr's "quote-only fees" option keep the creator's fee share on a different contract and are not supported.

Released under the [MIT licence](LICENSE).
