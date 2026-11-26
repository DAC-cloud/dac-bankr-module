// AUDIT: the whole pipeline (buildEpoch -> recomputeEpoch -> rebuildEpoch) on a chain with
// Base's real clock: five blocks per timestamp second. The repository's own tests run it on
// a chain with one block per second only (test/fake.ts), so none of this was exercised.
import { describe, expect, it } from "vitest";
import { getAddress, type Address } from "viem";
import { BASE_MAINNET, buildEpoch, checkEpochFile, computeWeights, rebuildEpoch, recomputeEpoch } from "../../src/index.ts";
import { REWARDS, ZERO } from "../fake.ts";
import { Chain5, publish, ts5 } from "./chain5.ts";

const INDEX = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const USDC = getAddress(BASE_MAINNET.usdc);
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const BOB = getAddress("0x0000000000000000000000000000000000000b0b");
const CAROL = getAddress("0x00000000000000000000000000000000000ca401");

const build = (chain: Chain5, toBlock: bigint, total = 1_000n) =>
  buildEpoch({ client: chain.client(), rewards: REWARDS, loadTransfers: chain.loadTransfers, totals: [{ token: USDC, total }], toBlock });

/** Alice and Bob hold 100 each from before; inside the range they trade in blocks that share seconds. */
const busy = () =>
  new Chain5("index", INDEX)
    .move(INDEX, 50, ZERO, ALICE, 100n)
    .move(INDEX, 51, ZERO, BOB, 100n)
    .move(INDEX, 131, ALICE, CAROL, 40n) // second 926
    .move(INDEX, 201, BOB, CAROL, 60n) // second 940: block 201 of 200..204
    .move(INDEX, 203, CAROL, ALICE, 10n) // second 940 too, two blocks later
    .move(INDEX, 244, ALICE, BOB, 5n); // second 948, its last block

const verify: typeof recomputeEpoch = (file, client, loadTransfers, options = {}) =>
  recomputeEpoch(file, client, loadTransfers, { minSeconds: 0, ...options });

