import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { rewardsAbi } from "./abi.ts";
import { withBuilderCodes, type BuilderCodesOption } from "./attribution.ts";
import { allocationsOf, type EpochFile } from "./epoch.ts";
import { encodeClaim, type ClaimInput } from "./governance.ts";
import { packTree, packedProof } from "./merkle.ts";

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

/** More epochs than a rewards contract sees in its life, even publishing hourly for ten years. One that reports more is not what it claims to be. */
export const MAX_EPOCHS = 100_000;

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
 * Keeps the trees asked for most recently, as bytes (see `packTree`), so a
 * service neither hashes a file again for every request nor holds every tree
 * it ever saw. Files are immutable: a root always stands for the same leaves.
 * A tree of n leaves takes 64 n bytes, so the default holds four million.
 */
export class TreeCache {
  private trees = new Map<string, Promise<Uint8Array>>();
  private sizes = new Map<string, number>();
  private bytes = 0;

  constructor(private readonly maxBytes = 256 * 1024 * 1024) {}

  /** The tree under `key`, made by `make` if it is not here. A tree that fails to be made is not kept. */
  get(key: string, make: () => Promise<Uint8Array>): Promise<Uint8Array> {
    const hit = this.trees.get(key);
    if (hit) {
      // Re-inserted, so the map's order runs from least to most recently used.
      this.trees.delete(key);
      this.trees.set(key, hit);
      return hit;
    }
    const made: Promise<Uint8Array> = make().then(
      (nodes) => {
        // Counted only while it is kept. (Nothing lets go of a tree that is
        // still being made, below; this holds if something ever does.)
        if (this.trees.get(key) !== made) return nodes;
        this.sizes.set(key, nodes.length);
        this.bytes += nodes.length;
        for (const oldest of this.trees.keys()) {
          if (this.bytes <= this.maxBytes || oldest === key) break;
          // A tree still being made has no size yet. Letting it go would free
          // nothing now and leave its bytes counted for good once it arrives.
          const size = this.sizes.get(oldest);
          if (size === undefined) continue;
          this.trees.delete(oldest);
          this.bytes -= size;
          this.sizes.delete(oldest);
        }
        return nodes;
      },
      (error: unknown) => {
        this.trees.delete(key);
        throw error;
      },
    );
    this.trees.set(key, made);
    return made;
  }

  static keyOf(file: { chainId: number; rewards: Address; root: Hex }): string {
    return `${file.chainId}:${file.rewards.toLowerCase()}:${file.root.toLowerCase()}`;
  }
}

/** What one account is allocated under one root, and a way to its proofs. */
export interface Holding {
  root: Hex;
  allocations: { token: Address; amount: bigint }[];
  /** The proof of one of those allocations. */
  proof: (token: Address, amount: bigint) => Promise<Hex[]>;
}

export interface AccountEntriesOptions {
  /** The chain's clock, if the caller has read it already. */
  now?: number;
  /** The contract's epochs, if the caller has read them already. */
  epochs?: OnChainEpoch[];
  trees?: TreeCache;
  /** What each live epoch set aside, remembered between calls: it never changes once the epoch is published. */
  totals?: Map<string, Promise<Map<Address, bigint>>>;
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
  const whoLower = account.toLowerCase();
  const trees = options.trees ?? new TreeCache();
  const holdings: Holding[] = [];
  for (const file of files) {
    const mine = file.allocations.filter((a) => a.account.toLowerCase() === whoLower);
    if (mine.length === 0) continue;
    holdings.push({
      root: file.root,
      allocations: mine.map((a) => ({ token: getAddress(a.token), amount: BigInt(a.amount) })),
      proof: async (token, amount) => {
        const nodes = await trees.get(TreeCache.keyOf(file), () => packTree(allocationsOf(file)));
        return packedProof(nodes, getAddress(account), token, amount)!;
      },
    });
  }
  return entriesOf(client, rewards, account, holdings, options);
}

/** The same from what the account holds under each root, wherever that is kept. */
export async function entriesOf(
  client: PublicClient,
  rewards: Address,
  account: Address,
  holdings: Holding[],
  options: AccountEntriesOptions = {},
): Promise<AccountEntry[]> {
  const who = getAddress(account);
  const onChain = options.epochs ?? (await readEpochs(client, rewards));
  const at = options.now ?? (await chainNow(client));
  const totals = options.totals ?? new Map<string, Promise<Map<Address, bigint>>>();
  const setAside = (epoch: OnChainEpoch) => {
    const key = `${rewards.toLowerCase()}:${epoch.epochId}`;
    let read = totals.get(key);
    if (!read) {
      read = readEpochTotals(client, rewards, epoch);
      totals.set(key, read);
      read.catch(() => totals.delete(key));
    }
    return read;
  };

  const byRoot = new Map<string, OnChainEpoch[]>();
  for (const e of onChain) {
    const key = e.root.toLowerCase();
    byRoot.set(key, [...(byRoot.get(key) ?? []), e]);
  }

  const pending: Promise<AccountEntry | undefined>[] = [];
  // A root stands for one list of allocations. Given two files with the same
  // root (the same holders and total in two epochs), one of them is enough:
  // it is expanded to every epoch that carries the root below.
  const seen = new Set<string>();
  for (const holding of holdings) {
    if (seen.has(holding.root.toLowerCase())) continue;
    seen.add(holding.root.toLowerCase());
    if (holding.allocations.length === 0) continue;

    const published = byRoot.get(holding.root.toLowerCase()) ?? [];
    const live = published.filter((e) => !e.cancelled);
    // With no live epoch, the last attempt says why: cancelled, or never published.
    const epochs: (OnChainEpoch | undefined)[] = live.length ? live : [published.at(-1)];

    for (const epoch of epochs) {
      for (const a of holding.allocations) {
        const token = getAddress(a.token);
        pending.push(
          (async () => {
            const isLive = epoch !== undefined && !epoch.cancelled;
            if (isLive) {
              // An epoch pays a token only if it set that token aside, and no
              // more than it set aside: a root can be published with other
              // totals than the file it came from, and a claim the contract
              // will refuse must not sink the transaction it is sent in.
              const total = (await setAside(epoch)).get(token);
              if (total === undefined || a.amount > total) return undefined;
            }
            return {
              root: holding.root,
              epochId: epoch?.epochId ?? null,
              status: statusOf(epoch, at),
              claimableAt: epoch?.claimableAt ?? null,
              token,
              amount: a.amount,
              proof: await holding.proof(token, a.amount),
              claimed: isLive
                ? await client.readContract({
                    address: rewards,
                    abi: rewardsAbi,
                    functionName: "claimed",
                    args: [epoch.epochId, who, token],
                  })
                : false,
            };
          })(),
        );
      }
    }
  }
  return (await Promise.all(pending)).filter((entry): entry is AccountEntry => entry !== undefined);
}

