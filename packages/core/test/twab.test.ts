import { describe, expect, it } from "vitest";
import type { Address } from "viem";
import { allocate, computeWeights, type Transfer } from "../src/index.ts";

const ZERO = "0x0000000000000000000000000000000000000000" as Address;
const POOL = "0x498581fF718922c3f8e6A244956aF099B2652b2b" as Address;
const ALICE = "0x00000000000000000000000000000000000A11cE" as Address;
const BOB = "0x0000000000000000000000000000000000000B0b" as Address;
const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" as Address;

let logIndex = 0;
const t = (block: number, timestamp: number, from: Address, to: Address, value: bigint): Transfer => ({
  blockNumber: BigInt(block),
  logIndex: logIndex++,
  timestamp,
  from,
  to,
  value,
});

// Blocks 100..199, one per second: the window runs from second 1000 to second 1100.
const window = { fromBlock: 100n, toBlock: 199n, start: 1000, end: 1100 };
const excluded = [ZERO, POOL];

describe("computeWeights", () => {
  it("credits a holder who was there all along with balance x time", () => {
    const transfers = [t(50, 950, ZERO, ALICE, 10n)];
    const w = computeWeights(transfers, window, excluded);
    expect(w.byAccount.get(ALICE)).toBe(10n * 100n);
    expect(w.total).toBe(1000n);
  });

  it("follows a transfer in the middle of the window", () => {
    const transfers = [t(50, 950, ZERO, ALICE, 10n), t(140, 1040, ALICE, BOB, 4n)];
    const w = computeWeights(transfers, window, excluded);
    // Alice: 10 for 40s, then 6 for 60s. Bob: 4 for 60s.
    expect(w.byAccount.get(ALICE)).toBe(10n * 40n + 6n * 60n);
    expect(w.byAccount.get(BOB)).toBe(4n * 60n);
    expect(w.total).toBe(1000n);
  });

  it("gives nothing for time before a buy or after a sell", () => {
    const transfers = [t(130, 1030, ZERO, ALICE, 10n), t(180, 1080, ALICE, ZERO, 10n)];
    const w = computeWeights(transfers, window, excluded);
    expect(w.byAccount.get(ALICE)).toBe(10n * 50n);
  });

  it("ignores what happens after the window", () => {
    const transfers = [t(50, 950, ZERO, ALICE, 10n), t(250, 1150, ALICE, BOB, 10n)];
    const w = computeWeights(transfers, window, excluded);
    expect(w.byAccount.get(ALICE)).toBe(1000n);
    expect(w.byAccount.has(BOB)).toBe(false);
  });

  it("gives no weight to excluded addresses, and sees through them", () => {
    // How Bankr mints: zero -> pool manager -> buyer, inside one block.
    const transfers = [t(120, 1020, ZERO, POOL, 10n), t(120, 1020, POOL, ALICE, 10n)];
    const w = computeWeights(transfers, window, excluded);
    expect(w.byAccount.has(POOL)).toBe(false);
    expect(w.byAccount.get(ALICE)).toBe(10n * 80n);
  });

  it("gives a round trip inside one second no weight", () => {
    const transfers = [t(120, 1020, ZERO, ALICE, 10n), t(121, 1020, ALICE, ZERO, 10n)];
    const w = computeWeights(transfers, window, excluded);
    expect(w.total).toBe(0n);
  });

  it("refuses a history with a hole in it", () => {
    const transfers = [t(140, 1040, ALICE, BOB, 4n)];
    expect(() => computeWeights(transfers, window, excluded)).toThrow(/incomplete/);
  });

  it("refuses a window that covers no time", () => {
    expect(() => computeWeights([], { ...window, end: 1000 }, excluded)).toThrow(/no time/);
  });
});

describe("allocate", () => {
  it("splits each token by weight, rounding down", () => {
    const weights = { byAccount: new Map([[ALICE, 2n], [BOB, 1n]]), total: 3n };
    const out = allocate(weights, [{ token: USDC, total: 100n }]);
    expect(out).toEqual([
      { account: BOB, token: USDC, amount: 33n },
      { account: ALICE, token: USDC, amount: 66n },
    ]);
    expect(out.reduce((sum, a) => sum + a.amount, 0n)).toBeLessThanOrEqual(100n);
  });

  it("drops allocations that round to nothing", () => {
    const weights = { byAccount: new Map([[ALICE, 999n], [BOB, 1n]]), total: 1000n };
    const out = allocate(weights, [{ token: USDC, total: 10n }]);
    expect(out).toEqual([{ account: ALICE, token: USDC, amount: 9n }]);
  });

  it("refuses an epoch nobody held through", () => {
    expect(() => allocate({ byAccount: new Map(), total: 0n }, [{ token: USDC, total: 1n }])).toThrow(/nobody/);
  });
});
