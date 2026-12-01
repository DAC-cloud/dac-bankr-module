import { encodeAbiParameters, getAddress, parseAbiParameters, toFunctionSelector, type Address, type Hex } from "viem";
import type { ProposalParams } from "./governance.ts";

/**
 * What it takes to create one of this module's deals through the DAC.cloud
 * tooling. The DAC core CLI knows the kernel's own deal kinds; for a module's
 * it takes the terms already encoded (`dac deal create <file>`). This is where
 * they are encoded, from the structs in src/BnkrIndexTypes.sol.
 */

/** Deal kinds of the module (BnkrDealType). */
export const DEAL_KIND = {
  /** Creates a new Bankr index at deal creation, paid by a sponsor. */
  index: toFunctionSelector("createBnkrIndexDeal()"),
  /** Takes over an index that already exists. */
  manager: toFunctionSelector("createBnkrIndexManagerDeal()"),
  /** Takes over a Bankr token's creator income through a fee proxy. */
  token: toFunctionSelector("createBnkrTokenDeal()"),
  /** The same for a token Bankr launched through its own contracts (Launch v4). */
  tokenV4: toFunctionSelector("createBnkrTokenV4Deal()"),
} as const;
export type DealKind = keyof typeof DEAL_KIND;

/** The module's own evaluators (BnkrEvaluatorType). */
export const EVALUATOR_KIND = {
  /** Rewards unlock with time alone. */
  timeUnlock: toFunctionSelector("createTimeUnlockEvaluator()"),
  /** Index deals: rewards unlock as the index's price rises above where it stood at the DAC's approval. */
  indexPrice: toFunctionSelector("createIndexPriceEvaluator()"),
  /** Index deals: rewards unlock as the index beats the basket it held at the DAC's approval. */
  indexBasket: toFunctionSelector("createIndexBasketEvaluator()"),
} as const;

export interface GovernanceTerms {
  /** Seconds a proposal that hands a role or the proxy on waits after it passed. Not zero unless the roles are locked. */
  executionDelay: bigint;
  /** The deal never hands its roles, or its proxy, to anybody. */
  lockRoles: boolean;
}

export interface RewardsTerms {
  holderFeeShareBps: number;
  investToleranceBps: number;
  claimDelay: bigint;
}

export interface TokenDealConfig {
  token: Address;
  proxy: Address;
  index: Address;
  /** Least share of the pool fee the proxy must hold (1e18 = all). */
  feeShare: bigint;
  vestingRecipient: Address;
  vestingLocked: bigint;
  holderFeeShareBps: number;
  claimDelay: bigint;
  governance: GovernanceTerms;
}

/** A token deal for a Launch v4 token: its quote instead of an index. */
export interface TokenV4DealConfig {
  token: Address;
  proxy: Address;
  /** What the token's pool must be quoted in; zero takes whatever it is. */
  quote: Address;
  /** Least share of the creators' fee bucket the proxy must hold (1e18 = all). */
  feeShare: bigint;
  vestingRecipient: Address;
  vestingLocked: bigint;
  holderFeeShareBps: number;
  claimDelay: bigint;
  governance: GovernanceTerms;
}

export interface AttachConfig {
  vault: Address;
  currentRebalancer: Address;
  requireFeeRecipient: boolean;
  expectedFeeBps: number;
  expectedCreatorShareBps: number;
  expectedComponents: Address[];
  rewards: RewardsTerms;
  governance: GovernanceTerms;
}

export interface CreateConfig {
  name: string;
  symbol: string;
  components: Address[];
  weightsBps: number[];
  feeBps: number;
  holderShareBps: number;
  deadMintAmount: bigint;
  creatorBuyAmount: bigint;
  creatorBuyMinShares: bigint;
  salt: Hex;
  sponsor: Address;
  rewards: RewardsTerms;
  governance: GovernanceTerms;
}

/** One point of a time unlock's schedule. */
export interface UnlockPoint {
  /** Seconds since the clock started. */
  elapsed: bigint;
  /** Share of the deal's rewards unlocked by then, in total (1e18 = all). */
  share: bigint;
}

export interface TimeUnlockConfig {
  /** Unix time the clock starts; 0 = at once. Never before the DAC approves the deal. */
  start: bigint;
  /** Seconds after the start before anything unlocks, whatever the schedule says. */
  cliff: bigint;
  /**
   * When how much is unlocked: times grow from point to point, shares never fall.
   * One point with `linear` is the plain schedule: its share, evenly, over that
   * long. Several without it are milestones. None at all makes an evaluator that
   * unlocks nothing and only closes the deal.
   */
  schedule: UnlockPoint[];
  /** true: the share grows evenly from point to point, from nothing. false: it steps up at each point. */
  linear: boolean;
  /**
   * Seconds after the start from which an evaluation closes the deal: at the end
   * of the schedule, or later. 0 = this evaluator never closes it. The kernel
   * closes a deal by itself only when every reward has in fact been converted,
   * which a later tranche with rewards rules out: a deal that has to end, one
   * with locked roles above all, needs an evaluator that says so.
   */
  closeAfter: bigint;
}

