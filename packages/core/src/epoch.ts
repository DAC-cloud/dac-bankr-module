import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { rewardsAbi } from "./abi.ts";
import { BASE_MAINNET, ZERO_ADDRESS } from "./addresses.ts";
import { buildTree } from "./merkle.ts";
import type { Transfer } from "./transfers.ts";
import { allocate, computeWeights, type Allocation } from "./twab.ts";

/**
 * Everything needed to check or claim one rewards epoch. Amounts are decimal
 * strings so the file is plain JSON.
 */
export interface EpochFile {
  version: 1;
  chainId: number;
  /** IndexHolderRewards contract the epoch is published to. */
  rewards: Address;
  /** The index (vault share token) whose holders are paid. */
  index: Address;
  /** Block range the epoch covers, both inclusive. */
  fromBlock: string;
  toBlock: string;
  /** Timestamps of `fromBlock` and of `toBlock + 1`: holding time is measured between them. */
  windowStart: number;
  windowEnd: number;
  /** Addresses that hold index tokens without being holders. */
  excluded: Address[];
  /** How much of each token the epoch distributes. */
  totals: { token: Address; total: string }[];
  holders: number;
  totalWeight: string;
  root: Hex;
  allocations: { account: Address; token: Address; amount: string }[];
  /** Where this file is published; goes on-chain with the root. */
  uri: string;
}

export interface BuildEpochInput {
  client: PublicClient;
  rewards: Address;
  /** Returns the index token's whole transfer history up to `toBlock`. */
  loadTransfers: (index: Address, toBlock: bigint) => Promise<Transfer[]>;
  totals: { token: Address; total: bigint }[];
  /** Last block of the epoch. Default: a few blocks behind the head. */
  toBlock?: bigint;
  /** Extra addresses to leave out, on top of the defaults. */
  exclude?: Address[];
  uri?: string;
}

/** Addresses that are never holders: burns, the index itself, its manager, Bankr's plumbing. */
export function defaultExclusions(index: Address, deal: Address, rewards: Address): Address[] {
  return [ZERO_ADDRESS, index, deal, rewards, BASE_MAINNET.poolManager, BASE_MAINNET.hook].map((a) => getAddress(a));
}

const CONFIRMATIONS = 5n;

/**
 * Builds the next epoch for a rewards contract: who held the index, for how long,
 * between the end of the previous epoch and `toBlock`, and what each is owed.
 */
export async function buildEpoch(input: BuildEpochInput): Promise<EpochFile> {
  const { client, rewards } = input;
  const read = { address: rewards, abi: rewardsAbi } as const;

  const [index, deal, fromBlock, head, chainId] = await Promise.all([
    client.readContract({ ...read, functionName: "index" }),
    client.readContract({ ...read, functionName: "deal" }),
    client.readContract({ ...read, functionName: "nextFromBlock" }),
    client.getBlockNumber(),
    client.getChainId(),
  ]);

  const toBlock = input.toBlock ?? head - CONFIRMATIONS;
  if (toBlock < fromBlock) throw new Error(`nothing to cover: next epoch starts at block ${fromBlock}`);
  if (toBlock >= head) throw new Error(`block ${toBlock} is not finished yet (head is ${head})`);

  for (const { token, total } of input.totals) {
    const budget = await client.readContract({ ...read, functionName: "budget", args: [token] });
    if (total > budget) throw new Error(`total ${total} of ${token} exceeds the budget ${budget}`);
  }

  const [startBlock, endBlock] = await Promise.all([
    client.getBlock({ blockNumber: fromBlock }),
    client.getBlock({ blockNumber: toBlock + 1n }),
  ]);
  const window = {
    fromBlock,
    toBlock,
    start: Number(startBlock.timestamp),
    end: Number(endBlock.timestamp),
  };

  const excluded = [...new Set([...defaultExclusions(index, deal, rewards), ...(input.exclude ?? []).map((a) => getAddress(a))])];
  const transfers = await input.loadTransfers(index, toBlock);
  const weights = computeWeights(transfers, window, excluded);
  const allocations = allocate(weights, input.totals);

  return {
    version: 1,
    chainId,
    rewards: getAddress(rewards),
    index: getAddress(index),
    fromBlock: fromBlock.toString(),
    toBlock: toBlock.toString(),
    windowStart: window.start,
    windowEnd: window.end,
    excluded,
    totals: input.totals.map((t) => ({ token: getAddress(t.token), total: t.total.toString() })),
    holders: weights.byAccount.size,
    totalWeight: weights.total.toString(),
    root: buildTree(allocations).root as Hex,
    allocations: allocations.map((a) => ({ account: a.account, token: a.token, amount: a.amount.toString() })),
    uri: input.uri ?? "",
  };
}

export function allocationsOf(file: EpochFile): Allocation[] {
  return file.allocations.map((a) => ({
    account: getAddress(a.account),
    token: getAddress(a.token),
    amount: BigInt(a.amount),
  }));
}

/**
 * Checks a file against itself: the allocations hash to the stated root, and no
 * token is handed out beyond its total. Throws with the reason otherwise.
 */
export function checkEpochFile(file: EpochFile): void {
  if (file.version !== 1) throw new Error(`unsupported epoch file version ${file.version}`);
  const allocations = allocationsOf(file);

  const root = buildTree(allocations).root;
  if (root.toLowerCase() !== file.root.toLowerCase()) {
    throw new Error(`allocations hash to ${root}, the file states ${file.root}`);
  }

  const sums = new Map<string, bigint>();
  for (const a of allocations) {
    if (a.amount <= 0n) throw new Error(`non-positive allocation for ${a.account}`);
    sums.set(a.token, (sums.get(a.token) ?? 0n) + a.amount);
  }
  const totals = new Map(file.totals.map((t) => [getAddress(t.token) as string, BigInt(t.total)]));
  for (const [token, sum] of sums) {
    const total = totals.get(token);
    if (total === undefined) throw new Error(`allocations in ${token}, which the epoch does not distribute`);
    if (sum > total) throw new Error(`allocations in ${token} add up to ${sum}, above the total ${total}`);
  }
}

/**
 * Recomputes an epoch from the chain and compares it with a file: same window,
 * same exclusions, same totals must give the same root.
 */
export async function recomputeEpoch(
  file: EpochFile,
  client: PublicClient,
  loadTransfers: BuildEpochInput["loadTransfers"],
): Promise<{ root: Hex; matches: boolean }> {
  const fromBlock = BigInt(file.fromBlock);
  const toBlock = BigInt(file.toBlock);
  const [startBlock, endBlock] = await Promise.all([
    client.getBlock({ blockNumber: fromBlock }),
    client.getBlock({ blockNumber: toBlock + 1n }),
  ]);

  const transfers = await loadTransfers(file.index, toBlock);
  const weights = computeWeights(
    transfers,
    { fromBlock, toBlock, start: Number(startBlock.timestamp), end: Number(endBlock.timestamp) },
    file.excluded,
  );
  const allocations = allocate(
    weights,
    file.totals.map((t) => ({ token: t.token, total: BigInt(t.total) })),
  );
  const root = buildTree(allocations).root as Hex;
  return { root, matches: root.toLowerCase() === file.root.toLowerCase() };
}
