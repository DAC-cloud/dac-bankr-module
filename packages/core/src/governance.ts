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
import { dacAbi, dealAbi, dealCellAbi, dealManagerAbi, rewardsAbi } from "./abi.ts";
import type { EpochFile } from "./epoch.ts";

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

/** DAC-level message kinds (BnkrDealMessage), sent with the kernel's DEAL_MESSAGE proposal. */
export const DAC_MESSAGE = {
  CANCEL_PLAN: toFunctionSelector("dacCancelPlan()"),
  SET_MODE: toFunctionSelector("dacSetMode()"),
  TRANSFER_REBALANCER: toFunctionSelector("dacTransferRebalancer()"),
  SET_FEE_RECIPIENT: toFunctionSelector("dacSetFeeRecipient()"),
  CANCEL_EPOCH: toFunctionSelector("dacCancelEpoch()"),
  TRANSFER_PROXY: toFunctionSelector("dacTransferProxy()"),
  PUBLISH_EPOCH: toFunctionSelector("dacPublishEpoch()"),
} as const;

const uint = (value: bigint): Hex => pad(toHex(value), { size: 32 });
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
      encodeAbiParameters(
        [{ type: "tuple[]", components: [{ name: "token", type: "address" }, { name: "weightBps", type: "uint16" }] }],
        [targets.map((t) => ({ token: getAddress(t.token), weightBps: t.weightBps }))],
      ),
    );
  },
  cancelPlan: () => plain(PROPOSAL.CANCEL_PLAN),
  setHolderFeeShare: (bps: number) => plain(PROPOSAL.SET_HOLDER_FEE_SHARE, zeroAddress, uint(BigInt(bps))),
  setFeeRecipient: (to: Address) => plain(PROPOSAL.SET_FEE_RECIPIENT, getAddress(to)),
  transferRebalancer: (to: Address) => plain(PROPOSAL.TRANSFER_REBALANCER, getAddress(to)),
  /** Token deals: hand the fee proxy, and with it all future income, to `to`. */
  transferProxy: (to: Address) => plain(PROPOSAL.TRANSFER_PROXY, getAddress(to)),
};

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
 * belongs to. Anybody can have a deal contract of this module made that names
 * any DAC; only the DAC's own DealManager says which deals are its. Whether
 * that DAC is the one you mean is for you to compare.
 */
export async function dealListing(client: PublicClient, deal: Address): Promise<{ dac: Address; dealId: bigint; listed: boolean }> {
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
    return { dac, dealId, listed: getAddress(listedCell) === getAddress(cell) && getAddress(cellsDeal) === getAddress(deal) };
  } catch {
    return { dac, dealId, listed: false };
  }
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