describe("AUDIT five blocks per second, end to end", () => {
  it("the fake clock is Base's: five blocks to a second", () => {
    expect([100, 101, 102, 103, 104, 105].map(ts5)).toEqual([920, 920, 920, 920, 920, 921]);
  });

  it("builds and verifies two consecutive epochs whose boundary falls inside a second, with no weight lost or repeated", async () => {
    // Epoch 1 = blocks 100..202, epoch 2 = blocks 203..249. Blocks 200..204 all carry second 940.
    const chain = busy();
    const first = await build(chain, 202n);
    expect([first.windowStart, first.windowEnd]).toEqual([920, 940]);
    expect((await verify(first, chain.client(), chain.loadTransfers)).matches).toBe(true);
    publish(chain, first);

    const second = await build(chain, 249n);
    expect(second.fromBlock).toBe("203");
    expect([second.windowStart, second.windowEnd]).toEqual([940, 950]); // starts in the second the first one ended in
    expect((await verify(second, chain.client(), chain.loadTransfers)).matches).toBe(true);
    // The first file still verifies against its own epoch.
    expect((await verify(first, chain.client(), chain.loadTransfers)).matches).toBe(true);

    // One epoch over both ranges, on a chain where the first was never published.
    const whole = await build(busy(), 249n);
    expect([whole.windowStart, whole.windowEnd]).toEqual([920, 950]);
    expect(BigInt(first.totalWeight) + BigInt(second.totalWeight)).toBe(BigInt(whole.totalWeight));

    // Account by account as well.
    const transfers = await chain.loadTransfers(INDEX, 249n);
    const w = (from: bigint, to: bigint) =>
      computeWeights(transfers, { fromBlock: from, toBlock: to, start: ts5(from), end: ts5(to + 1n) }, first.excluded).byAccount;
    const [w1, w2, both] = [w(100n, 202n), w(203n, 249n), w(100n, 249n)];
    for (const who of [ALICE, BOB, CAROL]) expect((w1.get(who) ?? 0n) + (w2.get(who) ?? 0n), who).toBe(both.get(who) ?? 0n);
  });

  it("does not count, in an epoch, what happens in its last blocks when they share a second with the next block", async () => {
    // Block 201 is inside epoch 1 (100..202) by number; Bob gives Carol 60 there.
    const chain = busy();
    const first = await build(chain, 202n);
    const paid = Object.fromEntries(first.allocations.map((a) => [a.account, a.amount]));
    // Seconds 920..939 (20 s). Alice: 100 x 6 + 60 x 14 = 1440. Bob: 100 x 20 = 2000. Carol: 40 x 14 = 560.
    expect(first.totalWeight).toBe("4000");
    expect(paid).toEqual({ [ALICE]: "360", [BOB]: "500", [CAROL]: "140" });
    // Had block 201's transfer counted from block 201 (2 of the epoch's 103 blocks), Bob would weigh less.
    // It counts from second 940, which is epoch 2's: Bob's 60 are Carol's for all of that second there.
    publish(chain, first);
    const second = await build(chain, 249n);
    const paid2 = Object.fromEntries(second.allocations.map((a) => [a.account, a.amount]));
    // Seconds 940..949 (10 s). Alice: 70 x 8 + 65 x 2 = 690. Bob: 40 x 8 + 45 x 2 = 410. Carol: 90 x 10 = 900.
    expect(second.totalWeight).toBe("2000");
    expect(paid2).toEqual({ [ALICE]: "345", [BOB]: "205", [CAROL]: "450" });
  });

  it("the same epoch file content comes out for five different last blocks", async () => {
    const roots = new Set<string>();
    for (const toBlock of [199n, 200n, 201n, 202n, 203n]) {
      const file = await build(busy(), toBlock);
      expect([file.windowStart, file.windowEnd]).toEqual([920, 940]);
      roots.add(file.root);
    }
    // Blocks 201 and 203 hold transfers; they change nothing while toBlock + 1 still carries second 940.
    expect(roots.size).toBe(1);
  });

  it("cannot build, verify or rebuild a range the contract accepts when all its blocks carry one second", async () => {
    // Blocks 100..103 and block 104 all carry second 920: the window is [920, 920).
    const chain = busy();
    await expect(build(chain, 103n)).rejects.toThrow(/covers no time/);
    // One block more ends the second, and the same holders are paid for one second.
    const oneSecond = await build(chain, 104n);
    expect([oneSecond.windowStart, oneSecond.windowEnd]).toEqual([920, 921]);

    // The contract has no such rule (IndexHolderRewards.sol:172): an epoch for blocks 100..103 can be published,
    // by the agents or by the DAC's message. Say it was, with any root and any totals.
    // (A file cannot even state such a window; this one states the second it was built for.)
    const published = { ...oneSecond, toBlock: "103" };
    publish(chain, published);
    // `epoch verify` gives its verdict on it now, where it used to throw: nobody can say who held what in no time.
    const verdict = await verify(published, chain.client(), chain.loadTransfers);
    expect(verdict).toMatchObject({ matches: false, root: null });
    expect(verdict.problems.join(" ")).toMatch(/covers no time/);
    // And `epoch rebuild` cannot recover its file.
    await expect(rebuildEpoch({ client: chain.client(), rewards: REWARDS, epochId: 1n, loadTransfers: chain.loadTransfers })).rejects.toThrow(
      /covers no time/,
    );
    expect(() => checkEpochFile({ ...published, windowEnd: 920 })).toThrow(/window ends before it starts/);
  });

  it("a one-block range is an epoch only when the block is the last of its second (1 time in 5)", async () => {
    let built = 0;
    for (let b = 100; b < 110; b++) {
      const chain = busy();
      chain.nextFromBlock = BigInt(b);
      await build(chain, BigInt(b)).then(
        (file) => {
          built++;
          expect(file.windowEnd - file.windowStart).toBe(1);
          expect(b % 5).toBe(4);
        },
        (error: Error) => expect(error.message).toMatch(/covers no time/),
      );
    }
    expect(built).toBe(2);
  });

  it("a holder who is there only for the last block of each second is paid like one who never left", async () => {
    // Alice holds 1000 all along. Bob holds 1000 during blocks 104, 109, 114, ... only (in at 5k+4, out at 5k+5).
    const chain = new Chain5("index", INDEX).move(INDEX, 50, ZERO, ALICE, 1_000n);
    for (let b = 104; b <= 199; b += 5) {
      chain.move(INDEX, b, ZERO, BOB, 1_000n);
      chain.move(INDEX, b + 1, BOB, ZERO, 1_000n);
    }
    const file = await build(chain, 199n);
    const paid = Object.fromEntries(file.allocations.map((a) => [a.account, a.amount]));
    // Bob held in 20 blocks of 100 (4 s of 20 s) and is paid half of the epoch.
    expect(paid).toEqual({ [ALICE]: "500", [BOB]: "500" });
    expect((await verify(file, chain.client(), chain.loadTransfers)).matches).toBe(true);
  });

  it("a holder who is there for four blocks of every five, but never at a second's last block, is paid nothing", async () => {
    // Bob holds 1000 during blocks 5k..5k+3 of every second (in at 5k, out at 5k+4).
    const chain = new Chain5("index", INDEX).move(INDEX, 50, ZERO, ALICE, 1_000n);
    for (let b = 100; b <= 195; b += 5) {
      chain.move(INDEX, b, ZERO, BOB, 1_000n);
      chain.move(INDEX, b + 4, BOB, ZERO, 1_000n);
    }
    const file = await build(chain, 199n);
    expect(file.allocations).toEqual([{ account: ALICE, token: USDC, amount: "1000" }]);
  });
});

export type { Address };
