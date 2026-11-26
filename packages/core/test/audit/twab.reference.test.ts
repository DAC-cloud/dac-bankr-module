// AUDIT: differential tests of computeWeights/allocate against brute-force models,
// on a chain shaped like Base today: FIVE blocks share one timestamp second
// (measured on mainnet: blocks 60154441..60154500 span 12 s; `timestamp` is whole seconds).
//
// Everything in this file PASSES. It documents what the code does, with numbers:
//   - time is tiled exactly by consecutive epochs, also when a boundary falls inside a second;
//   - weight is counted in whole seconds, from the balance at the END of each second:
//     a hold inside one second (up to 5 blocks) weighs nothing, a one-block hold across a
//     second boundary weighs a whole second.
import { describe, expect, it } from "vitest";
import { getAddress, type Address } from "viem";
import { allocate, computeWeights, type Transfer, type Window } from "../../src/index.ts";

const ZERO = "0x0000000000000000000000000000000000000000" as Address;
const POOL = getAddress("0x498581fF718922c3f8e6A244956aF099B2652b2b");
const addr = (n: number) => getAddress(`0x${n.toString(16).padStart(40, "0")}`);
const USDC = getAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913");

/** Deterministic PRNG (mulberry32). */
function rng(seed: number) {
  let a = seed >>> 0;
  return () => {
    a |= 0;
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

type Clock = (block: number) => number;
/** Base today: five blocks per second. `phase` shifts where in a second block 0 falls. */
const fivePerSecond = (phase = 0): Clock => (b) => 10_000 + Math.floor((b + phase) / 5);
/** Base as the repository's tests assume it. */
const twoSecondBlocks: Clock = (b) => 10_000 + 2 * b;
const onePerSecond: Clock = (b) => 10_000 + b;

const windowOf = (clock: Clock, fromBlock: number, toBlock: number): Window => ({
  fromBlock: BigInt(fromBlock),
  toBlock: BigInt(toBlock),
  start: clock(fromBlock),
  end: clock(toBlock + 1),
});

/**
 * Model 1, second by second: an account's weight is the sum, over every second
 * s in [start, end), of the balance it holds once every transfer whose block
 * carries a timestamp <= s is applied.
 */
function bySecond(transfers: Transfer[], window: Window, excluded: Set<string>): Map<string, bigint> {
  const out = new Map<string, bigint>();
  const balances = new Map<string, bigint>();
  let i = 0;
  const apply = (t: Transfer) => {
    balances.set(t.from, (balances.get(t.from) ?? 0n) - t.value);
    balances.set(t.to, (balances.get(t.to) ?? 0n) + t.value);
  };
  while (i < transfers.length && transfers[i]!.blockNumber < window.fromBlock) apply(transfers[i++]!);
  for (let s = window.start; s < window.end; s++) {
    while (i < transfers.length && transfers[i]!.blockNumber <= window.toBlock && transfers[i]!.timestamp <= s) apply(transfers[i++]!);
    for (const [account, balance] of balances) {
      if (excluded.has(account) || balance <= 0n) continue;
      out.set(account, (out.get(account) ?? 0n) + balance);
    }
  }
  return out;
}

/**
 * Model 2, block by block: what a holder would call "time held" at the chain's
 * real resolution. The balance after each block of the range, counted once per
 * block (one block = 1/5 s on Base): the unit is balance x fifth-of-a-second.
 */
function byBlock(transfers: Transfer[], fromBlock: number, toBlock: number, excluded: Set<string>): Map<string, bigint> {
  const out = new Map<string, bigint>();
  const balances = new Map<string, bigint>();
  let i = 0;
  const apply = (t: Transfer) => {
    balances.set(t.from, (balances.get(t.from) ?? 0n) - t.value);
    balances.set(t.to, (balances.get(t.to) ?? 0n) + t.value);
  };
  for (let b = 0; b <= toBlock; b++) {
    while (i < transfers.length && transfers[i]!.blockNumber <= BigInt(b)) apply(transfers[i++]!);
    if (b < fromBlock) continue;
    for (const [account, balance] of balances) {
      if (excluded.has(account) || balance <= 0n) continue;
      out.set(account, (out.get(account) ?? 0n) + balance);
    }
  }
  return out;
}

function randomHistory(seed: number, clock: Clock, blocks = 80) {
  const rand = rng(seed);
  const accounts = [addr(1), addr(2), addr(3), addr(4), POOL];
  const balances = new Map<string, bigint>();
  const transfers: Transfer[] = [];
  let logIndex = 0;
  for (let b = 0; b <= blocks; b++) {
    const n = rand() < 0.45 ? 0 : 1 + Math.floor(rand() * 4); // several transfers in one block
    for (let k = 0; k < n; k++) {
      const r = rand();
      const to = accounts[Math.floor(rand() * accounts.length)]!;
      const from = accounts[Math.floor(rand() * accounts.length)]!;
      const bal = balances.get(from) ?? 0n;
      const at = { blockNumber: BigInt(b), logIndex: logIndex++, timestamp: clock(b) };
      if (r < 0.3 || bal === 0n) {
        const value = BigInt(1 + Math.floor(rand() * 1000));
        transfers.push({ ...at, from: ZERO, to, value }); // mint
        balances.set(to, (balances.get(to) ?? 0n) + value);
      } else if (r < 0.4) {
        const value = BigInt(1 + Math.floor(rand() * Number(bal)));
        transfers.push({ ...at, from, to: ZERO, value }); // burn
        balances.set(from, bal - value);
      } else {
        const value = BigInt(1 + Math.floor(rand() * Number(bal)));
        transfers.push({ ...at, from, to, value }); // from === to happens: a self-transfer
        balances.set(from, bal - value);
        balances.set(to, (balances.get(to) ?? 0n) + value);
      }
    }
  }
  return { transfers, blocks };
}

const strip = (m: Map<string, bigint>) => Object.fromEntries([...m].filter(([, v]) => v > 0n));
const excluded = [ZERO, POOL];

describe("AUDIT computeWeights against a second-by-second model", () => {
  for (const [name, clockOf] of [
    ["five blocks per second (Base today)", (seed: number) => fivePerSecond(seed % 5)],
    ["2 s blocks", () => twoSecondBlocks],
    ["one block per second (the repository's fake chain)", () => onePerSecond],
  ] as const) {
    it(`agrees on 500 random histories: ${name}`, () => {
      let checked = 0, zeroTime = 0, busy = 0;
      for (let seed = 1; seed <= 500; seed++) {
        const clock = clockOf(seed);
        const { transfers, blocks } = randomHistory(seed, clock);
        const rand = rng(seed * 7919);
        const fromBlock = Math.floor(rand() * (blocks - 2));
        const toBlock = fromBlock + Math.floor(rand() * (blocks - fromBlock));
        const window = windowOf(clock, fromBlock, toBlock);
        if (window.end <= window.start) {
          // Every block of the range, and the one after, carry one second.
          expect(() => computeWeights(transfers, window, excluded)).toThrow(/covers no time/);
          zeroTime++;
          continue;
        }
        const got = computeWeights(transfers, window, excluded);
        const want = bySecond(transfers, window, new Set(excluded));
        expect(strip(got.byAccount), `seed ${seed} window ${fromBlock}..${toBlock}`).toEqual(strip(want));
        expect(got.total).toBe([...want.values()].reduce((a, b) => a + b, 0n));
        if (got.byAccount.size >= 2 && transfers.some((t) => t.blockNumber >= window.fromBlock && t.blockNumber <= window.toBlock)) busy++;
        checked++;
      }
      // Not vacuous: most cases have several holders and transfers inside the window.
      expect(checked).toBeGreaterThan(400);
      expect(busy).toBeGreaterThan(300);
      console.log(`  ${name}: ${checked} windows compared (${busy} with >=2 holders and in-window transfers), ${zeroTime} zero-time ranges refused`);
    });
  }
});

describe("AUDIT consecutive epochs on a chain with five blocks per second", () => {
  it("tile time exactly: a boundary at any of the five positions inside a second neither drops nor repeats weight", () => {
    let boundariesInsideASecond = 0, compared = 0;
    for (let seed = 1; seed <= 300; seed++) {
      const clock = fivePerSecond(seed % 5);
      const { transfers, blocks } = randomHistory(seed, clock);
      const rand = rng(seed * 104729);
      const a = Math.floor(rand() * (blocks - 30));
      const b = a + 1 + Math.floor(rand() * 12); // last block of the first epoch
      const c = b + 1 + Math.floor(rand() * 12);
      const whole = windowOf(clock, a, c);
      const w1 = windowOf(clock, a, b), w2 = windowOf(clock, b + 1, c);
      if (whole.end <= whole.start) continue;
      // The second epoch starts in the second the first one ends in: by construction.
      expect(w1.end).toBe(w2.start);
      if (clock(b) === clock(b + 1)) boundariesInsideASecond++;

      const parts = new Map<string, bigint>();
      for (const w of [w1, w2]) {
        if (w.end <= w.start) continue; // a part that covers no time holds no weight to add
        for (const [k, v] of computeWeights(transfers, w, excluded).byAccount) parts.set(k, (parts.get(k) ?? 0n) + v);
      }
      expect(strip(parts), `seed ${seed} ${a}..${b} + ${b + 1}..${c}`).toEqual(strip(computeWeights(transfers, whole, excluded).byAccount));
      compared++;
    }
    expect(compared).toBeGreaterThan(250);
    expect(boundariesInsideASecond).toBeGreaterThan(150);
    console.log(`  ${compared} pairs of epochs compared with the single epoch over both; ${boundariesInsideASecond} boundaries fell inside a second`);
  });

  it("puts the whole second a boundary falls in into the LATER epoch (numbers)", () => {
    // Blocks 100..104 carry second 10020, blocks 105..109 second 10021, and so on.
    const clock = fivePerSecond();
    const A = addr(0xa), B = addr(0xb);
    const t = (block: number, logIndex: number, from: Address, to: Address, value: bigint): Transfer => ({
      blockNumber: BigInt(block), logIndex, timestamp: clock(block), from, to, value,
    });
    expect([clock(100), clock(104), clock(105)]).toEqual([10020, 10020, 10021]);

    // Epoch 1 = blocks 50..102, epoch 2 = blocks 103..199: the boundary is in the middle of second 10020.
    // Alice holds 100 from the start and gives all of it to Bob in block 101: INSIDE epoch 1 by block number.
    const history = [t(10, 0, ZERO, A, 100n), t(101, 0, A, B, 100n)];
    const e1 = computeWeights(history, windowOf(clock, 50, 102), [ZERO]);
    const e2 = computeWeights(history, windowOf(clock, 103, 199), [ZERO]);
    // Epoch 1 measures seconds 10010..10019 (ten of them): second 10020 is not its time, though blocks 100..102 are its blocks.
    expect(windowOf(clock, 50, 102)).toMatchObject({ start: 10010, end: 10020 });
    expect(e1.byAccount.get(A)).toBe(100n * 10n);
    expect(e1.byAccount.has(B)).toBe(false); // Bob held through blocks 101 and 102 of epoch 1 and weighs nothing in it
    // Epoch 2 measures seconds 10020..10039 and credits Bob from second 10020, 0.2 s before he held anything.
    expect(windowOf(clock, 103, 199)).toMatchObject({ start: 10020, end: 10040 });
    expect(e2.byAccount.get(B)).toBe(100n * 20n);
    expect(e2.byAccount.has(A)).toBe(false);
    // Together: 30 seconds x 100, exactly the supply over the time of both epochs.
    expect(e1.total + e2.total).toBe(100n * 30n);
  });

  it("gives the same window, weights and root inputs for up to five different last blocks", () => {
    const clock = fivePerSecond();
    const { transfers } = randomHistory(7, clock, 120);
    // toBlock 99 (last block of a second) and 100..103: toBlock + 1 always carries second 10020.
    const totals = [99, 100, 101, 102, 103].map((to) => {
      const w = windowOf(clock, 40, to);
      expect(w.end).toBe(10020);
      return strip(computeWeights(transfers, w, excluded).byAccount);
    });
    // Transfers in blocks 100..103 exist in this history and change nothing in these five epochs.
    expect(transfers.some((x) => x.blockNumber >= 100n && x.blockNumber <= 103n)).toBe(true);
    for (const other of totals.slice(1)) expect(other).toEqual(totals[0]);
  });

  it("refuses a range whose blocks, and the block after, all carry one second; such ranges are 4 of every 5 one-block ranges", () => {
    const clock = fivePerSecond();
    const { transfers } = randomHistory(11, clock);
    let refused = 0;
    for (let b = 40; b < 60; b++) {
      const w = windowOf(clock, b, b);
      if (w.end > w.start) continue;
      expect(() => computeWeights(transfers, w, excluded)).toThrow(/covers no time/);
      refused++;
    }
    expect(refused).toBe(16); // 20 one-block ranges, 4 of which end a second
    // The same range is a valid one for the contract: IndexHolderRewards.checkEpoch asks only
    // `fromBlock == nextFromBlock && toBlock >= fromBlock && toBlock < block.number` (line 172).
  });
});

describe("AUDIT what a holder's weight is, at the chain's real resolution (five blocks per second)", () => {
  const clock = fivePerSecond();
  const A = addr(0xa), B = addr(0xb);
  const t = (block: number, logIndex: number, from: Address, to: Address, value: bigint): Transfer => ({
    blockNumber: BigInt(block), logIndex, timestamp: clock(block), from, to, value,
  });
  // Blocks 100..199 = seconds 10020..10039 (20 s), aligned to whole seconds at both ends.
  const window = windowOf(clock, 100, 199);

  it("a flash loan inside one block weighs nothing", () => {
    const w = computeWeights([t(50, 0, ZERO, A, 100n), t(150, 0, ZERO, B, 1_000_000n), t(150, 1, B, ZERO, 1_000_000n)], window, [ZERO]);
    expect(w.byAccount.has(B)).toBe(false);
    expect(w.byAccount.get(A)).toBe(100n * 20n);
  });

  it("holding through four consecutive blocks (0.8 s) inside one second weighs nothing", () => {
    // In at block 150 (first block of second 10030), out at block 154 (last block of the same second).
    const w = computeWeights([t(50, 0, ZERO, A, 100n), t(150, 0, ZERO, B, 1_000n), t(154, 0, B, ZERO, 1_000n)], window, [ZERO]);
    expect(w.byAccount.has(B)).toBe(false);
  });

  it("holding through ONE block boundary (0.2 s) that is also a second boundary weighs a whole second", () => {
    // In at block 154 (last block of second 10030), out at block 155 (first block of second 10031).
    const history = [t(50, 0, ZERO, A, 100n), t(154, 0, ZERO, B, 1_000n), t(155, 0, B, ZERO, 1_000n)];
    const w = computeWeights(history, window, [ZERO]);
    expect(w.byAccount.get(B)).toBe(1_000n * 1n); // one second
    // At block resolution Bob held for one block of the hundred: a fifth of a second.
    const real = byBlock(history, 100, 199, new Set([ZERO]));
    expect(real.get(B)).toBe(1_000n * 1n); // 1 block = 1/5 s
    expect(real.get(A)).toBe(100n * 100n); // 100 blocks = 20 s
    // Share of the epoch: credited 1000/(1000 + 2000) of... in weights: Bob 1000 vs Alice 2000.
    expect(w.byAccount.get(A)).toBe(100n * 20n);
    // Bob's share of the weight is 1000/3000 = 33.3%; by real holding time it is 1000/11000 = 9.1%.
  });

  it("counts each second by the balance after its LAST block: holding one block in five is credited as holding always", () => {
    // Bob holds 1000 only during the last block of every second (in at 5k+4, out at 5k+5): 20 blocks of 100.
    const history: Transfer[] = [t(50, 0, ZERO, A, 100n)];
    let log = 0;
    for (let b = 104; b <= 199; b += 5) {
      history.push(t(b, log++, ZERO, B, 1_000n));
      if (b + 1 <= 199) history.push(t(b + 1, log++, B, ZERO, 1_000n));
    }
    const w = computeWeights(history, window, [ZERO]);
    expect(w.byAccount.get(B)).toBe(1_000n * 20n); // credited for all 20 seconds
    const real = byBlock(history, 100, 199, new Set([ZERO]));
    expect(real.get(B)).toBe(1_000n * 20n); // 20 blocks = 4 seconds of real holding: credited five times that
  });

  it("stays within 0.8 s x the amount moved of the block-by-block figure, for windows aligned to whole seconds", () => {
    let worst = 0;
    for (let seed = 1; seed <= 300; seed++) {
      const { transfers } = randomHistory(seed, clock, 120);
      const rand = rng(seed * 31337);
      const from = 5 * (1 + Math.floor(rand() * 8)); // first block of a second
      const to = from + 5 * (1 + Math.floor(rand() * 10)) - 1; // last block of a second
      const got = computeWeights(transfers, windowOf(clock, from, to), excluded).byAccount;
      const real = byBlock(transfers, from, to, new Set(excluded));
      const moved = new Map<string, bigint>();
      for (const x of transfers) {
        if (x.blockNumber < BigInt(from) || x.blockNumber > BigInt(to)) continue;
        for (const who of [x.from, x.to]) moved.set(who, (moved.get(who) ?? 0n) + x.value);
      }
      for (const account of new Set([...got.keys(), ...real.keys()])) {
        // In fifths of a second: 5 x (balance x seconds) against (balance x blocks).
        const credited = 5n * (got.get(account as Address) ?? 0n);
        const actual = real.get(account) ?? 0n;
        const diff = credited > actual ? credited - actual : actual - credited;
        expect(diff <= 4n * (moved.get(account) ?? 0n), `seed ${seed} ${account}`).toBe(true);
        if (actual > 0n) worst = Math.max(worst, Number((diff * 10_000n) / actual) / 100);
      }
    }
    console.log(`  largest gap between credited and block-by-block weight in these random histories: ${worst}% of the account's own weight`);
  });
});

describe("AUDIT allocate", () => {
  it("never hands out more than the total, and leaves less than one unit per holder as dust", () => {
    for (let seed = 1; seed <= 300; seed++) {
      const rand = rng(seed);
      const n = 1 + Math.floor(rand() * 40);
      const byAccount = new Map<Address, bigint>();
      let total = 0n;
      for (let i = 0; i < n; i++) {
        const w = BigInt(1 + Math.floor(rand() * 1e9)) * (rand() < 0.2 ? 10n ** 30n : 1n);
        byAccount.set(addr(i + 1), w);
        total += w;
      }
      const amount = BigInt(1 + Math.floor(rand() * 1e9)) * (rand() < 0.3 ? 10n ** 60n : 1n);
      const out = allocate({ byAccount, total }, [{ token: USDC, total: amount }]);
      const paid = out.reduce((s, a) => s + a.amount, 0n);
      expect(paid <= amount).toBe(true);
      expect(amount - paid < BigInt(n)).toBe(true);
      expect(out.every((a) => a.amount > 0n)).toBe(true);
    }
  });

  it("keeps full precision with the largest totals and weights (no float anywhere)", () => {
    const max = 2n ** 256n - 1n;
    const byAccount = new Map<Address, bigint>([[addr(1), max - 1n], [addr(2), 1n]]);
    const out = allocate({ byAccount, total: max }, [{ token: USDC, total: max }]);
    expect(out.find((a) => a.account === addr(1))!.amount).toBe(max - 1n);
    expect(out.find((a) => a.account === addr(2))!.amount).toBe(1n);
  });
});
