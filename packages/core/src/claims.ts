import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { rewardsAbi } from "./abi.ts";
import { allocationsOf, type EpochFile } from "./epoch.ts";
import { encodeClaim, type ClaimInput } from "./governance.ts";
import { buildTree, proofFor } from "./merkle.ts";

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

/** Every epoch the rewards contract has, oldest first. */
export async function readEpochs(client: PublicClient, rewards: Address): Promise<OnChainEpoch[]> {
  const count = await client.readContract({ address: rewards, abi: rewardsAbi, functionName: "epochCount" });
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
 * What one account is owed across a set of epoch files, checked against the
 * chain: which epochs are published, which are still in their challenge window,
 * and what has been claimed already.
 */
export async function accountEntries(
  client: PublicClient,
  rewards: Address,
  files: EpochFile[],
  account: Address,
  now?: number,
): Promise<AccountEntry[]> {
  const who = getAddress(account);
  const onChain = await readEpochs(client, rewards);
  const at = now ?? (await chainNow(client));
  // A root can be published again after a cancelled attempt; the live one wins.
  const byRoot = new Map<string, OnChainEpoch>();
  for (const e of onChain) {
    const known = byRoot.get(e.root.toLowerCase());
    if (!known || known.cancelled) byRoot.set(e.root.toLowerCase(), e);
  }

  const entries: AccountEntry[] = [];
  for (const file of files) {
    const mine = allocationsOf(file).filter((a) => a.account === who);
    if (mine.length === 0) continue;

    const tree = buildTree(allocationsOf(file));
    const epoch = byRoot.get(file.root.toLowerCase());
    for (const a of mine) {
      const leaf = proofFor(tree, who, a.token)!;
      const claimed = epoch
        ? await client.readContract({
            address: rewards,
            abi: rewardsAbi,
            functionName: "claimed",
            args: [epoch.epochId, who, a.token],
          })
        : false;
      entries.push({
        root: file.root,
        epochId: epoch?.epochId ?? null,
        status: statusOf(epoch, at),
        claimableAt: epoch?.claimableAt ?? null,
        token: a.token,
        amount: a.amount,
        proof: leaf.proof,
        claimed,
      });
    }
  }
  return entries;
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
