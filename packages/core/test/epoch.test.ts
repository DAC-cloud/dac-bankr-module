import { describe, expect, it } from "vitest";
import { decodeAbiParameters, decodeFunctionData, getAddress, type Address, type Hex } from "viem";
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
  payableBatches,
  proposals,
  readEpochs,
  rebuildEpoch,
  recomputeEpoch,
  rewardsAbi,
  TreeCache,
  type AccountEntry,
  type EpochFile,
} from "../src/index.ts";
import { DEAL, FakeChain, REWARDS, ZERO } from "./fake.ts";

// The fake chain makes a block a second, so its epochs are minutes long: the
// rule that an epoch covers at least an hour has a test of its own.
const recompute: typeof recomputeEpoch = (file, client, loadTransfers, options = {}) =>
  recomputeEpoch(file, client, loadTransfers, { minSeconds: 0, ...options });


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
    // Amounts and block numbers the contract could not hold.
    expect(
      broken((f) => ((f.allocations as { amount: string }[])[0]!.amount = (2n ** 256n).toString())),
    ).toThrow(/not a decimal amount/);
    expect(broken((f) => ((f.allocations as { amount: string }[])[0]!.amount = "9".repeat(78)))).toThrow(/not a decimal amount/);
    expect(broken((f) => (f.toBlock = (2n ** 64n).toString()))).toThrow(/toBlock/);
    expect(() => parseEpochFile(null)).toThrow(/not an epoch file/);
    expect(() => parseEpochFile("a string")).toThrow(/not an epoch file/);
  });
});

describe("checkEpochFile", () => {
  it("refuses an allocation of nothing, and one in a token the epoch does not distribute", async () => {
    const file = await build(indexChain());
    const zero = structuredClone(file);
    zero.allocations[0]!.amount = "0";
    expect(() => checkEpochFile(zero)).toThrow(/hash to|non-positive/);

    // A consistent tree that pays in a token missing from the totals.
    const stray = await build(indexChain());
    stray.totals = [{ token: INDEX, total: "1000" }];
    expect(() => checkEpochFile(stray)).toThrow(/does not distribute/);
  });
});

