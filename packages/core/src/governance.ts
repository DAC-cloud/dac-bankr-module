import {
  decodeAbiParameters,
  encodeAbiParameters,
  encodeFunctionData,
  getAddress,
  pad,
  toFunctionSelector,
  toHex,
  zeroAddress,
  zeroHash,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { dacAbi, dealAbi, dealCellAbi, dealManagerAbi, hybridSchemaAbi, rewardsAbi } from "./abi.ts";
import { BASE_MAINNET } from "./addresses.ts";
import type { EpochFile } from "./epoch.ts";
import { isMissingFunction } from "./errors.ts";

/** A staked-agent proposal as the kernel takes it. */
export interface ProposalParams {
  typ: Hex;
  target: Address;
  i: Hex;
  data: Hex;
}

/** Proposal types of the module (BnkrProposalType in src/BnkrIndexTypes.sol). */
export const PROPOSAL = {
  PROPOSE_REBALANCE: toFunctionSelector("proposeRebalance()"),
  CANCEL_PLAN: toFunctionSelector("cancelPlan()"),
  SET_MODE: toFunctionSelector("setMode()"),
  SET_FEE_RECIPIENT: toFunctionSelector("setFeeRecipient()"),
  TRANSFER_REBALANCER: toFunctionSelector("transferRebalancer()"),
  SET_HOLDER_FEE_SHARE: toFunctionSelector("setHolderFeeShare()"),
  PUBLISH_EPOCH: toFunctionSelector("publishEpoch()"),
  CANCEL_EPOCH: toFunctionSelector("cancelEpoch()"),
  FUND_REWARDS: toFunctionSelector("fundRewards()"),
  INVEST: toFunctionSelector("invest()"),
  TRANSFER_PROXY: toFunctionSelector("transferProxy()"),
} as const;

/**
 * The types that wait a deal's `executionDelay` after the vote that passed
 * them: the ones that hand a role, or the fee proxy, to somebody else, which
 * cannot be undone. Everything else is executable as soon as it has passed.
 */
export const DELAYED_PROPOSALS: readonly Hex[] = [
  PROPOSAL.SET_FEE_RECIPIENT,
  PROPOSAL.TRANSFER_REBALANCER,
  PROPOSAL.TRANSFER_PROXY,
];

/**
 * The kernel's own proposal types for a deal's agents
 * (AbstractDealManagementProposals), by name. The module's deals take them
 * as any deal does.
 */
export const KERNEL_PROPOSAL = {
  UPDATE_VOTING_CONFIG: toFunctionSelector("updateVotingConfig()"),
  REQUEST_TRANCHE: toFunctionSelector("requestTranche()"),
  ADD_STAKE: toFunctionSelector("addStake()"),
  PERMIT_UNSTAKE: toFunctionSelector("permitUnstake()"),
  STRIKE_OUT_AGENT: toFunctionSelector("strikeOutAgent()"),
  ENABLE_VETO_RIGHT: toFunctionSelector("enableVetoRight()"),
  TOGGLE_WHITELIST: toFunctionSelector("toggleWhitelist()"),
  TOGGLE_EARLY_RETURNS: toFunctionSelector("toggleEarlyReturns()"),
  PERMIT_EVALUATOR_ADD: toFunctionSelector("permitEvaluatorAdd()"),
} as const;

/** DAC-level message kinds (BnkrDealMessage), sent with the kernel's DEAL_MESSAGE proposal. */
export const DAC_MESSAGE = {
  CANCEL_PLAN: toFunctionSelector("dacCancelPlan()"),
  SET_MODE: toFunctionSelector("dacSetMode()"),
  TRANSFER_REBALANCER: toFunctionSelector("dacTransferRebalancer()"),
  SET_FEE_RECIPIENT: toFunctionSelector("dacSetFeeRecipient()"),
  CANCEL_EPOCH: toFunctionSelector("dacCancelEpoch()"),
  TRANSFER_PROXY: toFunctionSelector("dacTransferProxy()"),
  PUBLISH_EPOCH: toFunctionSelector("dacPublishEpoch()"),
  RELEASE_PROXY: toFunctionSelector("dacReleaseProxy()"),
} as const;

const uint = (value: bigint): Hex => pad(toHex(value), { size: 32 });
const MODE_CONFIG = [
  {
    type: "tuple",
    components: [
      { name: "mode", type: "uint8" },
      { name: "rule", type: "uint8" },
      { name: "driftBps", type: "uint16" },
    ],
  },
] as const;
const TARGETS = [{ type: "tuple[]", components: [{ name: "token", type: "address" }, { name: "weightBps", type: "uint16" }] }] as const;
export const MODE_NAMES = ["off", "manual", "automatic"] as const;
export const RULE_NAMES = ["no rule", "monthly", "on drift"] as const;
const plain = (typ: Hex, target: Address = zeroAddress, i: Hex = zeroHash, data: Hex = "0x"): ProposalParams => ({
  typ,
  target,
  i,
  data,
});

export const proposals = {
  /**
   * Publish a rewards epoch from its file. The contract accepts it only for the
   * exact block range the file was worked out for.
   */
  publishEpoch(file: EpochFile): ProposalParams {
    return plain(
      PROPOSAL.PUBLISH_EPOCH,
      zeroAddress,
      zeroHash,
      encodeAbiParameters(
        [
          { type: "bytes32" },
          { type: "uint64" },
          { type: "uint64" },
          { type: "address[]" },
          { type: "uint256[]" },
          { type: "string" },
        ],
        [
          file.root,
          BigInt(file.fromBlock),
          BigInt(file.toBlock),
          file.totals.map((t) => t.token),
          file.totals.map((t) => BigInt(t.total)),
          file.uri,
        ],
      ),
    );
  },
  cancelEpoch: (epochId: bigint) => plain(PROPOSAL.CANCEL_EPOCH, zeroAddress, uint(epochId)),
  /** Move part of the deal's idle balance of `token` into the holders' budget. */
  fundRewards: (token: Address, amount: bigint) => plain(PROPOSAL.FUND_REWARDS, getAddress(token), uint(amount)),
  /** Put idle USDC of the deal into the index. */
  invest: (amount: bigint) => plain(PROPOSAL.INVEST, zeroAddress, uint(amount)),
  /** The full target basket, weights in basis points adding up to 10000. */
  rebalance(targets: { token: Address; weightBps: number }[]): ProposalParams {
    return plain(
      PROPOSAL.PROPOSE_REBALANCE,
      zeroAddress,
      zeroHash,
      encodeAbiParameters(TARGETS, [targets.map((t) => ({ token: getAddress(t.token), weightBps: t.weightBps }))]),
    );
  },
  cancelPlan: () => plain(PROPOSAL.CANCEL_PLAN),
  /** Bankr's rebalancing mode for the index: 0 off, 1 manual, 2 automatic; and for automatic, the rule (1 monthly, 2 on drift) and the drift. */
  setMode: (config: { mode: number; rule: number; driftBps: number }) =>
    plain(PROPOSAL.SET_MODE, zeroAddress, zeroHash, encodeAbiParameters(MODE_CONFIG, [config])),
  setHolderFeeShare: (bps: number) => plain(PROPOSAL.SET_HOLDER_FEE_SHARE, zeroAddress, uint(BigInt(bps))),
  setFeeRecipient: (to: Address) => plain(PROPOSAL.SET_FEE_RECIPIENT, getAddress(to)),
  transferRebalancer: (to: Address) => plain(PROPOSAL.TRANSFER_REBALANCER, getAddress(to)),
  /** Token deals: hand the fee proxy to `to`, with all it earns from here on and what nobody has claimed yet. */
  transferProxy: (to: Address) => plain(PROPOSAL.TRANSFER_PROXY, getAddress(to)),
};

/**
 * The DAC's own commands to a deal, as the kernel's DEAL_MESSAGE proposal
 * carries them: a kind, and the data that kind reads
 * (`abi.encode(dealId, kind, data)`; the DAC core CLI's
 * `dac propose deal-message <deal number> <kind> <data>`). A deal with locked
 * roles takes none that moves a role or the proxy out; an ended one takes
 * the two about reward epochs, and a token deal's `releaseProxy`.
 */
const anAddress = (to: Address): Hex => encodeAbiParameters([{ type: "address" }], [getAddress(to)]);
export const dacMessages = {
  cancelPlan: () => ({ kind: DAC_MESSAGE.CANCEL_PLAN, data: "0x" as Hex }),
  setMode: (config: { mode: number; rule: number; driftBps: number }) => ({ kind: DAC_MESSAGE.SET_MODE, data: encodeAbiParameters(MODE_CONFIG, [config]) }),
  transferRebalancer: (to: Address) => ({ kind: DAC_MESSAGE.TRANSFER_REBALANCER, data: anAddress(to) }),
  setFeeRecipient: (to: Address) => ({ kind: DAC_MESSAGE.SET_FEE_RECIPIENT, data: anAddress(to) }),
  cancelEpoch: (epochId: bigint) => ({ kind: DAC_MESSAGE.CANCEL_EPOCH, data: uint(epochId) }),
  /** The same data a PUBLISH_EPOCH proposal of the agents carries. */
  publishEpoch: (file: EpochFile) => ({ kind: DAC_MESSAGE.PUBLISH_EPOCH, data: proposals.publishEpoch(file).data }),
  transferProxy: (to: Address) => ({ kind: DAC_MESSAGE.TRANSFER_PROXY, data: anAddress(to) }),
  /**
   * For a token deal with locked roles that has ended, when the last claim
   * cannot be made: the proxy goes back without it, and what was not claimed
   * is the next owner's.
   */
  releaseProxy: () => ({ kind: DAC_MESSAGE.RELEASE_PROXY, data: "0x" as Hex }),
};

/**
 * What a proposal of the module would do, in words, from what it carries:
 * for whoever is about to vote on it. Amounts are raw, addresses as they are;
 * a link is whatever its author wrote, to be printed as plain text. Undefined
 * for a type that is not the module's. A proposal whose data does not read as
 * its type carries it says so: it could not be executed either.
 */
export function describeProposal(p: ProposalParams): string[] | undefined {
  const amount = () => BigInt(p.i);
  try {
    switch (p.typ) {
      case PROPOSAL.PROPOSE_REBALANCE: {
        const [targets] = decodeAbiParameters(TARGETS, p.data);
        return ["sets the index's target basket:", ...targets.map((t) => `  ${t.weightBps / 100}%  ${t.token}`)];
      }
      case PROPOSAL.CANCEL_PLAN:
        return ["cancels the index's running rebalance plan"];
      case PROPOSAL.SET_MODE: {
        const [config] = decodeAbiParameters(MODE_CONFIG, p.data);
        const rule = config.mode === 2 ? `, ${RULE_NAMES[config.rule] ?? `rule ${config.rule}`}${config.rule === 2 ? ` of ${config.driftBps / 100}%` : ""}` : "";
        return [`sets the index's rebalancing to ${MODE_NAMES[config.mode] ?? `mode ${config.mode}`}${rule}`];
      }
      case PROPOSAL.SET_FEE_RECIPIENT:
        return [`makes ${p.target} the recipient of the index's creator fees, for good: the deal cannot take them back`];
      case PROPOSAL.TRANSFER_REBALANCER:
        return [`offers the index's rebalancer role to ${p.target}: once accepted, the deal no longer manages the index`];
      case PROPOSAL.TRANSFER_PROXY:
        return [`hands the fee proxy to ${p.target}, with the token's income from then on and what nobody has claimed yet`];
      case PROPOSAL.SET_HOLDER_FEE_SHARE:
        return [`sets the holders' share of claimed fees to ${Number(amount()) / 100}%`];
      case PROPOSAL.CANCEL_EPOCH:
        return [`withdraws reward epoch ${amount()}: its amounts return to the budget`];
      case PROPOSAL.FUND_REWARDS:
        return [`moves ${amount()} (raw) of ${p.target} from the deal's idle balance into the holders' budget`];
      case PROPOSAL.INVEST:
        return [`puts ${amount()} (raw; USDC has six decimals) of the deal's idle USDC into the index`];
      case PROPOSAL.PUBLISH_EPOCH: {
        const epoch = decodeEpochProposal(p.data);
        return [
          `publishes a reward epoch for blocks ${epoch.fromBlock}..${epoch.toBlock}, root ${epoch.root}`,
          ...epoch.totals.map((t) => `  sets aside ${t.total} (raw) of ${t.token}`),
          `  its allocation file is said to be at ${JSON.stringify(epoch.uri)}`,
          "  whether the root pays the right holders is what `epoch verify --proposal` checks",
        ];
      }
      default:
        return undefined;
    }
  } catch {
    return ["its data does not read as a proposal of this type carries it: it could not be executed"];
  }
}

/** What a PUBLISH_EPOCH proposal, or the DAC's message of that kind, carries. */
export function decodeEpochProposal(data: Hex): {
  root: Hex;
  fromBlock: bigint;
  toBlock: bigint;
  totals: { token: Address; total: bigint }[];
  uri: string;
} {
  const [root, fromBlock, toBlock, tokens, totals, uri] = decodeAbiParameters(
    [{ type: "bytes32" }, { type: "uint64" }, { type: "uint64" }, { type: "address[]" }, { type: "uint256[]" }, { type: "string" }],
    data,
  );
  // The contract refuses an epoch whose tokens and totals do not pair up; so does this.
  if (tokens.length !== totals.length) throw new Error(`the proposal names ${tokens.length} tokens and ${totals.length} totals`);
  return { root, fromBlock, toBlock, totals: tokens.map((token, n) => ({ token: getAddress(token), total: totals[n]! })), uri };
}

/**
 * Whether a deal is listed, under its own number, in the DAC it says it
 * belongs to, and which module's factory made it. Anybody can have a deal
 * contract of this module made that names any DAC; only the DAC's own
 * DealManager says which deals are its. Whether that DAC is the one you mean
 * is for you to compare.
 *
 * `module` is the DealManager's record too, written when the deal was created
 * (undefined for a deal that is not listed, or where the record cannot be
 * read): a deal says of itself whatever its code says, the DAC's record says
 * whose code that is. `isThisModule(module)` tells whether it is this module
 * as deployed on Base.
 */
export async function dealListing(
  client: PublicClient,
  deal: Address,
): Promise<{ dac: Address; dealId: bigint; listed: boolean; module?: Address }> {
  const read = { address: deal, abi: dealAbi } as const;
  const [dac, dealId, cell] = await Promise.all([
    client.readContract({ ...read, functionName: "dac" }),
    client.readContract({ ...read, functionName: "dealId" }),
    client.readContract({ ...read, functionName: "getCell" }),
  ]);
  try {
    const manager = await client.readContract({ address: dac, abi: dacAbi, functionName: "getDealManager" });
    const [listedCell, cellsDeal] = await Promise.all([
      client.readContract({ address: manager, abi: dealManagerAbi, functionName: "deals", args: [dealId] }),
      client.readContract({ address: cell, abi: dealCellAbi, functionName: "deal" }),
    ]);
    const listed = getAddress(listedCell) === getAddress(cell) && getAddress(cellsDeal) === getAddress(deal);
    if (!listed) return { dac, dealId, listed };
    const module = await client
      .readContract({ address: manager, abi: dealManagerAbi, functionName: "dealState", args: [cell] })
      .then((state) => getAddress(state[2]))
      .catch(() => undefined);
    return { dac, dealId, listed, ...(module ? { module } : {}) };
  } catch {
    return { dac, dealId, listed: false };
  }
}

/** Whether `module` is this module's factory as deployed on Base mainnet (`BASE_MAINNET.module`). */
export function isThisModule(module: Address | undefined): boolean {
  return module !== undefined && getAddress(module) === getAddress(BASE_MAINNET.module);
}

/**
 * The longest a DAC's vote on a proposal made now can take, in seconds, and how
 * long a passed proposal then stays executable. A deal has to be approved
 * before its approval deadline, and the DAC's vote on it only starts when the
 * deal is created: a deadline no later than the vote's end cannot be met
 * unless the vote is decided early.
 *
 * A DAC with its own token votes once, for `duration`. A DAC built on an
 * existing token goes through a warm-up and a fallback vote, after an oracle's
 * deadline if it has one (the kernel's HybridGovernanceSchema._latestVotingEnd).
 * Both kinds of schema answer `getStrategyConfig`, the first with nothing for
 * the phases it does not have, so the longest of the paths is taken: right
 * for the first kind, right or a little long for the second, never short.
 */
export async function dacVoteTimes(client: PublicClient, dac: Address): Promise<{ longestVote: bigint; executionWindow: bigint }> {
  const [voting, schema] = await Promise.all([
    client.readContract({ address: dac, abi: dacAbi, functionName: "getVotingConfig" }),
    client.readContract({ address: dac, abi: dacAbi, functionName: "getGovernanceSchema" }),
  ]);
  const executionWindow = voting.executionValidityDuration;
  let strategy;
  try {
    strategy = await client.readContract({ address: schema, abi: hybridSchemaAbi, functionName: "getStrategyConfig" });
  } catch (error) {
    // A schema that knows no phases at all: one vote.
    if (!isMissingFunction(error)) throw error;
    return { longestVote: voting.duration, executionWindow };
  }
  const longest = [voting.duration, strategy.duration, strategy.fallbackWarmupDuration + strategy.fallbackDuration].reduce((a, b) => (a > b ? a : b));
  return { longestVote: (strategy.oraclePrimaryEnabled ? strategy.oraclePublishDeadline : 0n) + longest, executionWindow };
}

/** Calldata for `deal.createStakedAgentProposal(params)`. */
export function encodeCreateProposal(params: ProposalParams): Hex {
  return encodeFunctionData({ abi: dealAbi, functionName: "createStakedAgentProposal", args: [params] });
}

export interface ClaimInput {
  epochId: bigint;
  account: Address;
  token: Address;
  amount: bigint;
  proof: Hex[];
}

/** Calldata for `rewards.claim(claims)`. Anyone can send it; each claim pays its account. */
export function encodeClaim(claims: ClaimInput[]): Hex {
  return encodeFunctionData({ abi: rewardsAbi, functionName: "claim", args: [claims] });
}
