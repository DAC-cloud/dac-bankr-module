// AUDIT: checkEpochFile on thousands of damaged files. Whatever it lets through must be a file whose
// allocations hash to its root, stay within its totals, and name each (account, token) once.
// Nothing here is expected to fail.
import { describe, expect, it } from "vitest";
import { getAddress, type Address, type Hex } from "viem";
import { allocationsOf, buildEpoch, buildTree, checkEpochFile, BASE_MAINNET, type EpochFile } from "../../src/index.ts";
import { FakeChain, REWARDS, ZERO } from "../fake.ts";

const INDEX = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const USDC = getAddress(BASE_MAINNET.usdc);
const MAIN = getAddress("0x1111111111111111111111111111111111111111");
const addr = (n: number) => getAddress(`0x${n.toString(16).padStart(40, "0")}`);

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

describe("AUDIT checkEpochFile under damage", () => {
  it("lets nothing through that is not consistent with itself (4,000 mutations of a two-token file)", async () => {
    const chain = new FakeChain("index", INDEX);
    for (let n = 1; n <= 7; n++) chain.move(INDEX, 40 + n, ZERO, addr(0xa0 + n), BigInt(n * 13));
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }, { token: MAIN, total: 777_777n }],
      toBlock: 199n,
    });
    expect(checkEpochFile(file)).toEqual(file);

    const junk: unknown[] = [null, undefined, 0, -1, 1.5, "", "0", "1", "0x", "abc", [], {}, true, "9".repeat(80), 2 ** 53, "0x" + "f".repeat(40), "0x" + "F".repeat(40), { amount: "1" }, [["a"]], "1e3", " 5", "5 "];
    const rand = rng(20261121);
    const pick = <T,>(list: T[]) => list[Math.floor(rand() * list.length)]!;
    let accepted = 0, refused = 0;

    for (let i = 0; i < 4_000; i++) {
      const copy = structuredClone(file) as unknown as Record<string, any>;
      const kind = Math.floor(rand() * 9);
      if (kind === 0) copy[pick(Object.keys(copy))] = pick(junk);
      else if (kind === 1) copy.allocations[Math.floor(rand() * copy.allocations.length)][pick(["account", "token", "amount"])] = pick(junk);
      else if (kind === 2) copy.allocations.push(structuredClone(pick(copy.allocations))); // one pair twice
      else if (kind === 3) copy.allocations[Math.floor(rand() * copy.allocations.length)].amount = String(Math.floor(rand() * 2_000_000));
      else if (kind === 4) copy.totals[Math.floor(rand() * copy.totals.length)].total = String(Math.floor(rand() * 1_000));
      else if (kind === 5) copy.allocations.splice(Math.floor(rand() * copy.allocations.length), 1);
      else if (kind === 6) copy.allocations[Math.floor(rand() * copy.allocations.length)].account = pick([addr(0xa1), addr(0xa1).toLowerCase(), addr(0xff)]);
      else if (kind === 7) copy.totals.push(pick([{ token: USDC, total: "5" }, { token: addr(0xee), total: "5" }, pick(junk)]));
      else delete copy[pick(Object.keys(copy))];

      let out: EpochFile;
      try {
        out = checkEpochFile(copy);
      } catch (error) {
        expect(error).toBeInstanceOf(Error); // never a TypeError from reading into junk
        expect(error).not.toBeInstanceOf(TypeError);
        refused++;
        continue;
      }
      accepted++;
      const allocations = allocationsOf(out);
      expect(buildTree(allocations).root.toLowerCase()).toBe(out.root.toLowerCase());
      const sums = new Map<Address, bigint>();
      const seen = new Set<string>();
      for (const a of allocations) {
        expect(a.amount > 0n).toBe(true);
        expect(seen.has(`${a.account}:${a.token}`)).toBe(false);
        seen.add(`${a.account}:${a.token}`);
        sums.set(a.token, (sums.get(a.token) ?? 0n) + a.amount);
      }
      const totals = new Map(out.totals.map((t) => [t.token, BigInt(t.total)]));
      expect(totals.size).toBe(out.totals.length);
      for (const [token, sum] of sums) expect(sum <= (totals.get(token) ?? -1n)).toBe(true);
      expect(/^0x[0-9a-fA-F]{64}$/.test(out.root)).toBe(true);
      expect(BigInt(out.fromBlock) <= BigInt(out.toBlock)).toBe(true);
    }
    // Most damage is refused; what is accepted are the harmless changes (a spare total, another uri, holders, ...).
    expect(refused).toBeGreaterThan(2_500);
    expect(accepted).toBeGreaterThan(100);
    console.log(`  ${refused} damaged files refused, ${accepted} accepted and found consistent`);
  });

  it("a root of the wrong length, case or type is refused before anything is hashed", () => {
    for (const root of ["0x" + "ab".repeat(31), "0x" + "ab".repeat(33), "ab".repeat(32), 5, null, "0x" + "zz".repeat(32)] as unknown[]) {
      expect(() => checkEpochFile({ version: 1, root, uri: "", totals: [], allocations: [], excluded: [] })).toThrow(/root is not a 32-byte hex value/);
    }
    const upper = ("0x" + "AB".repeat(32)) as Hex;
    expect(() => checkEpochFile({ version: 1, root: upper, uri: "", totals: [], allocations: [], excluded: [] })).not.toThrow(/root is not/);
  });
});
