// An epoch file holds at most 200,000 allocations (EPOCH_LIMITS), and an allocation is one
// (holder, reward token) pair: the limit is reached by holders x tokens. The audit of 2026-11
// found that `buildEpoch` wrote files past it, which nothing after it would take, and that
// there was no smallest payout: a holding of a few wei made a leaf, so a few cents of dust
// accounts could stop a deal's rewards for good. Now the build refuses, and says the way out.
import { describe, expect, it } from "vitest";
import { getAddress, type Address, type PublicClient } from "viem";
import { buildEpoch, checkEpochFile, EPOCH_LIMITS, rebuildEpoch, recomputeEpoch } from "../../src/index.ts";
import { FakeChain, REWARDS, ZERO } from "../fake.ts";

const INDEX = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const WHALE = getAddress("0x00000000000000000000000000000000000a11ce");
const account = (n: number) => getAddress(`0x${(0x1000_0000 + n).toString(16).padStart(40, "0")}`);
const rewardToken = (n: number) => getAddress(`0x${(0x7000_0000 + n).toString(16).padStart(40, "0")}`);

/** The fake chain answers `balanceOf` by replaying the history; for thousands of holders, look it up instead. */
function fastBalances(chain: FakeChain, balances: Map<Address, bigint>): PublicClient {
  const inner = chain.client() as unknown as { readContract: (call: { functionName: string; args?: readonly unknown[] }) => Promise<unknown> };
  const read = inner.readContract;
  inner.readContract = async (call) => {
    if (call.functionName === "balanceOf" && call.args?.[0] !== ZERO) return balances.get(call.args?.[0] as Address) ?? 0n;
    return read(call);
  };
  return inner as unknown as PublicClient;
}

