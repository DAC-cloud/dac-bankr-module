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
- **What that quorum can do, and how fast.** Agents who reach a deal's quorum can
  execute a proposal as soon as they have voted; neither the kernel nor this
  module sets a waiting time. That includes moving an index's roles or a token's
  fee proxy to any address (`TRANSFER_REBALANCER`, `SET_FEE_RECIPIENT`,
  `TRANSFER_PROXY`). On a deal created with `vetoEnabled` the DAC can hold such a
  proposal with `CAST_VETO_DEAL`, but only if the veto is cast before the agents
  execute. A deal with a single staked agent is controlled by that agent. Decide
  who a deal's agents are, how many, and what they stake, with that in mind.
- **Anyone** can trigger the fixed-destination functions (`claim`, `claimFees`,
  `invest`, `distributeRewardPool`, a holder's rewards claim). They decide
  nothing about where money goes.
- **Reward epochs** are computed off-chain and published as Merkle roots by a
  deal's staked agents. A wrong root can misdirect only the amounts that epoch
  set aside, and only if nobody cancels it during its challenge window. Anyone
  can work an epoch out again from the chain with `bnkr-index epoch verify`,
  which reads the rules for who is a holder from the deal, not from the file.
  The challenge window is a term of the deal (`claimDelay`); with zero there is
  none, and a published epoch is final at once.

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
- **One fee proxy per token.** Once a deal owns a proxy, the deal collects for
  its own token only. Income the proxy earns from another token waits until
  governance moves the proxy on.
- **A proxy is handed to a DAC with `allow`.** A proxy given straight to a deal
  with `transferOwnership` is refused at activation; the DAC can send it back.
- **Launches with Bankr's "quote-only fees" option are not supported:** the
  creator's fee share sits on a different contract there.
- **Not confirmed with a live launch:** that Bankr's launch flow accepts a
  contract as fee recipient. Nothing on-chain prevents it.