/**
 * How many claims go into one transaction. A claim costs about 75,000 gas (a
 * transfer to an account that never held the token, and a proof for a tree of
 * a few hundred holders; more for a deeper tree), so a hundred stay well under
 * what a single transaction may use.
 */
export const MAX_CLAIMS_PER_TRANSACTION = 100;

export interface ClaimTransaction {
  to: Address;
  data: Hex;
  value: "0";
  chainId: number;
  /** How many claims this transaction carries. */
  claims: number;
}

/**
 * The claims that can be sent right now, and the transactions that send them:
 * one for up to a hundred claims, more for an account that let many epochs
 * pile up. Anyone can send them; each claim pays its account.
 *
 * A transaction is all or nothing. If a token refuses to pay this account (a
 * blacklist, a paused token), every transaction with a claim in that token
 * fails: pass `token` to get the claims of one token only.
 */
export function claimTransaction(
  rewards: Address,
  chainId: number,
  account: Address,
  entries: AccountEntry[],
  options: { token?: Address; perTransaction?: number; builderCodes?: BuilderCodesOption } = {},
): { claims: ClaimInput[]; transaction: ClaimTransaction | null; transactions: ClaimTransaction[] } {
  const only = options.token ? getAddress(options.token) : undefined;
  // The contract pays an account once per epoch and token, and refuses a batch that asks twice.
  const asked = new Set<string>();
  const claims = entries
    .filter((e) => e.status === "claimable" && !e.claimed && e.epochId !== null && (!only || getAddress(e.token) === only))
    .filter((e) => {
      const key = `${e.epochId}:${e.token.toLowerCase()}`;
      if (asked.has(key)) return false;
      asked.add(key);
      return true;
    })
    .map((e) => ({ epochId: e.epochId!, account: getAddress(account), token: e.token, amount: e.amount, proof: e.proof }));

  const size = options.perTransaction ?? MAX_CLAIMS_PER_TRANSACTION;
  if (!Number.isSafeInteger(size) || size < 1) throw new Error("a transaction carries at least one claim");
  const transactions: ClaimTransaction[] = [];
  for (let i = 0; i < claims.length; i += size) {
    const batch = claims.slice(i, i + size);
    // Whoever sends it, a claim prepared here says where it came from (see attribution.ts).
    const data = withBuilderCodes(encodeClaim(batch), options.builderCodes);
    transactions.push({ to: getAddress(rewards), data, value: "0", chainId, claims: batch.length });
  }
  return { claims, transaction: transactions[0] ?? null, transactions };
}

/**
 * Sorts claims into transactions that will go through, for whoever is about to
 * send them. A transaction is all or nothing, so when a batch would fail (a
 * token that refuses to pay this account, a claim somebody else sent a moment
 * ago), its claims are tried one by one: those that would be paid stay, the
 * others are left out with the reason.
 *
 * `refusal` simulates a batch and returns why it would fail, or null if it would not.
 */
export async function payableBatches(
  claims: ClaimInput[],
  refusal: (batch: ClaimInput[]) => Promise<string | null>,
  perTransaction: number = MAX_CLAIMS_PER_TRANSACTION,
): Promise<{ batches: ClaimInput[][]; leftOut: { claim: ClaimInput; reason: string }[] }> {
  if (!Number.isSafeInteger(perTransaction) || perTransaction < 1) throw new Error("a transaction carries at least one claim");
  const batches: ClaimInput[][] = [];
  const leftOut: { claim: ClaimInput; reason: string }[] = [];

  for (let i = 0; i < claims.length; i += perTransaction) {
    let batch = claims.slice(i, i + perTransaction);
    if ((await refusal(batch)) !== null) {
      const payable: ClaimInput[] = [];
      for (const claim of batch) {
        const reason = await refusal([claim]);
        if (reason === null) payable.push(claim);
        else leftOut.push({ claim, reason });
      }
      batch = payable;
    }
    if (batch.length > 0) batches.push(batch);
  }
  return { batches, leftOut };
}