describe("buildEpoch", () => {
  it("ends at the newest final block unless told otherwise", async () => {
    const chain = indexChain();
    chain.finalized = 180n;
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
    });
    expect(file.toBlock).toBe("180");

    // A node that only knows the safe block: that one. A node that knows neither: say so.
    chain.finalized = undefined;
    const safe = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
    });
    expect(safe.toBlock).toBe("290");

    // Nothing final since the last epoch: there is nothing to cover yet.
    chain.finalized = 90n;
    await expect(
      buildEpoch({ client: chain.client(), rewards: REWARDS, loadTransfers: chain.loadTransfers, totals: [{ token: USDC, total: 1_000n }] }),
    ).rejects.toThrow(/nothing to cover yet/);
  });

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

  it("is held to the token where the window starts as well as where it ends", async () => {
    // Before the window Alice lends Bob 50; inside it Bob gives them back. The
    // history lost both records: by the last block nothing is amiss, but Bob
    // held 150 for half the window and the history says 100.
    const chain = indexChain().move(INDEX, 80, ALICE, BOB, 50n).move(INDEX, 150, BOB, ALICE, 50n);
    const lossy = async (token: Address, toBlock: bigint) =>
      (await chain.loadTransfers(token, toBlock)).filter((t) => t.blockNumber !== 80n && t.blockNumber !== 150n);

    await expect(checkHistory(chain.client(), INDEX, await lossy(INDEX, 199n), 199n)).resolves.toBeUndefined();
    await expect(build(chain, { loadTransfers: lossy })).rejects.toThrow(/incomplete.*at block 99/);
    await expect(build(chain)).resolves.toMatchObject({ holders: 2 });
  });

  it("cannot see two lost records inside the window that cancel each other out", async () => {
    // The one loss both checks miss; stated here so that nobody takes the check for more than it is.
    const chain = indexChain().move(INDEX, 120, ALICE, BOB, 50n).move(INDEX, 180, BOB, ALICE, 50n);
    const lossy = async (token: Address, toBlock: bigint) =>
      (await chain.loadTransfers(token, toBlock)).filter((t) => t.blockNumber !== 120n && t.blockNumber !== 180n);
    const [honest, wrong] = await Promise.all([build(chain), build(chain, { loadTransfers: lossy })]);
    expect(wrong.root).not.toBe(honest.root);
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
    let result = await recompute(file, chain.client(), chain.loadTransfers);
    expect(result).toMatchObject({ matches: true, rootMatches: true, problems: [], extraExclusions: [] });

    publish(chain, file);
    result = await recompute(file, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(true);
    expect(result.published).toHaveLength(1);
  });

  it("does not take the builder's word for who is left out", async () => {
    const chain = indexChain();
    // Bob is dropped, so Alice is paid everything. The file is consistent with itself.
    const file = await build(chain, { exclude: [BOB] });
    expect(file.allocations).toEqual([{ account: ALICE, token: USDC, amount: "1000" }]);
    expect(() => checkEpochFile(file)).not.toThrow();

    const result = await recompute(file, chain.client(), chain.loadTransfers);
    expect(result.rootMatches).toBe(true); // the arithmetic is right...
    expect(result.matches).toBe(false); // ...for a holder set nobody agreed to
    expect(result.extraExclusions).toEqual([BOB]);
    expect(result.problems.join(" ")).toMatch(new RegExp(`leaves out ${BOB}`));

    // Somebody who knows why Bob is left out says so by name.
    const accepted = await recompute(file, chain.client(), chain.loadTransfers, { acceptExclusions: [BOB] });
    expect(accepted.matches).toBe(true);
  });

  it("notices an address the deal's rules leave out being paid", async () => {
    const chain = indexChain().move(INDEX, 60, ZERO, getAddress(BASE_MAINNET.poolManager), 800n);
    const file = await build(chain);
    const generous = { ...file, excluded: file.excluded.filter((a) => a !== getAddress(BASE_MAINNET.poolManager)) };

    const result = await recompute(generous, chain.client(), chain.loadTransfers);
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
    let result = await recompute(unwrapped, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(false);
    expect(result.problems.join(" ")).toMatch(/other forms of the token/);

    result = await recompute({ ...file, index: USDC }, chain.client(), chain.loadTransfers);
    expect(result.problems.join(" ")).toMatch(/pays the holders of/);
  });

  it("is anchored on the rewards contract the verifier names, not on the one in the file", async () => {
    // A dishonest builder makes up a rewards contract whose "deal" pays the
    // holders of a token only the builder holds, builds a file against it, and
    // proposes that root on the real deal.
    const real = indexChain();
    const fake = new FakeChain("index", USDC).move(USDC, 50, ZERO, CAROL, 1n);
    const FAKE_REWARDS = getAddress("0x00000000000000000000000000000000000fa4e5");
    const file = await buildEpoch({
      client: fake.client(),
      rewards: FAKE_REWARDS,
      loadTransfers: fake.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      toBlock: 199n,
    });
    expect(file.allocations).toEqual([{ account: CAROL, token: USDC, amount: "1000" }]);

    // Taken at its word, the file checks out: against its own made-up contract.
    expect((await recompute(file, fake.client(), fake.loadTransfers)).matches).toBe(true);

    // Held to the real rewards contract, it does not.
    const result = await recompute(file, real.client(), real.loadTransfers, { rewards: REWARDS });
    expect(result.matches).toBe(false);
    expect(result.rootMatches).toBe(false);
    expect(result.problems.join(" ")).toMatch(/the file is for rewards contract .* not for/);
  });

  it("confirms an honest file whose root an earlier epoch already carries", async () => {
    // The same holders and the same total in two epochs give the same root twice.
    const chain = indexChain();
    const first = await build(chain);
    publish(chain, first);
    const second = await build(chain, { toBlock: 250n });
    expect(second.root).toBe(first.root);
    expect(second.fromBlock).toBe("200");

    const result = await recompute(second, chain.client(), chain.loadTransfers);
    expect(result.problems).toEqual([]);
    expect(result.matches).toBe(true);

    // The first file still verifies against its own epoch, and a third range that is neither does not.
    expect((await recompute(first, chain.client(), chain.loadTransfers)).matches).toBe(true);
    const neither = { ...second, fromBlock: "220" };
    expect((await recompute(neither, chain.client(), chain.loadTransfers)).problems.join(" ")).toMatch(
      /published as epoch 1 for blocks 100\.\.199; the file covers 220\.\.250, and the next epoch has to start at block 200/,
    );
  });

  it("holds an unpublished file to the block the next epoch starts at", async () => {
    const chain = indexChain();
    const file = await build(chain);
    chain.nextFromBlock = 150n; // an earlier epoch was published meanwhile

    const result = await recompute(file, chain.client(), chain.loadTransfers);
    expect(result.matches).toBe(false);
    expect(result.problems.join(" ")).toMatch(/has to start at block 150, the file starts at 100/);
  });

  it("holds a published file to the range and the totals on record", async () => {
    const chain = indexChain();
    const file = await build(chain);

    publish(chain, file, { fromBlock: 90n });
    let result = await recompute(file, chain.client(), chain.loadTransfers);
    expect(result.problems.join(" ")).toMatch(/published as epoch 1 for blocks 90\.\.199; the file covers 100\.\.199/);
    expect(result.matches).toBe(false);

    chain.epochs = [];
    publish(chain, file, { totals: [999n] });
    result = await recompute(file, chain.client(), chain.loadTransfers);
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

  it("takes two files with the same root for one list of allocations", async () => {
    const chain = indexChain();
    const first = await build(chain);
    publish(chain, first);
    const second = await build(chain, { toBlock: 250n });
    publish(chain, second);
    expect(second.root).toBe(first.root);

    // Given both files, or the same one twice, every epoch is still offered once.
    for (const files of [[first, second], [first, first], [second]]) {
      const entries = await accountEntries(chain.client(), REWARDS, files, ALICE, { now: 2_000 });
      expect(entries.map((e) => e.epochId)).toEqual([1n, 2n]);
      expect(claimTransaction(REWARDS, 8453, ALICE, entries).claims.map((c) => c.epochId)).toEqual([1n, 2n]);
    }

    // Even handed the same entry twice, a transaction asks for it once.
    const [entry] = await accountEntries(chain.client(), REWARDS, [first], ALICE, { now: 2_000 });
    expect(claimTransaction(REWARDS, 8453, ALICE, [entry!, entry!]).claims).toHaveLength(1);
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

describe("rebuildEpoch", () => {
  it("recovers the file of a published epoch from the chain alone", async () => {
    const chain = indexChain().move(INDEX, 150, ALICE, BOB, 30n);
    const original = await build(chain, { uri: "https://example.org/{root}" });
    publish(chain, original);
    // Time moves on: later epochs, later transfers. The first epoch's file is lost.
    chain.move(INDEX, 240, BOB, CAROL, 100n);
    chain.head = 400n;
    chain.finalized = 380n;

    const { file, matches, published } = await rebuildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      epochId: 1n,
      loadTransfers: chain.loadTransfers,
      uri: "https://example.org/{root}",
    });
    expect(matches).toBe(true);
    expect(published).toBe(original.root);
    expect(file).toEqual(original);
    expect(checkEpochFile(file)).toEqual(original);
  });

  it("says so when the rules it was given are not the ones the epoch was built with", async () => {
    const chain = indexChain();
    const original = await build(chain, { exclude: [BOB] });
    publish(chain, original);

    // Without the address the builder left out, the allocations come out different.
    const plain = await rebuildEpoch({ client: chain.client(), rewards: REWARDS, epochId: 1n, loadTransfers: chain.loadTransfers });
    expect(plain.matches).toBe(false);
    const named = await rebuildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      epochId: 1n,
      loadTransfers: chain.loadTransfers,
      exclude: [BOB],
    });
    expect(named.matches).toBe(true);

    await expect(
      rebuildEpoch({ client: chain.client(), rewards: REWARDS, epochId: 7n, loadTransfers: chain.loadTransfers }),
    ).rejects.toThrow(/no epoch 7/);
  });
});

describe("claimTransaction", () => {
  const entry = (epochId: bigint, token: Address, over: Partial<AccountEntry> = {}): AccountEntry => ({
    root: `0x${"ab".repeat(32)}`,
    epochId,
    status: "claimable",
    claimableAt: 1_000,
    token,
    amount: 5n,
    proof: [],
    claimed: false,
    ...over,
  });

  it("sends only what can be paid now", () => {
    const { claims, transaction, transactions } = claimTransaction(REWARDS, 8453, ALICE, [
      entry(1n, USDC),
      entry(2n, USDC, { claimed: true }),
      entry(3n, USDC, { status: "challenge" }),
      entry(4n, USDC, { status: "cancelled" }),
      { ...entry(5n, USDC), status: "unpublished", epochId: null },
    ]);
    expect(claims.map((c) => c.epochId)).toEqual([1n]);
    expect(transactions).toHaveLength(1);
    expect(transaction).toEqual(transactions[0]);
    expect(transaction).toMatchObject({ to: REWARDS, value: "0", chainId: 8453, claims: 1 });

    expect(claimTransaction(REWARDS, 8453, ALICE, [entry(2n, USDC, { claimed: true })])).toMatchObject({
      transaction: null,
      transactions: [],
    });
  });

  it("keeps a transaction to a hundred claims, however many epochs piled up", () => {
    const many = Array.from({ length: 250 }, (_, n) => entry(BigInt(n + 1), USDC));
    const { claims, transactions } = claimTransaction(REWARDS, 8453, ALICE, many);
    expect(claims).toHaveLength(250);
    expect(transactions.map((t) => t.claims)).toEqual([100, 100, 50]);

    // Every claim is in exactly one of them, in order.
    const sent = transactions.flatMap(
      (t) => decodeFunctionData({ abi: rewardsAbi, data: t.data }).args[0] as readonly { epochId: bigint }[],
    );
    expect(sent.map((c) => c.epochId)).toEqual(many.map((e) => e.epochId));
  });

  it("claims one token alone, when another refuses to pay the account", () => {
    const entries = [entry(1n, USDC), entry(1n, INDEX), entry(2n, USDC)];
    const { claims } = claimTransaction(REWARDS, 8453, ALICE, entries, { token: INDEX.toLowerCase() as Address });
    expect(claims.map((c) => [c.epochId, c.token])).toEqual([[1n, INDEX]]);
  });
});

describe("payableBatches", () => {
  const claim = (epochId: bigint, token: Address) => ({ epochId, account: ALICE, token, amount: 5n, proof: [] as Hex[] });
  /** A chain on which one token refuses to pay: any batch with a claim in it fails. */
  const blocked = (token: Address) => async (batch: { token: Address }[]) =>
    batch.some((c) => c.token === token) ? "transfer refused" : null;

  it("sends everything in one go when nothing stands in the way", async () => {
    let simulations = 0;
    const { batches, leftOut } = await payableBatches([claim(1n, USDC), claim(1n, INDEX)], async () => {
      simulations++;
      return null;
    });
    expect(batches).toEqual([[claim(1n, USDC), claim(1n, INDEX)]]);
    expect(leftOut).toEqual([]);
    expect(simulations).toBe(1);
  });

  it("leaves out the claims a token refuses, and still sends the rest", async () => {
    const claims = [claim(1n, USDC), claim(1n, INDEX), claim(2n, USDC), claim(2n, INDEX)];
    const { batches, leftOut } = await payableBatches(claims, blocked(USDC));
    expect(batches).toEqual([[claim(1n, INDEX), claim(2n, INDEX)]]);
    expect(leftOut).toEqual([
      { claim: claim(1n, USDC), reason: "transfer refused" },
      { claim: claim(2n, USDC), reason: "transfer refused" },
    ]);
  });

  it("looks closer only at the batch that fails", async () => {
    const claims = [claim(1n, INDEX), claim(2n, INDEX), claim(3n, USDC), claim(4n, INDEX), claim(5n, INDEX)];
    const seen: number[] = [];
    const { batches, leftOut } = await payableBatches(
      claims,
      async (batch) => {
        seen.push(batch.length);
        return blocked(USDC)(batch);
      },
      2,
    );
    expect(batches.map((b) => b.map((c) => c.epochId))).toEqual([[1n, 2n], [4n], [5n]]);
    expect(leftOut.map((l) => l.claim.epochId)).toEqual([3n]);
    // Three batches of two, two and one; only the middle one is taken apart.
    expect(seen).toEqual([2, 2, 1, 1, 1]);
  });

  it("sends nothing when nothing can be paid", async () => {
    const { batches, leftOut } = await payableBatches([claim(1n, USDC)], blocked(USDC));
    expect(batches).toEqual([]);
    expect(leftOut).toHaveLength(1);
  });
});

describe("readEpochs", () => {
  it("refuses a contract that claims an absurd number of epochs", async () => {
    const client = { readContract: async () => 5_000_000n } as never;
    await expect(readEpochs(client, REWARDS)).rejects.toThrow(/more than any rewards contract/);
  });
});

describe("TreeCache", () => {
  it("a tree that gave way while it was still being made is not counted for good", async () => {
    // Room for two trees of 80 bytes. One is slow to make; three more arrive meanwhile.
    const cache = new TreeCache(200);
    const bytes = () => new Uint8Array(80);
    let arrive!: (nodes: Uint8Array) => void;
    const slow = cache.get("slow", () => new Promise<Uint8Array>((resolve) => (arrive = resolve)));
    for (const key of ["a", "b", "c"]) await cache.get(key, async () => bytes());
    arrive(bytes());
    await slow;
    // Counted for good, the slow tree's bytes left room for one tree only: "x" would give way to "y".
    let made = 0;
    const make = async () => {
      made++;
      return bytes();
    };
    await cache.get("x", make);
    await cache.get("y", make);
    await cache.get("x", make);
    await cache.get("y", make);
    expect(made).toBe(2);
  });

  it("makes a tree once, forgets the least recently used, and does not keep one that failed", async () => {
    const tree = (leaves: number) => new Uint8Array((2 * leaves - 1) * 32);
    const cache = new TreeCache(tree(10).length); // room for one tree of ten leaves
    let made = 0;
    const make = (leaves: number) => async () => {
      made++;
      return tree(leaves);
    };

    const first = await cache.get("a", make(10));
    expect(await cache.get("a", make(10))).toBe(first);
    expect(made).toBe(1);
    // Two requests that arrive together share one making.
    const [x, y] = await Promise.all([cache.get("b", make(10)), cache.get("b", make(10))]);
    expect(x).toBe(y);
    expect(made).toBe(2);
    // "a" gave way to "b".
    expect(await cache.get("a", make(10))).not.toBe(first);
    expect(made).toBe(3);

    await expect(cache.get("c", async () => Promise.reject(new Error("no such file")))).rejects.toThrow(/no such file/);
    await cache.get("c", make(1));
    expect(made).toBe(4);
  });
});