/**
 * Terms of the two index evaluators. A level is measured against a start:
 * 1e18 = where it started, 1.5e18 = 50% up.
 */
export interface IndexPerformanceConfig {
  /** The level at which unlocking begins. */
  hurdle: bigint;
  /** The level at which everything is unlocked. */
  target: bigint;
  /**
   * The shape in between: coefficients of a polynomial, lowest power first. Its
   * argument runs from 0 at the hurdle to 1e18 at the target; its value, cut to
   * 0..1e18, is the part unlocked.
   */
  curve: bigint[];
  /** Share of the deal's rewards unlocked in total (1e18 = all). */
  rewardShare: bigint;
  /** Seconds after the DAC's approval from which an evaluation closes the deal. 0 = never. */
  closeAfter: bigint;
}

const ONE = 10n ** 18n;
/** Curves by name. A steeper one keeps the rewards for a level close to the target. */
export const CURVES = {
  /** In proportion to the way from the hurdle to the target. */
  linear: [0n, ONE],
  /** Halfway there pays a quarter. */
  square: [0n, 0n, ONE],
  /** Halfway there pays an eighth. */
  cube: [0n, 0n, 0n, ONE],
} as const satisfies Record<string, readonly bigint[]>;

const GOVERNANCE = "struct GovernanceTerms { uint64 executionDelay; bool lockRoles; }";
const REWARDS = "struct RewardsConfig { uint16 holderFeeShareBps; uint16 investToleranceBps; uint64 claimDelay; }";

const tokenDealParameters = parseAbiParameters([
  "TokenDealConfig config",
  "struct TokenDealConfig { address token; address proxy; address index; uint256 feeShare; address vestingRecipient; uint256 vestingLocked; uint16 holderFeeShareBps; uint64 claimDelay; GovernanceTerms governance; }",
  GOVERNANCE,
]);

const tokenV4DealParameters = parseAbiParameters([
  "TokenV4DealConfig config",
  "struct TokenV4DealConfig { address token; address proxy; address quote; uint256 feeShare; address vestingRecipient; uint256 vestingLocked; uint16 holderFeeShareBps; uint64 claimDelay; GovernanceTerms governance; }",
  GOVERNANCE,
]);
const attachParameters = parseAbiParameters([
  "AttachConfig config",
  "struct AttachConfig { address vault; address currentRebalancer; bool requireFeeRecipient; uint16 expectedFeeBps; uint16 expectedCreatorShareBps; address[] expectedComponents; RewardsConfig rewards; GovernanceTerms governance; }",
  REWARDS,
  GOVERNANCE,
]);
const createParameters = parseAbiParameters([
  "CreateConfig config",
  "struct CreateConfig { string name; string symbol; address[] components; uint16[] weightsBps; uint16 feeBps; uint16 holderShareBps; uint256 deadMintAmount; uint256 creatorBuyAmount; uint256 creatorBuyMinShares; bytes32 salt; address sponsor; RewardsConfig rewards; GovernanceTerms governance; }",
  REWARDS,
  GOVERNANCE,
]);
const timeUnlockParameters = parseAbiParameters([
  "TimeUnlockConfig config",
  "struct TimeUnlockConfig { uint64 start; uint64 cliff; UnlockPoint[] schedule; bool linear; uint64 closeAfter; }",
  "struct UnlockPoint { uint64 elapsed; uint256 share; }",
]);

const performanceParameters = parseAbiParameters([
  "IndexPerformanceConfig config",
  "struct IndexPerformanceConfig { uint256 hurdle; uint256 target; int256[] curve; uint256 rewardShare; uint64 closeAfter; }",
]);

/** `DealParams.evaluatorConfig` of the module's INDEX_PRICE and INDEX_BASKET evaluators. */
export function encodeIndexPerformanceConfig(config: IndexPerformanceConfig): Hex {
  if (config.hurdle <= 0n || config.target <= config.hurdle) throw new Error("the target has to be above the hurdle, and the hurdle above zero");
  if (config.curve.length === 0 || config.curve.length > 8) throw new Error("a curve has one to eight coefficients");
  const most = 10n ** 24n;
  if (config.curve.some((c) => c > most || c < -most)) throw new Error("a curve coefficient is at most a million (1e24), either way");
  if (config.rewardShare > ONE) throw new Error("a reward share is at most all of the rewards");
  return encodeAbiParameters(performanceParameters, [config]);
}

/** `DealParams.dealConfig` of a BNKR_TOKEN deal. */
export function encodeTokenDealConfig(config: TokenDealConfig): Hex {
  return encodeAbiParameters(tokenDealParameters, [config]);
}

/** `DealParams.dealConfig` of a BNKR_TOKEN_V4 deal. */
export function encodeTokenV4DealConfig(config: TokenV4DealConfig): Hex {
  return encodeAbiParameters(tokenV4DealParameters, [config]);
}

/** `DealParams.dealConfig` of a BNKR_INDEX_MANAGER deal. */
export function encodeAttachConfig(config: AttachConfig): Hex {
  return encodeAbiParameters(attachParameters, [config]);
}

