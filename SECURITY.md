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
  rebalance plan or a rewards epoch, publish a rewards epoch, or move an index's
  roles or a token's fee proxy out of a deal, with a `DEAL_MESSAGE` proposal.
  None of this needs the deal to have any agents left.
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
  `invest`, `distributeRewardPool`, a holder's rewards claim). They decide
  nothing about where money goes.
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
  an hour, or one ending in blocks that are not final, does not verify unless
  whoever verifies accepts it. Read those lines, not only the last one.
- **Who is paid as a holder.** Balances that sit in a contract for others must
  not be paid to that contract: it cannot pass a payout on. The tooling leaves
  out, by rule, the contracts the module knows by name, any liquidity pool
  that names the token as one of its two (found on the chain at the epoch's
  last block) and the DAC's own contracts. A contract that pools the token
  another way, such as a lending market or a vault, is found by no rule: the
  build refuses to pay a contract a hundredth of an epoch or more until its
  builder says what it is, and whoever verifies accepts each exclusion by
  name. Leaving such a contract out pays its depositors nothing for that
  epoch; paying them through it would take a rule for each such protocol.
- **Whose word an allocation file is.** The allocations service takes a file
  only from an agent with stake in the deal, who signs for it, or from its own
  operator, and says which. A file's allocations are held to the root; its
  other fields are its supplier's word. Check an epoch with `epoch verify`
  against the chain, not by what a service lists.

## Known limits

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
  id is treated as fees.
- **Returned capital counts as revenue for the core revenue evaluator.** A deal
  that uses it should be configured knowing that DAC funding which comes back
  through an early withdrawal is counted like income.
- **The agents' rewards unlock from the DAC's approval.** `TimeUnlockEvaluator`
  starts its clock when the kernel records the approval (or at the configured
  start, if that is later), never when the deal is proposed. Its schedule is a
  list of points, read evenly or as steps. Rewards a later tranche adds unlock
  for the part of the schedule still ahead: of rewards added halfway, the half
  that the time already passed would stand for stays locked, unless another
  evaluator unlocks it.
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
  kernel then emits `EvaluatorActivationSkipped`.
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
  evaluator for the deal.
- **Gas for the kernel's hooks.** Where a deal is closed the kernel guarantees
  its close hook five million of gas, and a million to each funding token
  where capital is returned, and reverts with `InsufficientGas` if that is not
  in hand, whatever the hook then uses. So an evaluation that closes a deal
  needs a gas limit above five million. A wallet's gas estimate accounts for
  it; a limit set from the gas a simulation used does not. An evaluator's
  activation at the approval has no fixed amount: it runs with all the gas the
  approval carries, and an approval sent with too little fails as a whole.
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
  checks this itself when a deal attaches.
- **Activation checks an index's fee terms and components, not its weights or a
  rebalance plan in flight.** The previous owner can change either before
  handing over; the DAC and the agents can cancel a plan and rebalance at once
  afterwards. A deal that is given its index back later (`takeBack`) checks
  nothing again.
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
  back.
- **Launches with Bankr's "quote-only fees" option are not supported:** the
  creator's fee share sits on a different contract there.
- **Not confirmed with a live launch:** that Bankr's launch flow accepts a
  contract as fee recipient. Nothing on-chain prevents it.
