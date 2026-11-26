// AUDIT: a token deal counts a balance of the DAC's wrapped main token as a balance of the token.
// Can wrapping, unwrapping or moving either form count the same tokens twice, or not at all?
// Random histories on Base's clock (five blocks per second), checked against a model in which an
// account's holding is simply token + wrapped. Nothing here is expected to fail.
import { describe, expect, it } from "vitest";
import { getAddress, type Address } from "viem";
import { computeWeights, holderScope, loadHoldings } from "../../src/index.ts";
import { DEAL, PROXY, REWARDS, TREASURY, ZERO } from "../fake.ts";
import { Chain5, ts5 } from "./chain5.ts";

const TOKEN = getAddress("0xF77Ed8624B9b07aC71Bdc5FF92832539f9707Ba3");
const WRAPPED = getAddress("0x00000000000000000000000000000000000077a9");
const addr = (n: number) => getAddress(`0x${n.toString(16).padStart(40, "0")}`);
const HOLDERS = [addr(0xa1), addr(0xb2), addr(0xc3), addr(0xd4)];
// Accounts that hold either form without being holders, by the deal's rules.
const NOT_HOLDERS = [TREASURY, PROXY, DEAL, REWARDS];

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

/** A random life of a token and its wrapper; returns the chain and, per block, every account's token + wrapped. */
function randomLife(seed: number, blocks = 260) {
  const rand = rng(seed);
  const chain = new Chain5("token", TOKEN, WRAPPED);
  const token = new Map<Address, bigint>();
  const wrapped = new Map<Address, bigint>();
  const everyone = [...HOLDERS, ...NOT_HOLDERS];
  const pick = <T,>(list: T[]) => list[Math.floor(rand() * list.length)]!;
  const part = (of: bigint) => 1n + BigInt(Math.floor(rand() * Number(of)));
  const add = (m: Map<Address, bigint>, who: Address, v: bigint) => m.set(who, (m.get(who) ?? 0n) + v);
  const snapshots: Map<Address, bigint>[] = [];
  let wraps = 0;

  for (let b = 40; b <= blocks; b++) {
    const n = rand() < 0.5 ? 0 : 1 + Math.floor(rand() * 3);
    for (let k = 0; k < n; k++) {
      const who = pick(everyone), other = pick(everyone);
      const r = rand();
      const t = token.get(who) ?? 0n, w = wrapped.get(who) ?? 0n;
      if (r < 0.2 || (t === 0n && w === 0n)) {
        const v = BigInt(1 + Math.floor(rand() * 1000));
        chain.move(TOKEN, b, ZERO, who, v); // launch, vesting release
        add(token, who, v);
      } else if (r < 0.4 && t > 0n) {
        const v = part(t);
        chain.move(TOKEN, b, who, other, v); // a transfer of the token; who === other happens
        add(token, who, -v), add(token, other, v);
      } else if (r < 0.6 && t > 0n) {
        const v = part(t), to = rand() < 0.7 ? who : other; // wrap, or wrapTo somebody else
        chain.move(TOKEN, b, who, WRAPPED, v).move(WRAPPED, b, ZERO, to, v);
        add(token, who, -v), add(wrapped, to, v);
        wraps++;
      } else if (r < 0.8 && w > 0n) {
        const v = part(w), to = rand() < 0.7 ? who : other; // unwrap, or unwrapTo somebody else
        chain.move(WRAPPED, b, who, ZERO, v).move(TOKEN, b, WRAPPED, to, v);
        add(wrapped, who, -v), add(token, to, v);
        wraps++;
      } else if (w > 0n) {
        const v = part(w);
        chain.move(WRAPPED, b, who, other, v); // a transfer of the wrapped token
        add(wrapped, who, -v), add(wrapped, other, v);
      } else if (t > 0n) {
        const v = part(t);
        chain.move(TOKEN, b, who, ZERO, v); // a burn
        add(token, who, -v);
      }
    }
    const held = new Map<Address, bigint>();
    for (const who of everyone) held.set(who, (token.get(who) ?? 0n) + (wrapped.get(who) ?? 0n));
    snapshots[b] = held;
  }
  return { chain, snapshots, wraps };
}

