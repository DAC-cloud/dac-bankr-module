import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { rewardsAbi } from "./abi.ts";
import { readEpochs, readEpochTotals, type OnChainEpoch } from "./claims.ts";
import { holderWeights, settledBlock, splitOf, type BuildEpochInput, type EpochFile } from "./epoch.ts";
import { buildTree } from "./merkle.ts";
import { allocateWithFloors, NoTimeError } from "./twab.ts";

export interface EpochVerification {
  /** The root worked out from the chain. Absent when the epoch could not be worked out at all. */
  root: Hex | null;
  rootMatches: boolean;
  /** Addresses the file leaves out beyond those the deal's own rules leave out. */
  extraExclusions: Address[];
  /** Where the file disagrees with the chain, or asks for more trust than it should, in words. Empty when it does not. */
  problems: string[];
  /** What whoever reads the verdict should know beside it. */
  notes: string[];
  /** The on-chain epochs that carry the file's root, cancelled ones included. */
  published: OnChainEpoch[];
  /** How much time the epoch covers, in seconds. */
  seconds: number;
  /**
   * What the file's smallest payouts leave unpaid, for the token where that is
   * most: how many holders, and the part of the epoch's weight they hold
   * (1e18 = all). Counted token by token, never across them.
   */
  unpaid: { accounts: number; share: bigint };
  /** The same for each token that has a smallest payout, with that payout. */
  floors: { token: Address; least: bigint; of: bigint; accounts: number; share: bigint }[];
  /** True when the root matches and there are no problems. */
  matches: boolean;
}

/** An epoch shorter than this is refused unless whoever verifies says otherwise: an hour. */
export const MIN_EPOCH_SECONDS = 3_600;
/** The part of an epoch's weight a smallest payout may leave unpaid before it has to be accepted by whoever verifies: 1%. */
export const MAX_UNPAID_SHARE = 10n ** 16n;

export interface VerifyOptions {
  rewards?: Address;
  acceptExclusions?: Address[];
  /** The shortest epoch taken for one. Default: `MIN_EPOCH_SECONDS`. */
  minSeconds?: number;
  /** The most of the epoch's weight that may go unpaid under the file's smallest payouts (1e18 = all). Default: `MAX_UNPAID_SHARE`. */
  maxUnpaidShare?: bigint;
}

/**
 * Works an epoch out again from the chain and compares it with a file.
 *
 * Nothing that decides who is paid is taken from the file. The rewards
 * contract is the one the caller names (`options.rewards`): the one the epoch
 * is, or is about to be, published to. The token, the deal, what counts as
 * holding the token and who is left out are read from that contract and the
 * deal behind it; the block range and the totals are compared with what the
 * contract recorded, or, before publication, with where its next epoch has to
 * start. A file that leaves out more addresses than the deal's rules do fails
 * unless each of them is accepted by name.
 *
 * Without `options.rewards` the contract named in the file is used. That
 * proves the file consistent with a contract of its builder's choosing, and
 * nothing more: a made-up contract can state any token and any rules. Always
 * pass it when the file comes from somebody else.
 */
