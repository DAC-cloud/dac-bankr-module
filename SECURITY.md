# Security

## Status

This code has not been audited. It has unit tests, fork tests against the live
Bankr and Doppler contracts on Base, and two end-to-end runs on a local fork.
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
  launches tokens.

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
  leaves little time to react. A veto has to be opened inside the wait; once
  opened it holds the proposal for as long as the DAC votes on it.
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
  that agent. The same quorum can cancel every epoch others publish; the DAC
  can then publish one itself, by message.
- **Whether roles can leave a deal at all is a term too.** Without `lockRoles`,
  the agents (after the wait) and the DAC can hand them on. With `lockRoles`
  nobody can: the deal keeps them until the kernel closes it, and then anyone
  can send them back where they came from. The kernel closes a deal through its
  evaluation; a deal that is never closed keeps its roles.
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
  holder from that deal, not from the file. The challenge window is a term of
  the deal (`claimDelay`); with zero there is none and a published epoch is
  final at once, and one shorter than a DAC vote leaves the cancelling to the
  deal's own agents.

## Known limits

- **The allowance route is revocable.** For a token launched to somebody's own
  account, the fee rights move to the proxy for good, but the vested tokens
  reach the DAC only while that account keeps its allowance in place and does
  not move released tokens away first. Whatever it does, the deal's fees keep
  flowing; only the vested tokens can stop.
- **The token deal checks the pool, not the launch.** It requires a locked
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
  start, if that is later), never when the deal is proposed.
- **The index evaluators read at a moment somebody picks.** `IndexPriceEvaluator`
  and `IndexBasketEvaluator` measure the index when an evaluation is asked for,
  and keep what a good moment unlocked. The deal's stakers choose that moment
  until the evaluation deadline, any holder of the DAC's token after it. A
  brief high therefore counts in full: the curve between hurdle and target, and
  the rewards limit, are what the DAC sets against that when it approves the
  deal. Their prices are Bankr's (Chainlink feeds, and prices pushed by Bankr's
  signer for assets without one): whoever can move those, or the thin market a
  pushed price is taken from, can move a reading. Tokens sent straight to an
  index do not: Bankr counts only what its own operations brought in.
- **A starting basket has to stay priced.** `IndexBasketEvaluator` unlocks
  nothing while any asset of the basket it started from has no fresh price,
  and for good if one loses its price for good. The DAC's way out is another
  evaluator for the deal.
- **A deal with an index evaluator ends when it says so.** Without
  `closeAfter`, and short of every reward being converted, nothing closes such
  a deal, and a deal that is never closed keeps its roles, locked ones included.
- **Gas for the kernel's hooks.** Where a deal is approved, closed or has its
  capital returned, the kernel guarantees each module hook a million of gas and
  reverts with `InsufficientGas` if it is not in hand. A wallet's gas estimate
  accounts for it; a limit set from the gas a simulation used does not.
- **The return of the DAC's index shares is kept apart from its funding.** When
  capital is withdrawn the shares go back in kind. If they cannot move at that
  moment, the funding tokens still return, the shares stay counted, and the
  next withdrawal sends them after.
- **A deal is only as good as its DAC.** The kernel keeps no list of DACs, so
  the module cannot tell a real one from a contract that calls itself one, and
  anybody can have a deal contract of this module made for the latter. Before
  handing an index to a deal, check which DAC it belongs to and that this DAC
  lists it: `bnkr-index deal <deal> --dac <the DAC you mean>`. A fee proxy
  checks this itself when a deal attaches.
- **Activation checks an index's fee terms and components, not its weights or a
  rebalance plan in flight.** The previous owner can change either before
  handing over; the DAC and the agents can cancel a plan and rebalance at once
  afterwards.
- **Handing an index back is an offer.** A deal with locked roles that has ended
  offers the rebalancer role to whoever handed the index over, as Bankr
  requires. If that party never accepts, the ended deal stays the index's
  rebalancer and nobody manages it; the lock means it cannot go to anybody else.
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
