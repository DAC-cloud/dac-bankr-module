import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { rewardsAbi } from "./abi.ts";
import { allocationsOf, type EpochFile } from "./epoch.ts";
import { encodeClaim, type ClaimInput } from "./governance.ts";
import { buildTree, proofFor, type RewardsTree } from "./merkle.ts";

export type EpochStatus = "unpublished" | "challenge" | "claimable" | "cancelled";

export interface OnChainEpoch {
  epochId: bigint;
  root: Hex;
  fromBlock: bigint;
  toBlock: bigint;
  claimableAt: number;
  cancelled: boolean;
  tokens: readonly Address[];
}

/** More epochs than a rewards contract sees in its life. One that reports more is not what it claims to be. */
export const MAX_EPOCHS = 10_000;

/** Every epoch the rewards contract has, oldest first. */
export async function readEpochs(client: PublicClient, rewards: Address): Promise<OnChainEpoch[]> {
  const count = await client.readContract({ address: rewards, abi: rewardsAbi, functionName: "epochCount" });
  if (count > BigInt(MAX_EPOCHS)) throw new Error(`${rewards} reports ${count} epochs, more than any rewards contract has`);
  const ids = Array.from({ length: Number(count) }, (_, n) => BigInt(n + 1));
  const epochs = await Promise.all(
    ids.map((id) => client.readContract({ address: rewards, abi: rewardsAbi, functionName: "epoch", args: [id] })),
  );
  return epochs.map((e, n) => ({
    epochId: ids[n]!,
    root: e.root,
    fromBlock: e.fromBlock,
    toBlock: e.toBlock,
    claimableAt: Number(e.claimableAt),
    cancelled: e.cancelled,
    tokens: e.tokens,
  }));
}

/** What an epoch set aside of each of its tokens. */
export async function readEpochTotals(client: PublicClient, rewards: Address, epoch: OnChainEpoch): Promise<Map<Address, bigint>> {
  const totals = await Promise.all(
    epoch.tokens.map((token) =>
      client.readContract({ address: rewards, abi: rewardsAbi, functionName: "epochTotal", args: [epoch.epochId, token] }),
    ),
  );
  return new Map(epoch.tokens.map((token, n) => [getAddress(token), totals[n]!]));
}

/** The chain's own clock: the timestamp of its latest block. Claims open by this, not by wall-clock time. */
export async function chainNow(client: PublicClient): Promise<number> {
  return Number((await client.getBlock()).timestamp);
}

export function statusOf(epoch: OnChainEpoch | undefined, now: number): EpochStatus {
  if (!epoch) return "unpublished";
  if (epoch.cancelled) return "cancelled";
  return now >= epoch.claimableAt ? "claimable" : "challenge";
}

export interface AccountEntry {
  root: Hex;
  epochId: bigint | null;
  status: EpochStatus;
  claimableAt: number | null;
  token: Address;
  amount: bigint;
  proof: Hex[];
  claimed: boolean;
}

/**
 * Keeps the Merkle trees of the files asked for most recently, so a service
 * does not rebuild one for every request. Files are immutable: a root always
 * stands for the same leaves.
 */
export class TreeCache {
  private trees = new Map<string, { tree: RewardsTree; leaves: number }>();
  private leaves = 0;

  constructor(private readonly maxLeaves = 500_000) {}

  get(file: EpochFile): RewardsTree {
    const key = `${file.chainId}:${file.rewards.toLowerCase()}:${file.root.toLowerCase()}`;
    const hit = this.trees.get(key);
    if (hit) {
      // Re-inserted, so the map's order runs from least to most recently used.
      this.trees.delete(key);
      this.trees.set(key, hit);
      return hit.tree;
    }

    const tree = buildTree(allocationsOf(file));
    this.trees.set(key, { tree, leaves: file.allocations.length });
    this.leaves += file.allocations.length;
    for (const [oldest, entry] of this.trees) {
      if (this.leaves <= this.maxLeaves || oldest === key) break;
      this.trees.delete(oldest);
      this.leaves -= entry.leaves;
    }
    return tree;
  }
}

export interface AccountEntriesOptions {
  /** The chain's clock, if the caller has read it already. */
  now?: number;
  /** The contract's epochs, if the caller has read them already. */
  epochs?: OnChainEpoch[];
  trees?: TreeCache;
}

/**
 * What one account is owed across a set of epoch files, checked against the
 * chain: which epochs are published, which are still in their challenge window,
 * and what has been claimed already.
 *
 * A root stands for a list of allocations, not for an epoch: the same list can
 * be published for two block ranges, and then each of those epochs pays it.
 */
export async function accountEntries(
  client: PublicClient,
  rewards: Address,
  files: EpochFile[],
  account: Address,
  options: AccountEntriesOptions = {},
): Promise<AccountEntry[]> {
  const who = getAddress(account);
  const whoLower = who.toLowerCase();
  const onChain = options.epochs ?? (await readEpochs(client, rewards));
  const at = options.now ?? (await chainNow(client));

  const byRoot = new Map<string, OnChainEpoch[]>();
  for (const e of onChain) {
    const key = e.root.toLowerCase();
    byRoot.set(key, [...(byRoot.get(key) ?? []), e]);
  }

  const pending: Promise<AccountEntry>[] = [];
  for (const file of files) {
    const mine = file.allocations.filter((a) => a.account.toLowerCase() === whoLower);
    if (mine.length === 0) continue;

    const tree = options.trees ? options.trees.get(file) : buildTree(allocationsOf(file));
    const published = byRoot.get(file.root.toLowerCase()) ?? [];
    const live = published.filter((e) => !e.cancelled);
    // With no live epoch, the last attempt says why: cancelled, or never published.
    const epochs: (OnChainEpoch | undefined)[] = live.length ? live : [published.at(-1)];

    for (const epoch of epochs) {
      for (const a of mine) {
        const token = getAddress(a.token);
        const leaf = proofFor(tree, who, token)!;
        pending.push(
          (async () => ({
            root: file.root,
            epochId: epoch?.epochId ?? null,
            status: statusOf(epoch, at),
            claimableAt: epoch?.claimableAt ?? null,
            token,
            amount: BigInt(a.amount),
            proof: leaf.proof,
            claimed:
              epoch && !epoch.cancelled
                ? await client.readContract({
                    address: rewards,
                    abi: rewardsAbi,
                    functionName: "claimed",
                    args: [epoch.epochId, who, token],
                  })
                : false,
          }))(),
        );
      }
    }
  }
  return Promise.all(pending);
}

/** The claims that can be sent right now, and the transaction that sends them. */
export function claimTransaction(
  rewards: Address,
  chainId: number,
  account: Address,
  entries: AccountEntry[],
): { claims: ClaimInput[]; transaction: { to: Address; data: Hex; value: "0"; chainId: number } | null } {
  const claims = entries
    .filter((e) => e.status === "claimable" && !e.claimed && e.epochId !== null)
    .map((e) => ({ epochId: e.epochId!, account: getAddress(account), token: e.token, amount: e.amount, proof: e.proof }));
  return {
    claims,
    transaction: claims.length ? { to: getAddress(rewards), data: encodeClaim(claims), value: "0", chainId } : null,
  };
}