export async function recomputeEpoch(
  file: EpochFile,
  client: PublicClient,
  loadTransfers: BuildEpochInput["loadTransfers"],
  options: VerifyOptions = {},
): Promise<EpochVerification> {
  const rewards = getAddress(options.rewards ?? file.rewards);
  const read = { address: rewards, abi: rewardsAbi } as const;
  const problems: string[] = [];
  if (getAddress(file.rewards) !== rewards) {
    problems.push(`the file is for rewards contract ${getAddress(file.rewards)}, not for ${rewards}`);
  }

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

  const toBlock = BigInt(file.toBlock);
  const fromBlock = BigInt(file.fromBlock);
  const notes: string[] = [];

  // Which blocks, and how much: the contract's record for this very range, or,
  // for a file that is not published, where the next epoch must start. A root
  // can repeat (the same holders and total in two epochs), so an epoch that
  // carries the root for other blocks says nothing about this file.
  const published = epochs.filter((e) => e.root.toLowerCase() === file.root.toLowerCase());
  const live = published.filter((e) => !e.cancelled);
  const same = live.find((e) => e.fromBlock === fromBlock && e.toBlock === toBlock);
  if (same) {
    const onChain = await readEpochTotals(client, rewards, same);
    const stated = new Map(file.totals.map((t) => [getAddress(t.token), BigInt(t.total)]));
    const differs = onChain.size !== stated.size || [...onChain].some(([token, total]) => stated.get(token) !== total);
    if (differs) problems.push(`epoch ${same.epochId} set other totals aside than the file states`);
  } else if (fromBlock !== nextFromBlock) {
    const elsewhere = live.map((e) => `epoch ${e.epochId} for blocks ${e.fromBlock}..${e.toBlock}`).join(", ");
    problems.push(
      live.length
        ? `published as ${elsewhere}; the file covers ${fromBlock}..${toBlock}, and the next epoch has to start at block ${nextFromBlock}`
        : `the next epoch has to start at block ${nextFromBlock}, the file starts at ${fromBlock}`,
    );
  }

  // A root for blocks that can still be reorganised describes a history that may not happen.
  const settled = await settledBlock(client).catch(() => undefined);
  if (!settled) {
    // The RPC has no word on which blocks are final, or its word did not come.
    // What is left is the age of the epoch's last block: Base's blocks are
    // final in about twenty minutes, so one of an hour ago is; a younger one
    // may not be, and the file is not verified on a maybe.
    const [head, last] = await Promise.all([client.getBlock(), client.getBlock({ blockNumber: toBlock })]);
    if (head.timestamp - last.timestamp >= FINAL_BY_AGE_SECONDS) {
      notes.push("this RPC names no final block: the epoch's last block is over an hour old, which on Base is final");
    } else {
      problems.push(
        "this RPC does not say which blocks are final, and the epoch's last block is under an hour old: " +
          "whether its blocks can still be reorganised cannot be told. Verify again later, or through an RPC that names its final block",
      );
    }
  } else if (toBlock > settled.number) {
    problems.push(`the epoch ends at block ${toBlock}, and the newest ${settled.tag === "safe" ? "safe" : "final"} block is ${settled.number}: verify again once its blocks are final`);
  } else if (settled.tag === "safe") notes.push("this RPC names no final block: the epoch's blocks were held to its newest safe block instead");

  // Who counts as a holder: the deal's rules as they stood at the epoch's last
  // block, and what the chain says of the accounts that hold, not the file's word.
  const fileExcluded = [...new Set(file.excluded.map((a) => getAddress(a)))];
  let scope: Awaited<ReturnType<typeof holderWeights>>;
  try {
    scope = await holderWeights(client, loadTransfers, { index, deal, rewards, fromBlock, toBlock, extra: fileExcluded });
  } catch (error) {
    if (!(error instanceof NoTimeError)) throw error;
    // The contract takes such a range; nobody can say who held what in it.
    problems.push(error.message);
    return {
      root: null,
      rootMatches: false,
      extraExclusions: [],
      problems,
      notes,
      published,
      seconds: 0,
      unpaid: { accounts: 0, share: 0n },
      floors: [],
      matches: false,
    };
  }
  const { window, weights } = scope;

  const fileHeldAs = (file.heldAs ?? []).map((a) => getAddress(a));
  if (fileHeldAs.length !== scope.heldAs.length || fileHeldAs.some((a) => !scope.heldAs.includes(a))) {
    problems.push(
      `the deal counts [${scope.heldAs.join(", ")}] as other forms of the token, the file counts [${fileHeldAs.join(", ")}]`,
    );
  }
  const missing = scope.ruled.filter((a) => !fileExcluded.includes(a));
  if (missing.length) {
    // They were left out all the same above, so the root below is the right one for the rules.
    problems.push(`the file counts ${missing.join(", ")} as holders, which the deal's rules leave out`);
  }
  const extraExclusions = fileExcluded.filter((a) => !scope.ruled.includes(a));
  const accepted = (options.acceptExclusions ?? []).map((a) => getAddress(a));
  const unaccepted = extraExclusions.filter((a) => !accepted.includes(a));
  if (unaccepted.length) {
    problems.push(`the file leaves out ${unaccepted.join(", ")}, which the deal's rules do not: accept each by name if it is justified`);
  }

  if (window.start !== file.windowStart || window.end !== file.windowEnd) {
    problems.push("the file's window times are not those of its blocks");
  }
  const seconds = window.end - window.start;
  const minSeconds = options.minSeconds ?? MIN_EPOCH_SECONDS;
  if (seconds < minSeconds) {
    problems.push(
      `the epoch covers ${seconds} s, less than the ${minSeconds} s taken for an epoch here: whoever held for that moment is paid as if for the whole of it. Accept a shorter one by saying so`,
    );
  }

  const split = splitOf(file);
  const { allocations, setAside, unpaid, underFloor } = allocateWithFloors(weights, split.totals, split.floors);
  const root = allocations.length ? (buildTree(allocations).root as Hex) : null;
  const rootMatches = root !== null && root.toLowerCase() === file.root.toLowerCase();

  // With a smallest payout, what is set aside is the total less the shares under it.
  const stated = new Map(file.totals.map((t) => [getAddress(t.token), BigInt(t.total)]));
  if (setAside.some((t) => stated.get(t.token) !== t.total)) {
    problems.push("the file sets other amounts aside than its totals and smallest payouts come to");
  }
  // The root stands for a list of allocations; the file's own list has to be that list.
  const listed = new Map(file.allocations.map((a) => [`${getAddress(a.account)}:${getAddress(a.token)}`, BigInt(a.amount)]));
  if (
    rootMatches &&
    (listed.size !== allocations.length || allocations.some((a) => listed.get(`${a.account}:${a.token}`) !== a.amount))
  ) {
    problems.push("the allocations listed in the file are not the ones its root stands for");
  }
  // Token by token: a holder paid one unit of some other token is still unpaid in this one.
  const shareOf = (weight: bigint) => (weights.total === 0n ? 0n : (weight * 10n ** 18n) / weights.total);
  const worked = new Map(split.totals.map((t) => [t.token, t.total]));
  const floors = underFloor.map((u) => ({ token: u.token, least: u.least, of: worked.get(u.token)!, accounts: u.accounts, share: shareOf(u.weight) }));
  const unpaidShare = shareOf(unpaid.weight);
  const most = options.maxUnpaidShare ?? MAX_UNPAID_SHARE;
  for (const floor of floors) {
    if (floor.share <= most) continue;
    problems.push(
      `the smallest payout of ${floor.token} (${floor.least}) leaves ${floor.accounts} holders with ${Number(floor.share / 10n ** 14n) / 100}% of the epoch's weight unpaid in it: accept that by saying so, if it is justified`,
    );
  }
  // What a smallest payout withholds stays in the budget for a later epoch,
  // which takes a split worked out from no more than the budget. Worked out
  // from more, the holders above the smallest payout take the others' part
  // with their own. Only before publication can that be held to the contract.
  if (!same) {
    for (const floor of floors) {
      const budget = await client.readContract({ ...read, functionName: "budget", args: [floor.token] });
      if (floor.of > budget) {
        problems.push(
          `the split of ${floor.token} is worked out from ${floor.of}, and the contract has ${budget} to give: what its smallest payout withholds would not be there for a later epoch`,
        );
      }
    }
  }
  if (file.holders !== weights.byAccount.size || BigInt(file.totalWeight) !== weights.total) {
    problems.push(
      `the file states ${file.holders} holders and a total weight of ${file.totalWeight}; the chain gives ${weights.byAccount.size} and ${weights.total}`,
    );
  }

  return {
    root,
    rootMatches,
    extraExclusions,
    problems,
    notes,
    published,
    seconds,
    unpaid: { accounts: unpaid.accounts, share: unpaidShare },
    floors,
    matches: rootMatches && problems.length === 0,
  };
}