describe("the 200,000-allocation limit, and the smallest payout that keeps an epoch under it", () => {
  it(
    "dust holders x reward tokens past the limit: the build refuses; with a smallest payout it builds, verifies and rebuilds",
    async () => {
      // One real holder with a million tokens (18 decimals), and 12,501 accounts holding 100 WEI each.
      const DUST = 12_501;
      const chain = new FakeChain("index", INDEX).move(INDEX, 50, ZERO, WHALE, 10n ** 24n);
      const balances = new Map<Address, bigint>([[WHALE, 10n ** 24n]]);
      for (let n = 0; n < DUST; n++) {
        chain.move(INDEX, 60, ZERO, account(n), 100n);
        balances.set(account(n), 100n);
      }
      chain.budget = 10n ** 30n;
      // Sixteen reward tokens, the most an epoch takes, 25,000 (18 decimals) of each.
      const total = 25_000n * 10n ** 18n;
      const totals = Array.from({ length: 16 }, (_, n) => ({ token: rewardToken(n), total }));
      const client = fastBalances(chain, balances);
      const input = { client, rewards: REWARDS, loadTransfers: chain.loadTransfers, totals, toBlock: 199n };

      // Every dust account would be a leaf in every token: 100 wei of 1e24 earns 2 units of 2.5e22.
      await expect(buildEpoch(input)).rejects.toThrow(/would pay 200032 allocations \(12502 holders, 16 tokens\), and a file holds 200000: name a smallest payout/);

      // A smallest payout of a thousand units of each token: nobody would send a claim for less.
      const floors = totals.map((t) => ({ token: t.token, least: 1_000n }));
      const file = await buildEpoch({ ...input, floors });
      expect(file.holders).toBe(DUST + 1);
      expect(file.allocations.length).toBe(16);
      expect(file.allocations.every((a) => a.account === WHALE)).toBe(true);
      // What fell under the floor is not set aside: it stays in the budget for a later epoch.
      const dust = 2n * BigInt(DUST);
      expect(file.totals[0]!.total).toBe((total - dust).toString());
      expect(file.floors![0]).toEqual({ token: rewardToken(0), least: "1000", of: total.toString() });
      // The whale gets its own share of the whole, no more.
      expect(BigInt(file.allocations[0]!.amount)).toBeLessThanOrEqual(total - dust);
      expect(() => checkEpochFile(JSON.parse(JSON.stringify(file)))).not.toThrow();

      // Whoever verifies works the same split out from the file's floors, and is told what they leave unpaid.
      const verdict = await recomputeEpoch(file, client, chain.loadTransfers, { rewards: REWARDS, minSeconds: 0 });
      expect(verdict).toMatchObject({ matches: true, problems: [] });
      expect(verdict.unpaid.accounts).toBe(DUST);
      expect(verdict.unpaid.share).toBeLessThan(10n ** 6n); // a millionth of a millionth of the weight

      // A file that sets the whole total aside all the same does not verify.
      const greedy = { ...file, totals: file.totals.map((t) => ({ ...t, total: total.toString() })) };
      const refused = await recomputeEpoch(greedy, client, chain.loadTransfers, { rewards: REWARDS, minSeconds: 0 });
      expect(refused.problems.join(" ")).toMatch(/sets other amounts aside than its totals and smallest payouts come to/);

      // Published, it is rebuilt from the chain and its floors.
      chain.epochs.push({
        root: file.root,
        fromBlock: BigInt(file.fromBlock),
        toBlock: BigInt(file.toBlock),
        claimableAt: 1_000n,
        cancelled: false,
        tokens: file.totals.map((t) => t.token),
        totals: file.totals.map((t) => BigInt(t.total)),
      });
      const rebuilt = await rebuildEpoch({
        client,
        rewards: REWARDS,
        epochId: 1n,
        loadTransfers: chain.loadTransfers,
        floors: file.floors!.map((f) => ({ token: f.token, least: BigInt(f.least), of: BigInt(f.of) })),
      });
      expect(rebuilt.matches).toBe(true);
      // Without the floors the same epoch cannot be told from one that paid the dust.
      await expect(rebuildEpoch({ client, rewards: REWARDS, epochId: 1n, loadTransfers: chain.loadTransfers })).rejects.toThrow(/name a smallest payout/);
    },
    180_000,
  );

  it("a smallest payout that leaves real holders out has to be accepted by whoever verifies", async () => {
    // Alice holds 90, Bob 10. A floor of 200 units of a 1,000-unit epoch leaves Bob's 100 unpaid: a tenth of the weight.
    const BOB = account(1);
    const chain = new FakeChain("index", INDEX).move(INDEX, 50, ZERO, WHALE, 90n).move(INDEX, 51, ZERO, BOB, 10n);
    const token = rewardToken(0);
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token, total: 1_000n }],
      floors: [{ token, least: 200n }],
      toBlock: 199n,
    });
    expect(file.allocations).toEqual([{ account: WHALE, token, amount: "900" }]);
    expect(file.totals).toEqual([{ token, total: "900" }]);

    const verdict = await recomputeEpoch(file, chain.client(), chain.loadTransfers, { rewards: REWARDS, minSeconds: 0 });
    expect(verdict).toMatchObject({ matches: false, rootMatches: true, unpaid: { accounts: 1, share: 10n ** 17n } });
    expect(verdict.problems.join(" ")).toMatch(/leave 1 holders with 10% of the epoch's weight unpaid/);
    const accepted = await recomputeEpoch(file, chain.client(), chain.loadTransfers, { rewards: REWARDS, minSeconds: 0, maxUnpaidShare: 2n * 10n ** 17n });
    expect(accepted.matches).toBe(true);

    // And one nobody's share reaches is no epoch at all.
    await expect(
      buildEpoch({
        client: chain.client(),
        rewards: REWARDS,
        loadTransfers: chain.loadTransfers,
        totals: [{ token, total: 1_000n }],
        floors: [{ token, least: 5_000n }],
        toBlock: 199n,
      }),
    ).rejects.toThrow(/no holder's share reaches the smallest payout/);
  });

  it("fixed: the build holds its own output to the limits of a file: exclusions, the uri, the totals", async () => {
    const chain = new FakeChain("index", INDEX).move(INDEX, 50, ZERO, WHALE, 10n ** 24n);
    const input = { client: chain.client(), rewards: REWARDS, loadTransfers: chain.loadTransfers, toBlock: 199n };
    const one = [{ token: rewardToken(0), total: 1_000n }];
    await expect(buildEpoch({ ...input, totals: one, exclude: Array.from({ length: 1_001 }, (_, n) => account(n)) })).rejects.toThrow(
      /excluded is not a list of at most 1000/,
    );
    expect(EPOCH_LIMITS.excluded).toBe(1_000);
    await expect(buildEpoch({ ...input, totals: one, uri: `https://example.org/${"x".repeat(2_100)}/{root}` })).rejects.toThrow(
      /uri is not a short line of text/,
    );
    await expect(buildEpoch({ ...input, totals: [] })).rejects.toThrow(/one to 16 tokens/);
    await expect(buildEpoch({ ...input, totals: [...one, ...one] })).rejects.toThrow(/appears twice/);
    await expect(buildEpoch({ ...input, totals: [{ token: rewardToken(0), total: 0n }] })).rejects.toThrow(/above zero/);
    await expect(buildEpoch({ ...input, totals: Array.from({ length: 17 }, (_, n) => ({ token: rewardToken(n), total: 1n })) })).rejects.toThrow(
      /one to 16 tokens/,
    );
  });
});
