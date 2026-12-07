import { getAddress, type Address } from "viem";
import type { Transfer } from "./transfers.ts";

export interface Window {
  /** First block of the epoch. */
  fromBlock: bigint;
  /** Last block of the epoch. */
  toBlock: bigint;
  /** Timestamp of `fromBlock`. */
  start: number;
  /** Timestamp of `toBlock + 1`, so consecutive epochs tile time with no gap. */
  end: number;
}

export interface Weights {
  /** account => balance x seconds held inside the window */
  byAccount: Map<Address, bigint>;
  total: bigint;
}

/**
 * How long each account held how much of the index during the window: the sum,
 * over time, of balance x seconds. A balance change counts from the timestamp of
 * its block. Accounts in `excluded` (the zero address, the vault, the deal, the
 * pool manager, ...) hold tokens but are not holders, and get no weight.
 *
 * Time is the chain's, in whole seconds, and Base puts five blocks in a second:
 * a second counts for whoever holds the balance after its last block. Holding
 * for less than a second weighs nothing, and holding across one boundary weighs
 * a second.
 *
 * `transfers` must be the token's whole history up to `window.toBlock`, in
 * chain order. Records that cannot be a chain's are refused rather than
 * weighed: blocks or times that run backwards, and a record inside the window
 * whose time is outside it.
 */
export function computeWeights(transfers: Transfer[], window: Window, excluded: Iterable<Address>): Weights {
  if (window.end <= window.start) throw new NoTimeError();

  const skip = new Set([...excluded].map((a) => getAddress(a)));
  const balances = new Map<Address, bigint>();
  const weights = new Map<Address, bigint>();
  const lastChange = new Map<Address, number>();
  // Addresses are compared as they are written, so they are written one way.
  const spelled = new Map<string, Address>();
  const spell = (address: Address): Address => {
    let checked = spelled.get(address);
    if (!checked) spelled.set(address, (checked = getAddress(address)));
    return checked;
  };

  const settle = (account: Address, at: number) => {
    const since = lastChange.get(account) ?? window.start;
    const balance = balances.get(account) ?? 0n;
    if (at > since && balance > 0n) {
      weights.set(account, (weights.get(account) ?? 0n) + balance * BigInt(at - since));
    }
    lastChange.set(account, at);
  };

  const move = (account: Address, delta: bigint, transfer: Transfer) => {
    if (skip.has(account)) return;
    if (transfer.blockNumber >= window.fromBlock) settle(account, transfer.timestamp);
    const next = (balances.get(account) ?? 0n) + delta;
    if (next < 0n) {
      throw new Error(`transfer history is incomplete: ${account} goes negative at block ${transfer.blockNumber}`);
    }
    balances.set(account, next);
  };

  let before: Transfer | undefined;
  for (const transfer of transfers) {
    if (transfer.blockNumber > window.toBlock) break;
    const where = `block ${transfer.blockNumber}, log ${transfer.logIndex}`;
    if (before && (transfer.blockNumber < before.blockNumber || transfer.timestamp < before.timestamp)) {
      throw new Error(`transfer history is out of order at ${where}: a chain's blocks and their times only go forward`);
    }
    // A block of the range can carry the very second of either edge, never one beyond.
    const inside = transfer.blockNumber >= window.fromBlock;
    if (inside ? transfer.timestamp < window.start || transfer.timestamp > window.end : transfer.timestamp > window.start) {
      throw new Error(`transfer history gives ${where} the time ${transfer.timestamp}, which its place in the chain rules out`);
    }
    before = transfer;
    move(spell(transfer.from), -transfer.value, transfer);
    move(spell(transfer.to), transfer.value, transfer);
  }

  let total = 0n;
  const byAccount = new Map<Address, bigint>();
  for (const account of balances.keys()) {
    settle(account, window.end);
    const weight = weights.get(account) ?? 0n;
    if (weight > 0n) {
      byAccount.set(account, weight);
      total += weight;
    }
  }
  return { byAccount, total };
}

/** A block range all of whose blocks, and the one after, carry the same second. */
export class NoTimeError extends Error {
  constructor() {
    super("the epoch covers no time: its first block and the block after its last carry the same second");
  }
}

export interface Allocation {
  account: Address;
  token: Address;
  amount: bigint;
}

/** The smallest amount of a token an epoch pays out to one account. */
export interface Floor {
  token: Address;
  least: bigint;
}

/**
 * Splits each token's total between accounts in proportion to their weight,
 * rounding down. What rounding leaves over (at most one unit per account) stays
 * unclaimed in the epoch.
 *
 * With a floor for a token, a share below it is not paid out, and is not set
 * aside either: `setAside` is the token's total less every share that fell
 * under its floor, so that money stays in the budget for a later epoch
 * instead of waiting for a claim nobody will make.
 */
export function allocate(
  weights: Weights,
  totals: { token: Address; total: bigint }[],
  floors: Floor[] = [],
): Allocation[] {
  return allocateWithFloors(weights, totals, floors).allocations;
}

/** What a token's smallest payout leaves unpaid: how many holders, and how much of the epoch's weight they hold. */
export interface UnderFloor {
  token: Address;
  least: bigint;
  accounts: number;
  weight: bigint;
}

export function allocateWithFloors(
  weights: Weights,
  totals: { token: Address; total: bigint }[],
  floors: Floor[] = [],
): {
  allocations: Allocation[];
  setAside: { token: Address; total: bigint }[];
  /**
   * The token whose smallest payout leaves most of the epoch's weight unpaid,
   * by its numbers: zero when no token has one. Counted token by token. An
   * account paid a unit of one token is still unpaid in another, and counting
   * it as paid let a second token hide what the first one's floor withheld.
   */
  unpaid: { accounts: number; weight: bigint };
  /** The same for every token that has a smallest payout. */
  underFloor: UnderFloor[];
} {
  if (weights.total === 0n) throw new Error("nobody held the index during this epoch");
  const least = new Map(floors.map((f) => [getAddress(f.token), f.least]));

  const allocations: Allocation[] = [];
  const setAside: { token: Address; total: bigint }[] = [];
  const underFloor: UnderFloor[] = [];
  for (const { token, total } of totals) {
    const floor = least.get(getAddress(token)) ?? 1n;
    let under = 0n;
    let accounts = 0;
    let weight = 0n;
    for (const [account, accountWeight] of weights.byAccount) {
      const amount = (total * accountWeight) / weights.total;
      if (amount >= floor && amount > 0n) {
        allocations.push({ account, token: getAddress(token), amount });
      } else if (floor > 1n) {
        under += amount;
        accounts++;
        weight += accountWeight;
      }
    }
    setAside.push({ token: getAddress(token), total: total - under });
    if (floor > 1n) underFloor.push({ token: getAddress(token), least: floor, accounts, weight });
  }
  const worst = underFloor.reduce((a, b) => (b.weight > a.weight ? b : a), { accounts: 0, weight: 0n });
  // A fixed order, so the same inputs always give the same file.
  const key = (a: Allocation) => `${a.account.toLowerCase()}:${a.token.toLowerCase()}`;
  allocations.sort((a, b) => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0));
  return { allocations, setAside, unpaid: { accounts: worst.accounts, weight: worst.weight }, underFloor };
}
