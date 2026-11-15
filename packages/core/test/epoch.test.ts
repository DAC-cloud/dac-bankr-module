import { describe, expect, it } from "vitest";
import { decodeAbiParameters, getAddress, type Address, type Hex } from "viem";
import {
  accountEntries,
  BASE_MAINNET,
  buildEpoch,
  checkEpochFile,
  checkHistory,
  claimTransaction,
  DEAD_ADDRESS,
  defaultExclusions,
  parseEpochFile,
  proposals,
  readEpochs,
  recomputeEpoch,
  TreeCache,
  type EpochFile,
} from "../src/index.ts";
import { DEAL, FakeChain, REWARDS, ZERO } from "./fake.ts";

const INDEX = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const USDC = getAddress(BASE_MAINNET.usdc);
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const BOB = getAddress("0x0000000000000000000000000000000000000b0b");
const CAROL = getAddress("0x00000000000000000000000000000000000ca401");

/** An index held by Alice and Bob in equal parts since before the window. */
const indexChain = () => new FakeChain("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n).move(INDEX, 51, ZERO, BOB, 100n);

const build = (chain: FakeChain, extra: Partial<Parameters<typeof buildEpoch>[0]> = {}) =>
  buildEpoch({
    client: chain.client(),
    rewards: REWARDS,
    loadTransfers: chain.loadTransfers,
    totals: [{ token: USDC, total: 1_000n }],
    toBlock: 199n,
    ...extra,
  });

/** Records `file` as published on the fake chain. */
function publish(chain: FakeChain, file: EpochFile, over: Partial<FakeChain["epochs"][number]> = {}): void {
  chain.epochs.push({
    root: file.root,
    fromBlock: BigInt(file.fromBlock),
    toBlock: BigInt(file.toBlock),
    claimableAt: 1_000n,
    cancelled: false,
    tokens: file.totals.map((t) => t.token),
    totals: file.totals.map((t) => BigInt(t.total)),
    ...over,
  });
  chain.nextFromBlock = BigInt(file.toBlock) + 1n;
}

describe("parseEpochFile", () => {
  it("returns a clean copy: checksummed addresses, nothing it does not know", async () => {
    const file = await build(indexChain());
    const noisy = {
      ...structuredClone(file),
      rewards: file.rewards.toLowerCase(),
      allocations: file.allocations.map((a) => ({ ...a, account: a.account.toLowerCase(), note: "x" })),
      somethingElse: { nested: true },
    };
    expect(parseEpochFile(noisy)).toEqual(file);
    expect(checkEpochFile(noisy)).toEqual(file);
  });

  it("takes amounts as plain decimal strings only", async () => {
    const file = await build(indexChain());
    for (const amount of ["0x1f4", 500, "5e2", "0500", "-1", "", true, ["500"]]) {
      const odd = structuredClone(file) as unknown as { allocations: { amount: unknown }[] };
      odd.allocations[0]!.amount = amount;
      expect(() => parseEpochFile(odd), String(amount)).toThrow(/not a decimal amount/);
    }
  });

  it("refuses what is malformed or out of bounds", async () => {
    const file = await build(indexChain());
    const broken = (change: (f: Record<string, unknown>) => void) => {
      const copy = structuredClone(file) as unknown as Record<string, unknown>;
      change(copy);
      return () => parseEpochFile(copy);
    };
    expect(broken((f) => (f.version = 2))).toThrow(/version/);
    expect(broken((f) => (f.root = "0x1234"))).toThrow(/root/);
    expect(broken((f) => (f.rewards = "nope"))).toThrow(/rewards is not an address/);
    // A mixed-case address whose checksum is wrong is a typo, not an address.
    expect(broken((f) => (f.index = "0x4dA646F0D27bEc4731e92429e5073E89C94585b4"))).toThrow(/index is not an address/);
    expect(broken((f) => (f.totals = [...file.totals, ...file.totals]))).toThrow(/twice/);
    expect(broken((f) => (f.totals = Array.from({ length: 17 }, () => file.totals[0])))).toThrow(/at most 16/);
    expect(broken((f) => (f.fromBlock = "200"))).toThrow(/ends before it starts/);
    expect(broken((f) => (f.windowStart = 1.5))).toThrow(/windowStart/);
    expect(broken((f) => (f.uri = "x".repeat(5_000)))).toThrow(/uri/);
    expect(() => parseEpochFile(null)).toThrow(/not an epoch file/);
    expect(() => parseEpochFile("a string")).toThrow(/not an epoch file/);
  });
});

describe("buildEpoch", () => {
  it("writes the root into the address the file will be published at", async () => {
    const file = await build(indexChain(), { uri: "https://example.org/v1/8453/epochs/{root}" });
    expect(file.uri).toBe(`https://example.org/v1/8453/epochs/${file.root}`);
  });

  it("leaves out burn addresses and Doppler's contracts, which hold an index for others", () => {
    const excluded = defaultExclusions(INDEX, DEAL, REWARDS);
    for (const a of [ZERO, DEAD_ADDRESS, INDEX, DEAL, REWARDS, BASE_MAINNET.poolManager, BASE_MAINNET.hook, BASE_MAINNET.dopplerFees]) {
      expect(excluded).toContain(getAddress(a));
    }
  });
});

describe("the epoch proposal", () => {
  it("names the first block as well as the last", async () => {
    const file = await build(indexChain());
    const [root, fromBlock, toBlock, tokens, totals, uri] = decodeAbiParameters(
      [{ type: "bytes32" }, { type: "uint64" }, { type: "uint64" }, { type: "address[]" }, { type: "uint256[]" }, { type: "string" }],
      proposals.publishEpoch(file).data,
    );
    expect([root, fromBlock, toBlock]).toEqual([file.root, 100n, 199n]);
    expect([tokens, totals, uri]).toEqual([[USDC], [1_000n], ""]);
  });
});

describe("checkHistory", () => {
  it("accepts a history that gives every balance and the whole supply", async () => {
    const chain = indexChain().move(INDEX, 150, ALICE, BOB, 30n).move(INDEX, 160, BOB, ZERO, 10n);
    await expect(checkHistory(chain.client(), INDEX, await chain.loadTransfers(INDEX, 199n), 199n)).resolves.toBeUndefined();
  });

  it("catches a history that starts too late", async () => {
    const chain = indexChain().move(INDEX, 150, ALICE, BOB, 30n);
    const late = (await chain.loadTransfers(INDEX, 199n)).filter((t) => t.blockNumber >= 100n);
    await expect(checkHistory(chain.client(), INDEX, late, 199n)).rejects.toThrow(/incomplete/);
  });

  it("catches a holder the history never mentions", async () => {
    // Carol was funded long ago and has not moved since; the history lost her mint.
    const chain = indexChain().move(INDEX, 10, ZERO, CAROL, 50n);
    const without = (await chain.loadTransfers(INDEX, 199n)).filter((t) => t.to !== CAROL);
    await expect(checkHistory(chain.client(), INDEX, without, 199n)).rejects.toThrow(/accounts for 200 .* the supply is 250/);
  });

  it("catches a history cut short at the end", async () => {
    const chain = indexChain().move(INDEX, 150, ALICE, BOB, 30n).move(INDEX, 190, BOB, CAROL, 5n);
    const cut = (await chain.loadTransfers(INDEX, 199n)).slice(0, -1);
    await expect(checkHistory(chain.client(), INDEX, cut, 199n)).rejects.toThrow(/incomplete/);
  });

  it("copes with a token that keeps what is sent to the zero address", async () => {
    const chain = indexChain().move(INDEX, 150, ALICE, ZERO, 5n);
    chain.keepsAtZero.add(INDEX);
    await expect(checkHistory(chain.client(), INDEX, await chain.loadTransfers(INDEX, 199n), 199n)).resolves.toBeUndefined();
  });

  it("stops an epoch from being built on such a history", async () => {
    const chain = indexChain();
    const loadTransfers = async (token: Address, toBlock: bigint) => (await chain.loadTransfers(token, toBlock)).slice(1);
    await expect(build(chain, { loadTransfers })).rejects.toThrow(/incomplete/);
  });
});

describe("recomputeEpoch", () => {
  it("confirms an honest file, before and after it is published", async () => {
    const chain = indexChain();
    const file = await build(chain);
    let result = await recomputeEpoch(file, chain.client(), chain.loadTransfers);
    expect(result).toMatchObject({ matches: true, rootMatches: true, problems: [], extraExclusions: [] });

    publish(chain, file);
    result = await recomputeEpoch(file, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(true);
    expect(result.published).toHaveLength(1);
  });

  it("does not take the builder's word for who is left out", async () => {
    const chain = indexChain();
    // Bob is dropped, so Alice is paid everything. The file is consistent with itself.
    const file = await build(chain, { exclude: [BOB] });
    expect(file.allocations).toEqual([{ account: ALICE, token: USDC, amount: "1000" }]);
    expect(() => checkEpochFile(file)).not.toThrow();

    const result = await recomputeEpoch(file, chain.client(), chain.loadTransfers);
    expect(result.rootMatches).toBe(true); // the arithmetic is right...
    expect(result.matches).toBe(false); // ...for a holder set nobody agreed to
    expect(result.extraExclusions).toEqual([BOB]);
    expect(result.problems.join(" ")).toMatch(new RegExp(`leaves out ${BOB}`));

    // Somebody who knows why Bob is left out says so by name.
    const accepted = await recomputeEpoch(file, chain.client(), chain.loadTransfers, { acceptExclusions: [BOB] });
    expect(accepted.matches).toBe(true);
  });

  it("notices an address the deal's rules leave out being paid", async () => {
    const chain = indexChain().move(INDEX, 60, ZERO, getAddress(BASE_MAINNET.poolManager), 800n);
    const file = await build(chain);
    const generous = { ...file, excluded: file.excluded.filter((a) => a !== getAddress(BASE_MAINNET.poolManager)) };

    const result = await recomputeEpoch(generous, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(false);
    expect(result.problems.join(" ")).toMatch(/counts .* as holders/);
  });

  it("reads the token and its other forms from the deal, not from the file", async () => {
    const wrapped = getAddress("0x00000000000000000000000000000000000077a9");
    const chain = new FakeChain("token", INDEX, wrapped)
      .move(INDEX, 50, ZERO, ALICE, 100n)
      .move(INDEX, 51, ZERO, BOB, 100n)
      .move(INDEX, 120, ALICE, wrapped, 100n)
      .move(wrapped, 120, ZERO, ALICE, 100n);
    const file = await build(chain);

    const { heldAs: _, ...unwrapped } = file;
    let result = await recomputeEpoch(unwrapped, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(false);
    expect(result.problems.join(" ")).toMatch(/other forms of the token/);

    result = await recomputeEpoch({ ...file, index: USDC }, chain.client(), chain.loadTransfers);
    expect(result.problems.join(" ")).toMatch(/pays the holders of/);
  });

  it("holds an unpublished file to the block the next epoch starts at", async () => {
    const chain = indexChain();
    const file = await build(chain);
    chain.nextFromBlock = 150n; // an earlier epoch was published meanwhile

    const result = await recomputeEpoch(file, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(false);
    expect(result.problems.join(" ")).toMatch(/has to start at block 150, the file starts at 100/);
  });

  it("holds a published file to the range and the totals on record", async () => {
    const chain = indexChain();
    const file = await build(chain);

    publish(chain, file, { fromBlock: 90n });
    let result = await recomputeEpoch(file, chain.client(), chain.loadTransfers);
    expect(result.problems.join(" ")).toMatch(/published as epoch 1 for blocks 90\.\.199; the file covers 100\.\.199/);

    chain.epochs = [];
    publish(chain, file, { totals: [999n] });
    result = await recomputeEpoch(file, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(false);
    expect(result.problems.join(" ")).toMatch(/other totals/);
  });
});

describe("accountEntries", () => {
  it("offers a root's allocations once for every live epoch that carries it", async () => {
    // The same holders and the same total in two epochs give the same root twice.
    const chain = indexChain();
    const file = await build(chain);
    publish(chain, file, { cancelled: true });
    publish(chain, file);
    publish(chain, file, { fromBlock: 200n, toBlock: 299n });

    const entries = await accountEntries(chain.client(), REWARDS, [file], ALICE, { now: 2_000 });
    expect(entries.map((e) => [e.epochId, e.status, e.amount])).toEqual([
      [2n, "claimable", 500n],
      [3n, "claimable", 500n],
    ]);

    chain.claimed.add(`2:${ALICE}:${USDC}`);
    const after = await accountEntries(chain.client(), REWARDS, [file], ALICE, { now: 2_000, trees: new TreeCache() });
    expect(after.map((e) => e.claimed)).toEqual([true, false]);
    const { claims } = claimTransaction(REWARDS, 8453, ALICE, after);
    expect(claims.map((c) => c.epochId)).toEqual([3n]);
  });

  it("says why when the only attempt was cancelled, or none was made", async () => {
    const chain = indexChain();
    const file = await build(chain);
    expect((await accountEntries(chain.client(), REWARDS, [file], ALICE, { now: 2_000 }))[0]).toMatchObject({
      status: "unpublished",
      epochId: null,
    });

    publish(chain, file, { cancelled: true });
    expect((await accountEntries(chain.client(), REWARDS, [file], ALICE, { now: 2_000 }))[0]).toMatchObject({
      status: "cancelled",
      claimed: false,
    });
  });
});

describe("readEpochs", () => {
  it("refuses a contract that claims an absurd number of epochs", async () => {
    const client = { readContract: async () => 5_000_000n } as never;
    await expect(readEpochs(client, REWARDS)).rejects.toThrow(/more than any rewards contract/);
  });
});

describe("TreeCache", () => {
  it("builds a file's tree once and forgets the least recently used", async () => {
    const file = await build(indexChain());
    const other = { ...file, root: `0x${"11".repeat(32)}` as Hex };
    const cache = new TreeCache(file.allocations.length); // room for one file

    const tree = cache.get(file);
    expect(cache.get(file)).toBe(tree);
    cache.get(other);
    expect(cache.get(file)).not.toBe(tree);
  });
});
