// What `recomputeEpoch` (the engine of `epoch verify`) holds a file to beyond its root: found missing by the audit of 2026-11.
import { describe, expect, it } from "vitest";
import { getAddress, type Address } from "viem";
import { BASE_MAINNET, buildEpoch, checkEpochFile, largestPayees, recomputeEpoch } from "../../src/index.ts";
import { FakeChain, REWARDS, ZERO } from "../fake.ts";
import { Chain5, publish, ts5 } from "./chain5.ts";

const INDEX = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const USDC = getAddress(BASE_MAINNET.usdc);
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const BOB = getAddress("0x0000000000000000000000000000000000000b0b");
const MALLORY = getAddress("0x00000000000000000000000000000000000ba11d");

const paid = (file: { allocations: { account: Address; amount: string }[] }) => Object.fromEntries(file.allocations.map((a) => [a.account, a.amount]));
const indexChain = () => new FakeChain("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n).move(INDEX, 51, ZERO, BOB, 100n);

const verify: typeof recomputeEpoch = (file, client, loadTransfers, options = {}) =>
  recomputeEpoch(file, client, loadTransfers, { minSeconds: 0, ...options });

describe("VERIFIED also says something about the range", () => {
  it("a one-second epoch that carries the whole budget is refused, unless whoever verifies accepts so short a one", async () => {
    // Base's clock. Alice has held 100 since long before. The budget is 1,000,000.
    // Mallory, one of the deal's agents, buys 900 in block 204 (the last block of second 940)
    // and sells them in block 205 (the first block of second 941): 0.2 s, one block boundary.
    const chain = new Chain5("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n);
    chain.move(INDEX, 204, ZERO, MALLORY, 900n).move(INDEX, 205, MALLORY, ZERO, 900n);
    chain.finalized = 260n;
    const totals = (total: bigint) => [{ token: USDC, total }];
    const input = { client: chain.client(), rewards: REWARDS, loadTransfers: chain.loadTransfers };

    // Epoch 1: everything up to block 203, for next to nothing.
    const first = await buildEpoch({ ...input, totals: totals(100n), toBlock: 203n });
    publish(chain, first);

    // Epoch 2: block 204 alone, one second of time, for the rest of the budget.
    const second = await buildEpoch({ ...input, totals: totals(999_900n), toBlock: 204n });
    expect([second.fromBlock, second.toBlock, second.windowEnd - second.windowStart]).toEqual(["204", "204", 1]);
    expect(paid(second)).toEqual({ [ALICE]: "99990", [MALLORY]: "899910" });
    expect(ts5(204)).toBe(940);

    // The root is the right one for that second, and the verdict says what the second is.
    const verdict = await recomputeEpoch(second, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(verdict).toMatchObject({ matches: false, rootMatches: true, seconds: 1 });
    expect(verdict.problems.join(" ")).toMatch(/covers 1 s, less than the 3600 s/);
    // And who it pays most, for anybody to see.
    expect((await largestPayees(chain.client(), second, 1))[0]).toMatchObject({ account: MALLORY, bps: 9000 });

    // An epoch that short is somebody's explicit choice.
    expect((await recomputeEpoch(second, chain.client(), chain.loadTransfers, { rewards: REWARDS, minSeconds: 1 })).matches).toBe(true);
  });

  it("how the budget is spread over consecutive epochs is not something a file can be held to: the verdict gives the length", async () => {
    // Alice held through blocks 100..199, then sold to Bob. The first epoch pays that stretch 1 unit,
    // the second pays the next stretch the whole budget. Both are right for their totals; what a
    // reader gets is each epoch's length and its largest payees, and the totals are the agents' vote.
    const chain = new FakeChain("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n).move(INDEX, 200, ALICE, BOB, 100n);
    chain.head = 400n;
    chain.finalized = 350n;
    const input = { client: chain.client(), rewards: REWARDS, loadTransfers: chain.loadTransfers };
    const first = await buildEpoch({ ...input, totals: [{ token: USDC, total: 1n }], toBlock: 199n });
    publish(chain, first);
    const second = await buildEpoch({ ...input, totals: [{ token: USDC, total: 999_999n }], toBlock: 299n });
    expect(paid(first)).toEqual({ [ALICE]: "1" });
    expect(paid(second)).toEqual({ [BOB]: "999999" });
    for (const file of [first, second]) {
      expect(await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS })).toMatchObject({ matches: true, seconds: 100 });
    }
  });
});

describe("an epoch is held to blocks that are final", () => {
  it("a file that ends past the newest final block does not verify yet", async () => {
    const chain = indexChain(); // head 300, the newest final block is 250
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      toBlock: 299n,
    });
    const verdict = await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(verdict).toMatchObject({ matches: false, rootMatches: true });
    expect(verdict.problems.join(" ")).toMatch(/ends at block 299, and the newest final block is 250/);

    // Once its blocks are final, the same file verifies.
    chain.head = 5_000n;
    chain.finalized = 4_000n;
    expect((await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS })).matches).toBe(true);
  });

  it("an RPC that names no final block is said to: the build tells, and so does the verdict", async () => {
    const chain = indexChain();
    chain.finalized = undefined;
    const said: string[] = [];
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      note: (message) => said.push(message),
    });
    // 290 is the fake chain's safe block. On Base (measured) the final block is about 5,400 blocks
    // and 18 minutes behind the head, the safe one about 260 blocks and 52 seconds.
    expect(file.toBlock).toBe("290");
    expect(said.join(" ")).toMatch(/names no final block: the epoch ends at its newest safe block, 290/);

    const verdict = await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(verdict.matches).toBe(true);
    expect(verdict.notes.join(" ")).toMatch(/held to its newest safe block instead/);
  });

  it("an RPC with no word on finality at all: an epoch that ended within the hour does not verify, an older one does", async () => {
    const chain = indexChain();
    const file = await buildEpoch({ client: chain.client(), rewards: REWARDS, loadTransfers: chain.loadTransfers, totals: [{ token: USDC, total: 1_000n }], toBlock: 199n });
    chain.finalized = undefined;
    chain.noSafe = true;
    // The fake chain's blocks are a second apart: block 199 is 101 seconds behind the head.
    const young = await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(young.rootMatches).toBe(true);
    expect(young.matches).toBe(false);
    expect(young.problems.join(" ")).toMatch(/does not say which blocks are final, and the epoch's last block is under an hour old/);
    // An hour on, the same file verifies, and the verdict says what it went by.
    chain.head = 199n + 3_600n;
    const old = await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(old.matches).toBe(true);
    expect(old.notes.join(" ")).toMatch(/over an hour old, which on Base is final/);
  });
});