/** Each payee's largest part of any of the file's tokens, in parts per ten thousand of what the token sets aside, largest first. */
function payeeShares(file: EpochFile): [Address, bigint][] {
  const totals = new Map(file.totals.map((t) => [getAddress(t.token), BigInt(t.total)]));
  const share = new Map<Address, bigint>();
  for (const a of file.allocations) {
    const total = totals.get(getAddress(a.token));
    if (!total) continue;
    const bps = (BigInt(a.amount) * 10_000n) / total;
    const account = getAddress(a.account);
    if (bps > (share.get(account) ?? -1n)) share.set(account, bps);
  }
  return [...share].sort((a, b) => (a[1] === b[1] ? (a[0] < b[0] ? -1 : 1) : a[1] > b[1] ? -1 : 1));
}

async function withCode(
  client: PublicClient,
  file: EpochFile,
  payees: [Address, bigint][],
): Promise<{ account: Address; bps: number; contract: boolean }[]> {
  const out: { account: Address; bps: number; contract: boolean }[] = [];
  // A few at a time: there can be a hundred of them to a token.
  for (let i = 0; i < payees.length; i += 16) {
    const chunk = payees.slice(i, i + 16);
    const code = await Promise.all(chunk.map(([account]) => client.getCode({ address: account, blockNumber: BigInt(file.toBlock) })));
    chunk.forEach(([account, bps], n) => out.push({ account, bps: Number(bps), contract: isContract(code[n]) }));
  }
  return out;
}