/** `DealParams.dealConfig` of a BNKR_INDEX deal. */
export function encodeCreateConfig(config: CreateConfig): Hex {
  if (config.components.length !== config.weightsBps.length) throw new Error("every component needs a weight");
  return encodeAbiParameters(createParameters, [config]);
}

/** Most points a time unlock's schedule can have. */
export const MAX_UNLOCK_POINTS = 24;

/** When a time unlock's schedule has run, in seconds after its start; zero without a schedule. */
export function unlockScheduleEnd(config: TimeUnlockConfig): bigint {
  return config.schedule.at(-1)?.elapsed ?? 0n;
}

/**
 * `DealParams.evaluatorConfig` of the module's TIME_UNLOCK evaluator. Refuses
 * what the evaluator itself would refuse, when the deal is made: by then the
 * terms have been written and shown around.
 */
export function encodeTimeUnlockConfig(config: TimeUnlockConfig): Hex {
  const points = config.schedule;
  if (points.length > MAX_UNLOCK_POINTS) throw new Error(`a schedule has at most ${MAX_UNLOCK_POINTS} points`);
  if (points.length === 0 && config.closeAfter === 0n) throw new Error("a time unlock with no schedule has to close the deal: it does nothing else");
  let before: UnlockPoint | undefined;
  for (const point of points) {
    if (point.elapsed < 0n || point.share < 0n) throw new Error("a schedule has no negative time or share");
    if (before && point.elapsed <= before.elapsed) throw new Error("a schedule's points come one after another: each later than the one before");
    if (before && point.share < before.share) throw new Error("what is unlocked never falls: each point's share is at least the one before");
    before = point;
  }
  const end = unlockScheduleEnd(config);
  if (before && end === 0n) throw new Error("a schedule that ends the moment it starts is no schedule");
  if (before && before.share > ONE) throw new Error("a schedule unlocks at most all of the rewards");
  if (config.cliff < 0n || config.cliff > end) throw new Error("the cliff has to end before the schedule does");
  if (config.closeAfter !== 0n && config.closeAfter < end) throw new Error("the deal cannot be closed before the schedule has run");
  return encodeAbiParameters(timeUnlockParameters, [config]);
}

/** The kernel's terms of a deal, beside the module's own. Amounts in the tokens' smallest units, times in unix seconds. */
export interface DealTerms {
  name: string;
  description: string;
  linkHash?: string;
  /** The module's factory, and the proposal factory it works with (`dealGovernanceFactory()` on the module). */
  module: Address;
  governanceFactory: Address;
  fundingToken: Address;
  fundingAmount: bigint;
  /** Most of the DAC's main token the deal's agents can earn. */
  rewardsLimit: bigint;
  /** Share of unlocked rewards that goes to the deal itself, here to its holders' budget (1e18 = all). */
  dealRewardPoolPercent: bigint;
  approveDeadline: bigint;
  evaluationDeadline: bigint;
  dealDeadline: bigint;
  evaluator: { selector: Hex; config: Hex; module: Address };
  agentsLimit?: bigint;
  minimalStake?: bigint;
}

/**
 * The file `dac deal create <file>` takes, for a deal of this module.
 *
 * `vetoEnabled` is not a choice here. A deal that can hand its roles on is
 * refused by the module unless the DAC can veto it, and the DAC CLI's own
 * default is to leave the veto off; a deal with locked roles has nothing of
 * the kind to veto, but loses nothing by allowing it.
 */
export function dealFile(kind: DealKind, dealConfig: Hex, terms: DealTerms): Record<string, string | boolean> {
  return {
    dealKind: DEAL_KIND[kind],
    name: terms.name,
    description: terms.description,
    linkHash: terms.linkHash ?? "",
    moduleFactory: getAddress(terms.module),
    governanceFactory: getAddress(terms.governanceFactory),
    vetoEnabled: true,
    fundingToken: getAddress(terms.fundingToken),
    fundingAmount: terms.fundingAmount.toString(),
    rewardsLimit: terms.rewardsLimit.toString(),
    dealRewardPoolPercent: terms.dealRewardPoolPercent.toString(),
    approveDeadline: terms.approveDeadline.toString(),
    evaluationDeadline: terms.evaluationDeadline.toString(),
    dealDeadline: terms.dealDeadline.toString(),
    dealConfig,
    evaluatorSelector: terms.evaluator.selector,
    evaluatorConfig: terms.evaluator.config,
    evaluatorModuleFactory: getAddress(terms.evaluator.module),
    agentsLimit: (terms.agentsLimit ?? 0n).toString(),
    minimalStake: (terms.minimalStake ?? 0n).toString(),
  };
}

/**
 * A staked-agent proposal of this module as `dac deal propose <typ> --input <file>`
 * takes it: the type goes on the command line, the rest in the file. That CLI
 * reads `i` as 32 bytes of hex (its documentation says a decimal number; its
 * code, checked against a running stack, does not take one).
 */
export function rawProposalFile(params: ProposalParams): { target: Address; i: Hex; data: Hex } {
  return { target: params.target, i: params.i, data: params.data };
}