describe("fields of an epoch file that used to say anything", () => {
  const built = async () => {
    const chain = indexChain();
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      toBlock: 199n,
    });
    return { chain, file };
  };

  it("holders and totalWeight are held to the chain", async () => {
    const { chain, file } = await built();
    const dressed = { ...file, holders: 250_000, totalWeight: "1" };
    expect(() => checkEpochFile(dressed)).not.toThrow();
    const verdict = await verify(dressed, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(verdict.matches).toBe(false);
    expect(verdict.problems.join(" ")).toMatch(/states 250000 holders and a total weight of 1; the chain gives 2 and 20000/);
  });

  it("the allocations listed are held to the root, by the verdict as well as by the file check", async () => {
    const { chain, file } = await built();
    const forged = { ...file, allocations: [{ account: MALLORY, token: USDC, amount: "1000" }] };
    expect(() => checkEpochFile(forged)).toThrow(/hash to/);
    const verdict = await verify(forged, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(verdict.matches).toBe(false);
    expect(verdict.problems.join(" ")).toMatch(/not the ones its root stands for/);
  });

  it("a uri that is not a line of plain text is no epoch file", async () => {
    const { file } = await built();
    expect(() => checkEpochFile({ ...file, uri: "https://files.example/epoch.json" })).not.toThrow();
    for (const uri of ["https://files.example/\u001b[2J", "https://files.example/\u202egnp.exe", "line\nbreak", "nul\u0000"]) {
      expect(() => checkEpochFile({ ...file, uri })).toThrow(/uri is not a short line of text/);
    }
  });
});