/**
 * Who an epoch file pays most: the accounts with the largest part of any of
 * its tokens, in parts per ten thousand of what the token sets aside, and
 * whether each is a contract at the epoch's last block. A contract among them
 * is worth a look before the file is trusted: a wallet holds for its owner, a
 * pool or a market holds for others and cannot pass a payout on.
 */
export async function largestPayees(
  client: PublicClient,
  file: EpochFile,
  count = 5,
): Promise<{ account: Address; bps: number; contract: boolean }[]> {
  return withCode(client, file, payeeShares(file).slice(0, count));
}

/** With an RPC that names no final block, a block this old is taken for final: three times what Base takes. */
export const FINAL_BY_AGE_SECONDS = 3_600n;

/** A contract paid this part of an epoch or more is to be looked at by name, by whoever builds and whoever verifies: 1%. */
export const CONTRACT_PAYEE_FROM_BPS = 100;

/**
 * Every account an epoch file pays at least `fromBps` parts in ten thousand of
 * one of its tokens, largest first, and whether each is a contract: all of
 * them, however many, not the few at the top. There are at most ten thousand
 * over `fromBps` to a token.
 */
export async function payeesFrom(
  client: PublicClient,
  file: EpochFile,
  fromBps = CONTRACT_PAYEE_FROM_BPS,
): Promise<{ account: Address; bps: number; contract: boolean }[]> {
  return withCode(
    client,
    file,
    payeeShares(file).filter(([, bps]) => bps >= BigInt(fromBps)),
  );
}

/**
 * Whether an account's code makes it a contract. An account with a key that
 * has delegated to some code (EIP-7702) reads as 23 bytes, `0xef0100` and the
 * address it delegates to: it is still its owner's account, and no contract.
 */
export function isContract(code: Hex | undefined): boolean {
  if (!code || code === "0x") return false;
  return !(code.length === 48 && code.toLowerCase().startsWith("0xef0100"));
}
