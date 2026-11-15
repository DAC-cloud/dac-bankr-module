import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { rewardsAbi } from "./abi.ts";
import { readEpochs, readEpochTotals, type OnChainEpoch } from "./claims.ts";
import { holderScope, loadHoldings, type BuildEpochInput, type EpochFile } from "./epoch.ts";
import { buildTree } from "./merkle.ts";
import { allocate, computeWeights } from "./twab.ts";

export interface EpochVerification {
  /** The root worked out from the chain. */
  root: Hex;
  rootMatches: boolean;
  /** Addresses the file leaves out beyond those the deal's own rules leave out. */
  extraExclusions: Address[];
  /** Where the file disagrees with the chain, in words. Empty when it does not. */
  problems: string[];
  /** The on-chain epochs that carry the file's root, cancelled ones included. */
  published: OnChainEpoch[];
  /** True when the root matches and there are no problems. */
  matches: boolean;
}

/**
 * Works an epoch out again from the chain and compares it with a file.
 *
 * Nothing that decides who is paid is taken from the file. The token, the
 * deal, what counts as holding the token and who is left out are read from the
 * rewards contract and the deal behind it; the block range and the totals are
 * compared with what the contract recorded, or, before publication, with where
 * its next epoch has to start. A file that leaves out more addresses than the
 * deal's rules do fails unless each of them is accepted by name.
 */
export async function recomputeEpoch(
  file: EpochFile,
  client: PublicClient,
  loadTransfers: BuildEpochInput["loadTransfers"],
  options: { acceptExclusions?: Address[] } = {},
): Promise<EpochVerification> {
  const rewards = getAddress(file.rewards);
  const read = { address: rewards, abi: rewardsAbi } as const;
  const problems: string[] = [];

  const [index, deal, nextFromBlock, chainId, epochs] = await Promise.all([
    client.readContract({ ...read, functionName: "index" }),
    client.readContract({ ...read, functionName: "deal" }),
    client.readContract({ ...read, functionName: "nextFromBlock" }),
    client.getChainId(),
    readEpochs(client, rewards),
  ]);
  if (chainId !== file.chainId) problems.push(`the file is for chain ${file.chainId}, this is chain ${chainId}`);
  if (getAddress(index) !== getAddress(file.index)) {
    problems.push(`the contract pays the holders of ${getAddress(index)}, the file counts holders of ${file.index}`);
  }

  // Who counts as a holder: the deal's rules, not the file's word.
  const scope = await holderScope(client, index, deal, rewards);
  const fileHeldAs = (file.heldAs ?? []).map((a) => getAddress(a));
  if (fileHeldAs.length !== scope.heldAs.length || fileHeldAs.some((a) => !scope.heldAs.includes(a))) {
    problems.push(
      `the deal counts [${scope.heldAs.join(", ")}] as other forms of the token, the file counts [${fileHeldAs.join(", ")}]`,
    );
  }
  const fileExcluded = [...new Set(file.excluded.map((a) => getAddress(a)))];
  const missing = scope.excluded.filter((a) => !fileExcluded.includes(a));
  if (missing.length) problems.push(`the file counts ${missing.join(", ")} as holders, which the deal's rules leave out`);
  const extraExclusions = fileExcluded.filter((a) => !scope.excluded.includes(a));
  const accepted = (options.acceptExclusions ?? []).map((a) => getAddress(a));
  const unaccepted = extraExclusions.filter((a) => !accepted.includes(a));
  if (unaccepted.length) {
    problems.push(`the file leaves out ${unaccepted.join(", ")}, which the deal's rules do not: accept each by name if it is justified`);
  }

  // Which blocks, and how much: the contract's record, or where its next epoch must start.
  const fromBlock = BigInt(file.fromBlock);
  const toBlock = BigInt(file.toBlock);
  const published = epochs.filter((e) => e.root.toLowerCase() === file.root.toLowerCase());
  const live = published.filter((e) => !e.cancelled);
  if (live.length === 0) {
    if (fromBlock !== nextFromBlock) {
      problems.push(`the next epoch has to start at block ${nextFromBlock}, the file starts at ${fromBlock}`);
    }
  } else {
    const same = live.find((e) => e.fromBlock === fromBlock && e.toBlock === toBlock);
    if (!same) {
      const ranges = live.map((e) => `epoch ${e.epochId} for blocks ${e.fromBlock}..${e.toBlock}`).join(", ");
      problems.push(`published as ${ranges}; the file covers ${fromBlock}..${toBlock}`);
    } else {
      const onChain = await readEpochTotals(client, rewards, same);
      const stated = new Map(file.totals.map((t) => [getAddress(t.token), BigInt(t.total)]));
      const differs = onChain.size !== stated.size || [...onChain].some(([token, total]) => stated.get(token) !== total);
      if (differs) problems.push(`epoch ${same.epochId} set other totals aside than the file states`);
    }
  }

  const [startBlock, endBlock] = await Promise.all([
    client.getBlock({ blockNumber: fromBlock }),
    client.getBlock({ blockNumber: toBlock + 1n }),
  ]);
  const window = { fromBlock, toBlock, start: Number(startBlock.timestamp), end: Number(endBlock.timestamp) };
  if (window.start !== file.windowStart || window.end !== file.windowEnd) {
    problems.push("the file's window times are not those of its blocks");
  }

  const transfers = await loadHoldings(client, loadTransfers, [index, ...scope.heldAs], toBlock);
  const weights = computeWeights(transfers, window, [...scope.excluded, ...extraExclusions]);
  const allocations = allocate(
    weights,
    file.totals.map((t) => ({ token: t.token, total: BigInt(t.total) })),
  );
  const root = buildTree(allocations).root as Hex;
  const rootMatches = root.toLowerCase() === file.root.toLowerCase();

  return { root, rootMatches, extraExclusions, problems, published, matches: rootMatches && problems.length === 0 };
}
