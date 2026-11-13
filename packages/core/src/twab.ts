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
 * `transfers` must be the token's whole history up to `window.toBlock`, in order.
 */
export function computeWeights(transfers: Transfer[], window: Window, excluded: Iterable<Address>): Weights {
  if (window.end <= window.start) throw new Error("the epoch covers no time");

  const skip = new Set([...excluded].map((a) => getAddress(a)));
  const balances = new Map<Address, bigint>();
  const weights = new Map<Address, bigint>();
  const lastChange = new Map<Address, number>();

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
    if (transfer.blockNumber >= window.fromBlock) {
      // Clamp: a block inside the range can carry the same second as the boundary.
      settle(account, Math.min(Math.max(transfer.timestamp, window.start), window.end));
    }
    const next = (balances.get(account) ?? 0n) + delta;
    if (next < 0n) {
      throw new Error(`transfer history is incomplete: ${account} goes negative at block ${transfer.blockNumber}`);
    }
    balances.set(account, next);
  };

  for (const transfer of transfers) {
    if (transfer.blockNumber > window.toBlock) break;
    move(transfer.from, -transfer.value, transfer);
    move(transfer.to, transfer.value, transfer);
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

export interface Allocation {
  account: Address;
  token: Address;
  amount: bigint;
}

/**
 * Splits each token's total between accounts in proportion to their weight,
 * rounding down. What rounding leaves over (at most one unit per account) stays
 * unclaimed in the epoch.
 */
export function allocate(weights: Weights, totals: { token: Address; total: bigint }[]): Allocation[] {
  if (weights.total === 0n) throw new Error("nobody held the index during this epoch");

  const allocations: Allocation[] = [];
  for (const { token, total } of totals) {
    for (const [account, weight] of weights.byAccount) {
      const amount = (total * weight) / weights.total;
      if (amount > 0n) allocations.push({ account, token: getAddress(token), amount });
    }
  }
  // A fixed order, so the same inputs always give the same file.
  const key = (a: Allocation) => `${a.account.toLowerCase()}:${a.token.toLowerCase()}`;
  return allocations.sort((a, b) => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0));
}
