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
} as const;
export type DealKind = keyof typeof DEAL_KIND;

/** The module's own evaluator (BnkrEvaluatorType): rewards unlock with time alone. */
export const EVALUATOR_KIND = { timeUnlock: toFunctionSelector("createTimeUnlockEvaluator()") } as const;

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

export interface TimeUnlockConfig {
  /** Unix time the clock starts; 0 = at once. Never before the DAC approves the deal. */
  start: bigint;
  cliff: bigint;
  duration: bigint;
  /** Share of the deal's rewards unlocked in total (1e18 = all). */
  rewardShare: bigint;
  closeWhenDone: boolean;
}

const GOVERNANCE = "struct GovernanceTerms { uint64 executionDelay; bool lockRoles; }";
const REWARDS = "struct RewardsConfig { uint16 holderFeeShareBps; uint16 investToleranceBps; uint64 claimDelay; }";

const tokenDealParameters = parseAbiParameters([
  "TokenDealConfig config",
  "struct TokenDealConfig { address token; address proxy; address index; uint256 feeShare; address vestingRecipient; uint256 vestingLocked; uint16 holderFeeShareBps; uint64 claimDelay; GovernanceTerms governance; }",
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
  "struct TimeUnlockConfig { uint64 start; uint64 cliff; uint64 duration; uint256 rewardShare; bool closeWhenDone; }",
]);

/** `DealParams.dealConfig` of a BNKR_TOKEN deal. */
export function encodeTokenDealConfig(config: TokenDealConfig): Hex {
  return encodeAbiParameters(tokenDealParameters, [config]);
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

/** `DealParams.evaluatorConfig` of the module's TIME_UNLOCK evaluator. */
export function encodeTimeUnlockConfig(config: TimeUnlockConfig): Hex {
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