describe("AUDIT token + wrapped, on five blocks per second", () => {
  it("weighs every holder by token + wrapped at the end of each second, on 150 random lives; nothing twice, nothing lost", async () => {
    let compared = 0, wrapsSeen = 0;
    for (let seed = 1; seed <= 150; seed++) {
      const { chain, snapshots, wraps } = randomLife(seed);
      const rand = rng(seed * 2654435761);
      const fromBlock = 60 + Math.floor(rand() * 80);
      const toBlock = fromBlock + 20 + Math.floor(rand() * 100);
      const window = { fromBlock: BigInt(fromBlock), toBlock: BigInt(toBlock), start: ts5(fromBlock), end: ts5(toBlock + 1) };
      if (window.end <= window.start) continue;

      const client = chain.client();
      const scope = await holderScope(client, TOKEN, DEAL, REWARDS, window.toBlock);
      expect(scope.heldAs).toEqual([WRAPPED]);
      const transfers = await loadHoldings(client, chain.loadTransfers, [TOKEN, ...scope.heldAs], window.toBlock, window.fromBlock);
      const got = computeWeights(transfers, window, scope.excluded);

      // The model: for each second of the window, the holding after the last block that carries that second.
      const want = new Map<Address, bigint>();
      for (let s = window.start; s < window.end; s++) {
        // Blocks 5(s-900) .. 5(s-900)+4 carry second s; the state after the last of them that is not past toBlock.
        const last = Math.min(5 * (s - 900) + 4, toBlock);
        const held = snapshots[Math.max(last, 40)] ?? new Map<Address, bigint>();
        for (const who of HOLDERS) {
          const v = held.get(who) ?? 0n;
          if (v > 0n) want.set(who, (want.get(who) ?? 0n) + v);
        }
      }
      expect(Object.fromEntries(got.byAccount), `seed ${seed} ${fromBlock}..${toBlock}`).toEqual(Object.fromEntries(want));
      // No account the deal leaves out, and never the wrapper, weighs anything.
      for (const out of [...NOT_HOLDERS, WRAPPED, TOKEN, ZERO]) expect(got.byAccount.has(out)).toBe(false);
      compared++;
      wrapsSeen += wraps;
    }
    expect(compared).toBeGreaterThan(120);
    console.log(`  ${compared} random token deals compared with the model; ${wrapsSeen} wraps and unwraps among their transfers`);
  });

  it("a holder who wraps and unwraps over and over weighs exactly what one who never did weighs", async () => {
    const A = HOLDERS[0]!, B = HOLDERS[1]!;
    const chain = new Chain5("token", TOKEN, WRAPPED).move(TOKEN, 50, ZERO, A, 1_000n).move(TOKEN, 51, ZERO, B, 1_000n);
    // Alice wraps everything and unwraps it again, in consecutive blocks, in the same block, across seconds.
    for (let b = 100; b < 195; b += 3) {
      chain.move(TOKEN, b, A, WRAPPED, 1_000n).move(WRAPPED, b, ZERO, A, 1_000n);
      const back = b % 2 === 0 ? b : b + 1;
      chain.move(WRAPPED, back, A, ZERO, 1_000n).move(TOKEN, back, WRAPPED, A, 1_000n);
    }
    const window = { fromBlock: 100n, toBlock: 199n, start: ts5(100), end: ts5(200) };
    const client = chain.client();
    const scope = await holderScope(client, TOKEN, DEAL, REWARDS, 199n);
    const transfers = await loadHoldings(client, chain.loadTransfers, [TOKEN, ...scope.heldAs], 199n, 100n);
    const w = computeWeights(transfers, window, scope.excluded);
    expect(w.byAccount.get(A)).toBe(1_000n * 20n);
    expect(w.byAccount.get(B)).toBe(1_000n * 20n);
    expect(w.total).toBe(2_000n * 20n);
  });
});
