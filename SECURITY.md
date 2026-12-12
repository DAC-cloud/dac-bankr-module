# Security

## Status

This code has not been audited. It has unit tests, fork tests against the live
Bankr and Doppler contracts on Base (Bankr's Launch v4 contracts among them), and
end-to-end runs on a local fork.
Treat it accordingly.

## Reporting a vulnerability

Please do not open a public issue for anything that could put funds at risk.
Report it privately through this repository's **Security → Report a
vulnerability** page (GitHub private vulnerability reporting), with:

- the contract or package and the commit you looked at,
- what an attacker can do and what it costs them,
- a test or a sequence of calls that shows it, if you have one.

You will get an answer; please allow time for a fix before publishing details.

## What the contracts rely on

The module has no owner, no admin key and no upgrade path of its own. Its
contracts are bound at deployment to fixed addresses and trust them as deployed:

- **The DAC.cloud kernel.** A deal acts only on calls the kernel makes for a
  DAC's governance or for a deal's staked agents.
- **Bankr's index contracts** (factory, rebalancer, fee splitter, hook, lens)
  and **Uniswap's** Universal Router and Permit2.
- **Doppler's** pool initializer and token implementation, through which Bankr
  launched tokens until the end of November 2026.
- **Bankr's Launch v4 contracts** (launch factory, fee ledger, vesting escrow),
  through which it launches them since. Bankr's owner keys over these can
  change fees and settings for future launches; the module reads the ones a
  launch was bound to.

If one of these is upgraded or misbehaves, the deals built on it are affected.

## Who can do what

- **A DAC's main-token holders** approve a deal, and can at any time cancel a
  rebalance plan or a rewards epoch, publish a rewards epoch, set an index's
  rebalancing mode, or move an index's roles or a token's fee proxy out of a
  deal, with a `DEAL_MESSAGE` proposal. None of this needs the deal to have any
  agents left.
- **A deal's staked agents** act only through the typed proposals in
  `src/BnkrIndexTypes.sol`; the deal builds every external call itself and never
  forwards calldata. Anything that changes who controls an index or a token's
  income, or how income is shared, needs the high quorum.
- **Handing a role on waits.** Moving an index's roles or a token's fee proxy to
  another address cannot be undone at Bankr. Every deal states an
  `executionDelay` when it is created, and an agent proposal of that kind
  (`SET_FEE_RECIPIENT`, `TRANSFER_REBALANCER`, `TRANSFER_PROXY`) can be executed
  only that long after the vote. In that time the DAC can hold it with
  `CAST_VETO_DEAL`. The kernel gives the DAC that veto only in a deal created
  with `vetoEnabled`, so the module refuses to create a deal without it unless
  the deal's roles are locked. The delay is never zero, but the module sets no
  minimum length: it is a term the DAC approves with the deal, and a short one
  leaves little time to react. It can be at most half of the time the DAC's
  deals have to execute a passed proposal: twelve hours under the kernel's
  default of a day.
- **A proposal can be challenged once.** Any holder who could make a DAC
  proposal, with a tenth of a percent of the votes at the least, can open the
  challenge from the moment the proposal exists, before the agents have voted. That challenge is the DAC's vote
  on the proposal: approved, it stops the proposal for good, whatever the
  agents vote afterwards; let run out, it does not come again, and nothing but
  the wait is left. So vote on a challenge when it is opened, whoever opened
  it and however early. One opened after the agents' vote has to be opened
  inside the wait, and then holds the proposal for as long as the DAC votes.
- **A veto holds from the DAC's vote.** The deal asks the challenge itself
  how the DAC voted, and refuses a proposal the DAC voted to stop (`Vetoed`),
  whether or not anybody went on to execute the veto. The kernel alone
  counts a veto only once it is executed, and lets one that nobody executed
  inside the DAC's execution window (a day by default) lapse: the handover
  would then have gone through against the DAC's vote.
- **A handover's wait runs from the agents' vote, wherever the index is.** A
  deal that has handed its index on still takes and passes handover
  proposals. They fail at Bankr while the index is elsewhere and stay
  executable for the deal's execution window; if the index comes back inside
  it (`takeBack`), such a proposal can be executed at once, the wait being
  over. Challenge a handover when it is proposed, also while the deal does
  not hold its index.
- **Everything else the agents pass is executable at once**, as the kernel has
  it: rebalances, the mode, the holders' share, reward epochs and funding. On
  those the DAC's veto holds only if it is cast before the agents execute. Most
  of it can be put right afterwards: the DAC can cancel a rebalance plan or a
  rewards epoch by message, and a wrong epoch is contained by its challenge
  window. One thing cannot: `FUND_REWARDS` moves the deal's idle balance,
  later funding tranches included, into the holders' budget for good. It can
  only ever reach the holders, but it does not come back.
- **What "the agents" means.** A module proposal passes on the deal's quorum of
  yes-votes; votes against do not block it. With a low quorum that can be a
  minority of the stake, and a deal with a single staked agent is managed by
  that agent.
- **Either side can cancel the other's epoch.** The agents' quorum can cancel
  every epoch inside its challenge window, the DAC's own included: an epoch
  the DAC publishes by message is an epoch like any other. The DAC can cancel
  the agents' the same way, by message. No veto holds a cancellation up, since
  it has to be faster than the claim it stops; and a cancellation the agents
  passed ahead of time works on whatever epoch gets that number while the
  proposal can still be executed, whoever executes it. This is deliberate. The
  agents are the ones whose stake is at risk, so the DAC has no lane here that
  they cannot contest. Where the two clash nobody is paid until they agree,
  and the budget stays in the rewards contract meanwhile.
- **The agents' say ends when the deal ends.** The kernel lets every staker
  leave a closed deal with its stake, so whoever stayed, with whatever stake,
  would be the whole quorum of a deal that may still hold an index and the
  holders' budget. A deal of this module that the kernel has closed takes no
  new proposal of any kind. Proposals made before keep the electorate they
  were made with and can still be executed. From there the DAC runs the deal
  by message, or appoints a liquidator for it (the kernel's `RECOVER_DEAL`),
  whose proposals the deal takes again. The kernel appoints one only once
  every staker has left: while somebody stays staked, the DAC's messages are
  the only lever.
- **Whether roles can leave a deal at all is a term too.** Without `lockRoles`,
  the agents (after the wait) and the DAC can hand them on. With `lockRoles`
  nobody can: the deal keeps them until the kernel closes it, and then anyone
  can send them back where they came from: the rebalancer role to whoever
  handed the index over, the fee-recipient role to whoever held that one
  (Bankr keeps the two apart), a fee proxy to its previous owner. The kernel
  closes a deal through its evaluation; a deal that is never closed keeps its
  roles, so one with locked roles needs an evaluator that closes it (below).
- **Anyone** can trigger the fixed-destination functions (`claim`, `claimFees`,
  `claimToken`, `invest`, `distributeRewardPool`, `reclaim` and `takeBack`
  when their time has come, a holder's rewards claim). They decide nothing
  about where money goes.
- **Reward epochs** are computed off-chain and published as Merkle roots by a
  deal's staked agents. A wrong root can misdirect only the amounts that epoch
  set aside, and only if nobody cancels it during its challenge window. An
  epoch may set aside the whole unallocated budget, in up to sixteen tokens, so
  "only" can be all there is at that moment; earlier epochs' unclaimed amounts
  are out of its reach. Anyone can work an epoch out again from the chain with
  `bnkr-index epoch verify --deal <deal>`, which reads the rules for who is a
  holder from that deal and from the chain, not from the file. The challenge
  window is a term of the deal (`claimDelay`); with zero there is none and a
  published epoch is final at once, and one shorter than a DAC vote leaves the
  cancelling to the deal's own agents.
- **What `epoch verify` judges, and what it shows.** VERIFIED means the file
  pays the right holders for its block range and totals. Which range and
  which totals is the agents' choice, and the contract takes any: an epoch of
  one second that carries the whole budget pays whoever held through that
  second. The verdict is therefore given with the epoch's length, the share of
  the budget it sets aside and its largest payees, and an epoch shorter than
  an hour does not verify unless whoever verifies accepts it, and one ending
  in blocks that are not final does not verify at all. The verdict is for the
  deal it names, which has to be one its DAC lists: a contract that only
  answers as a deal can state any rules. A smallest payout is judged token by
  token, and has to be accepted where it leaves more than a hundredth of the
  epoch's weight unpaid in a token. Read those lines, not only the last one.
- **Who is paid as a holder.** Balances that sit in a contract for others must
  not be paid to that contract: it cannot pass a payout on. The tooling leaves
  out, by rule, the contracts the module knows by name, any liquidity pool
  that names the token as one of its two (found on the chain at the epoch's
  last block) and the DAC's own contracts. A contract that pools the token
  another way, such as a lending market or a vault, is found by no rule: the
  build refuses to pay a contract a hundredth of an epoch or more until its
  builder says what it is, and whoever verifies accepts each exclusion, and
  each contract that is paid that much, by name. Leaving such a contract out
  pays its depositors nothing for that epoch; paying them through it would
  take a rule for each such protocol. Which accounts are pools is asked
  through a probe that is run inside a call (`src/tooling/PoolProbe.sol`),
  with a gas allowance for each account: an account that spends it, or
  answers with megabytes, is no pool and takes nothing from the next one's
  question, so nobody can have a pool paid, or an epoch made unbuildable, by
  holding a little of the token in a contract. An answer the node did not
  give is never taken for "no".
- **Whose word an allocation file is.** The allocations service takes a file
  only from an agent with stake in the deal, who signs for it, or from its own
  operator, and says which. A file's allocations are held to the root; its
  other fields are its supplier's word. Check an epoch with `epoch verify`
  against the chain, not by what a service lists.

## Known limits

- **The flash filler is outside the module, and unaudited like it.** `BnkrFlashFiller` holds no role and no
  funds, and no deal calls it. It trades on the venues Bankr's registry names for a pair, so it is as good as
  that registry; a fill that does not pay the index its ask reverts in the index's own vault, whatever the
  filler does. What a caller can lose to it is the gas of a fill, and a share of the surplus it asked for and
  did not bound (`minKept`). Tokens sent to it by mistake stay there.
- **A rebalance is run by whoever runs it.** A plan's steps at Bankr are open to anyone and owed by nobody. A
  filler takes the difference between a tranche's ask and the market, at the holders' cost, down to the floor
  Bankr sets; a plan nobody runs to its end lapses and leaves the index its old targets over whatever was
  traded.
- **The tooling trusts its RPC.** `bnkr-index` and the library read the chain
  through the RPC they are given, and sign for what it shows them: a hostile
  one decides what a vote is cast on and who an epoch pays. Use one you trust,
  and a second one to verify an epoch somebody else built.
- **A token's fees are worth what its quote is worth.** A Launch v4 token pays
  its fees in the currency its pool is quoted in. Bankr lists a few; a
  launchpad may take one Bankr does not list, and every launchpad registered
  when this was written does: such a quote is any contract its launcher
  chose. It may be worthless, and it decides itself who can move it. The
  deal and the proxy call it inside `claim`. A deal that names its quote is
  held to it; one that takes any (`quote` zero) takes this too, and the DAC
  votes on whatever it is: `bnkr-index token show` and `deal` say when a
  quote is not on Bankr's list. A listed quote can stop as well: a stock
  token can be paused by its issuer and refuse an address, and so can USDC.
  A claim in that currency then fails and can be made later; the other
  currency is claimed by itself (`claimToken`, `claimFees`). A pool quoted
  in plain ETH is not taken.
- **A Launch v4 extension's fees do not reach a proxy.** A launch can bind a
  hook extension, which adds a fee of its own to each trade and can refuse
  buys. Its payee, left unnamed, is the first fee recipient, and the payee's
  part is credited as claims at Uniswap's PoolManager (ERC-6909). A fee
  proxy cannot redeem those: launched to a proxy without a payee named,
  that part is lost to everybody.
- **A sponsor authorizes an amount, not terms.** Whoever pays for an index a
  deal creates names a DAC, a proposer and an amount on the module factory.
  The proposer decides everything else: the index's terms, how the amount is
  split between the dead mint (which nobody gets back) and the seed, and
  whether it goes into one deal or several.
- **An evaluator's terms are the DAC's to read.** `deal-file` writes terms
  that make sense. Encoded by hand, an index evaluator accepts ones that
  never unlock anything (a share of zero, a curve that is zero over its
  range), ones that unlock everything at the first evaluation (a constant
  curve, a target at or below the start), and any closing time: one second
  closes the deal at the first evaluation, and with locked roles the index
  goes straight back. `bnkr-index evaluator <evaluator>` shows what a deal's
  evaluator would do.

- **The allowance route is revocable.** For a token launched to somebody's own
  account, the fee rights move to the proxy for good, but the vested tokens
  reach the DAC only while that account keeps its allowance in place and does
  not move released tokens away first. Whatever it does, the deal's fees keep
  flowing; only the vested tokens can stop.
- **A Launch v4 token's vesting comes by allowance only once released.** For
  a token launched to somebody's own account through Launch v4, Bankr's escrow
  lets only that account release its vest. The proxy passes on what was
  released and is still covered by the allowance: the account decides when,
  and whether, the vested tokens reach the DAC. Launching to a proxy avoids it.
- **A takeover-eligible launch is refused, as Bankr reports it.** A Launch v4
  launch can allow a community takeover, by which Bankr's takeover authority
  moves the creators' fees elsewhere. The v4 token deal reads the ledger's
  `ctoEligible` for the token's creators' bucket when it is proposed and when it
  is approved, and refuses the token if it is set. The ledger sets it when the
  launch is made and has no function that changes it; the deal trusts that.
- **The Doppler token deal checks the pool, not the launch.** It requires a locked
  Doppler pool quoted in a Bankr index, and one vesting schedule (id 0), as
  Bankr's launches have. A token launched some other way can be configured so
  that its pool leaves the locked state later; Doppler then stops paying fees.
  The proxy still passes vested tokens on. An allocation under another schedule
  id is treated as fees. Whoever controls such a token at Doppler's Airlock
  can also re-link the pool's hook while the pool stays locked, and the hook
  sets the pool's fee (nought to ten percent): the income can shrink while
  the deal's check still passes.
- **Returned capital counts as revenue for the core revenue evaluator.** A deal
  that uses it should be configured knowing that DAC funding which comes back
  through an early withdrawal is counted like income.
- **The agents' rewards unlock from the DAC's approval.** `TimeUnlockEvaluator`
  starts its clock when the kernel records the approval (or at the configured
  start, if that is later), never when the deal is proposed. A configured
  start that has already passed counts from the moment the evaluator is made:
  one added to a running deal is never due for time before it existed. Its
  schedule is a list of points, read evenly or as steps. The evaluator hands
  out what is due and not handed out yet, as a share of the rewards there are
  at that moment. So rewards a later tranche adds unlock for the part of the
  schedule still ahead only if the deal was evaluated up to the tranche: of
  rewards added halfway, the half the time already passed stands for then
  stays locked, unless another evaluator unlocks it. Added before an
  evaluation that was due, they unlock for the time since the last one too.
  Have the deal evaluated before a tranche is approved.
- **A deal ends when an evaluator says so.** The kernel closes a deal on an
  evaluator's word, or once every reward has in fact been converted. The second
  cannot be counted on: a share below all of the rewards never gets there, and
  neither does a deal that was granted a tranche with more rewards on the way.
  All three of the module's evaluators close the deal from a time their terms
  name (`closeAfter`), and never if they name none; a time unlock with no
  schedule does nothing else, and can be added to a running deal to end it.
  Until a deal's evaluation deadline only its own stakers can ask for an
  evaluation, so an end an evaluator names waits for one of them until then.
  `deal-file` puts that deadline at the evaluator's close by default, and
  refuses to write a deal with locked roles whose evaluator never closes it.
  Of an evaluator from another module (`--evaluator`) it cannot tell: it
  writes the file and says that nothing here checked the deal has an end.
- **The index evaluators read at a moment somebody picks.** `IndexPriceEvaluator`
  and `IndexBasketEvaluator` measure the index when an evaluation is asked for,
  and keep what a good moment unlocked. The deal's stakers choose that moment
  until the evaluation deadline, any holder of the DAC's token after it. A
  brief high therefore counts in full: the curve between hurdle and target, and
  the rewards limit, are what the DAC sets against that when it approves the
  deal. Their prices are Bankr's (Chainlink feeds, and prices pushed by Bankr's
  signer for assets without one): whoever can move those, or the thin market a
  pushed price is taken from, can move a reading. The start they measure from
  is taken inside the DAC's approval, when the kernel calls each evaluator's
  activation hook. Only if the index has no complete price in that block is
  the start the first complete reading afterwards, which anyone can take; the
  kernel then emits `EvaluatorActivationSkipped`. A reading from inside a
  trade of the index is no reading: Bankr settles a trade within one Uniswap
  unlock, the vault's books are half-written meanwhile, and both the DAC's
  approval of an index deal and an evaluator's reading are refused there
  (`IndexUnsettled`). Otherwise an approval wrapped in a trade left the start
  open for its sender to take later.
- **An index evaluator reads the index, not who manages it.** It measures the
  index the deal was approved for until the deal is closed. A deal that has
  handed its index on keeps unlocking its agents' rewards with it, and if the
  index went to a deal that follows, two deals' agents are paid for the same
  index. End the first deal with the handover (an evaluator that closes it).
- **A manager deal inherits the index's running plan.** The terms the DAC votes
  on fix the index's components, fee and roles, not its rebalancing plan. A
  plan the previous rebalancer proposed (with Bankr's 48-hour notice and its
  loss budget) goes on after the handover, in the deal's name, until the deal's
  agents or the DAC cancel it; neither has to wait to do so. `bnkr-index index`
  shows a running plan; look before approving.
- **A gift to an index counts as its value.** Bankr values an index by what its
  vault holds of its components, however that got there. Whoever sends an index
  its own components, or buys shares and gives them up (`redeem` with every
  asset forfeited), has raised the price of every share for real: the gift is
  the holders' from that moment, each share's part of it, to redeem when they
  like. The module takes this for what it is, a donation to the holders, and
  lets it count for the index evaluators. Agents can make up a loss that way,
  or reach a level their rewards unlock at, by paying the holders the
  difference. What follows from it:
  - *What unlocking costs is what the other holders get.* A giver gets back
    its own shares' part of the gift. For an index its agents hold nearly
    alone, unlocking everything costs little more than a trading fee. Pay for
    an index's price where the DAC and outside holders own most of it, and set
    the rewards limit with that in mind.
  - *The gift that unlocks every reward also ends the deal:* the kernel closes
    a deal the moment all its rewards are converted. A deal with locked roles
    then gives its index back, before the end its terms name.
  - *Only what a holder could take out counts.* A token the index does not
    hold as a component is no part of its value and is not paid out when a
    share is redeemed. That goes for USDC too: sent straight to an index that
    does not hold USDC, it counts for nothing. To give an index USDC, buy the
    index with it and give the shares up; or make USDC a component first,
    which a rebalance can (Bankr lists it), and from then on what the vault
    holds of it counts dollar for dollar and can be rebalanced into anything
    else.
  - *A made-up price counts for nothing.* A coin Bankr has not listed has no
    price at Bankr, counts for nothing in a vault, and can never become a
    component: listing is Bankr's own timelocked governance, and Bankr refuses
    a rebalance into anything else. What it lists it prices itself, from a
    Chainlink feed or its signer's quotes, never from a pool's spot price; and
    while any component lacks a fresh price, the evaluators unlock nothing.
  - *Bankr applies no discount for liquidity.* A thinly traded component
    counts at Bankr's price for all the vault holds of it. Which assets an
    index may hold is part of what the DAC judges: the terms fix them at the
    handover, and the agents can rebalance into anything Bankr lists after.
- **A starting basket has to stay priced.** `IndexBasketEvaluator` unlocks
  nothing while any asset of the basket it started from has no fresh price,
  and for good if one loses its price for good. The DAC's way out is another
  evaluator for the deal. The basket it writes down is what all of the
  index's redeemable shares stood for at the start, so an index of very few
  shares, or of assets with few decimals, starts as well as any other.
- **Gas for the kernel's hooks.** Where a deal is closed the kernel guarantees
  its close hook five million of gas, and a million to each funding token
  where capital is returned, and reverts with `InsufficientGas` if that is not
  in hand, whatever the hook then uses. So an evaluation that closes a deal
  needs a gas limit above five million. A wallet's gas estimate accounts for
  it; a limit set from the gas a simulation used does not. An evaluator's
  activation at the approval has no fixed amount: it runs with all the gas the
  approval carries, and an approval sent with too little fails as a whole.
  Approving an index deal with funding costs about half a million gas for
  each asset of the index (it invests through Bankr's hook, asset by asset,
  and the evaluators take their start): 7.5 million for an index of twelve,
  as measured on a fork. Base takes 16.7 million in one transaction; estimate
  the approval of a large index before its vote ends.
- **Too little gas is never read as a missing price.** Whoever sends a
  transaction chooses its gas, and the index evaluators catch the failures of
  the price reads they make, as Bankr's lens catches some of its own. A read
  that failed and left almost no gas behind reverts the transaction with
  `InsufficientGas` instead of counting as "no price": nobody can leave a
  start open, or close a deal without its last reading, by sending less gas.
- **The return of the DAC's index shares is kept apart from its funding.** When
  capital is withdrawn the shares go back in kind. If they cannot move at that
  moment, the funding tokens still return, the shares stay counted, and the
  next withdrawal sends them after. An index deal refuses a tranche in the
  index's own token: as a funding token of the deal it would be swept by a
  capital return, and a sponsor's unclaimed seed shares with it.
- **A deal is only as good as its DAC.** The kernel keeps no list of DACs, so
  the module cannot tell a real one from a contract that calls itself one, and
  anybody can have a deal contract of this module made for the latter. Before
  handing an index to a deal, check which DAC it belongs to and that this DAC
  lists it: `bnkr-index deal <deal> --dac <the DAC you mean>`. A fee proxy
  checks this itself when a deal attaches. The same command says which
  module's factory made the deal, by the DAC's own record of it: a deal made
  by another factory than this module's (on Base,
  `0xeac9B53B63B6fdaCDAbd76bD378f958F5c405DE3`) runs that factory's code,
  whatever it answers when asked, and a DAC can only have such a deal if it
  approved that other module.
- **Activation checks an index's fee terms and components, not its weights or a
  rebalance plan in flight.** The previous owner can change either before
  handing over; the DAC and the agents can cancel a plan and rebalance at once
  afterwards. A deal that is given its index back later (`takeBack`) checks
  nothing again. A manager deal is written for an index that exists, under
  the rebalancer its terms name: for an address where an index is yet to be
  made, whoever proposed the deal could have made a different one there.
- **Fees a deal that never ran passes back arrive unsplit.** If the DAC makes
  a deal that follows the index's fee recipient and that deal is never
  approved, `reclaim` sends what accrued to it back with the fee role. Where
  that is an earlier deal, the money arrives as plain balance: its
  `claimFees` does not see it, its agents can move it into the holders'
  budget (`FUND_REWARDS`) or invest the USDC, and without agents the WETH
  part stays where it is.
- **An index deal counts the index itself, not a wrapped form of it.** In a
  DAC whose main token wraps the very index a deal manages, holders who wrap
  to vote earn nothing for that time, and the wrapper has to be left out of
  each epoch by name. Only a token deal counts the wrapped main token as the
  token.
- **Handing an index back is an offer.** A deal with locked roles that has ended
  offers the rebalancer role to whoever handed the index over, as Bankr
  requires. If that party never accepts, the ended deal stays the index's
  rebalancer and nobody manages it; the lock means it cannot go to anybody else.
  Where that party is an earlier deal of this module, one the DAC moved the
  index on from, anyone can have it accept (`takeBack`): an active deal takes
  back the index it was approved for when its rebalancer offers it, and the
  DAC directs the index through that deal again. A fee proxy that came from an
  earlier deal goes back to it still taken over, so that deal collects and
  splits its income as before.
- **The fee role goes back to whoever the deal saw holding it.** Bankr moves an
  index's fee-recipient role in one step, so a deal cannot tell who gave it the
  role once it holds it. It notes the holder when the deal is made, when it
  activates, and whenever anybody calls `noteFeeRecipient` while the deal is
  not the recipient. A holder that takes the role over in between has to have
  it noted before passing it to the deal, or the role goes back to the holder
  before. Should Bankr refuse the noted party as a recipient by then, the role
  goes with the index instead.
- **What stays set aside for good.** Rounding dust, allocations nobody claims,
  any part of an epoch's total that no leaf accounts for, and what a token
  refuses to pay a holder (a blacklist) stay in the rewards contract: nothing
  takes money back out of it except claims.
- **One fee proxy per token.** Once a deal owns a proxy, the deal collects for
  its own token only. Income the proxy earns from another token waits until
  governance moves the proxy on.
- **A proxy is handed to a DAC with `allow`.** A proxy given straight to a deal
  with `transferOwnership` is refused at activation. Whoever handed it over can
  take it back (`reclaim`), and after the approval deadline anyone can send it
  back. A proxy's `attached` says that a contract its owner named has attached
  it, not that a DAC approved anything: judge a deal by the DAC that lists it
  (`bnkr-index deal <deal> --dac <dac>`), never by its proxy.
- **A token deal's last claim comes before its proxy goes back.** When a token
  deal with locked roles has ended, `reclaim` passes on everything the token
  earned and only then returns the proxy: otherwise whoever sent it could
  see to it that the last fees were passed over and became the next owner's.
  If a currency cannot be claimed at all (a quote that refuses the deal or
  the rewards contract for good), the DAC returns the proxy by message
  (`RELEASE_PROXY`), and what was not claimed is the next owner's.
- **Launches with Bankr's "quote-only fees" option are not supported:** the
  creator's fee share sits on a different contract there.
- **Not confirmed with a live launch:** that Bankr's launch flow accepts a
  contract as fee recipient. Nothing on-chain prevents it.
