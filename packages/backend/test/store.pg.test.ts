import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { allocationsOf, packedProof, packedRoot, packTree } from "@dac-cloud/bankr-index-core";
import type { PostgresStore } from "../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, MAIN, REWARDS, USDC } from "./fixtures.ts";
import { isolatedStore } from "./pg.ts";

// Runs only against a real database: TEST_DATABASE_URL=postgres://... pnpm test
const url = process.env.TEST_DATABASE_URL;
const AGENT = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266";

describe.skipIf(!url)("PostgresStore", () => {
  let database: Awaited<ReturnType<typeof isolatedStore>>;
  let store: PostgresStore;
  const first = epochFile(100, 199, [
    { account: ALICE, token: USDC, amount: 60n },
    { account: ALICE, token: MAIN, amount: 123_456_789_012_345_678_901_234_567_890n },
    { account: BOB, token: USDC, amount: 40n },
  ]);
  const second = epochFile(200, 299, [{ account: BOB, token: USDC, amount: 5n }]);

  beforeAll(async () => {
    database = await isolatedStore(url!, "store_test");
    store = database.store;
  });
  afterAll(async () => {
    await database.close();
  });

  const treeOf = (file: typeof first) => packTree(allocationsOf(file));

  it("stores files and finds them by root, by contract and by holder", async () => {
    expect(await store.knows(CHAIN_ID, REWARDS)).toBe(false);
    expect(await store.save(second, await treeOf(second), "operator")).toBe(true);
    expect(await store.save(first, await treeOf(first), AGENT)).toBe(true);
    expect(await store.save(first, await treeOf(first), "operator")).toBe(false); // a repeat upload changes nothing
    expect(await store.knows(CHAIN_ID, REWARDS)).toBe(true);
    expect(await store.knows(1, REWARDS)).toBe(false);
    expect(await store.has(CHAIN_ID, REWARDS, first.root)).toBe(true);
    expect(await store.has(CHAIN_ID, REWARDS, `0x${"00".repeat(32)}`)).toBe(false);

    expect(await store.get(CHAIN_ID, REWARDS, first.root)).toEqual(first);
    expect(await store.get(CHAIN_ID, REWARDS, `0x${"00".repeat(32)}`)).toBeNull();

    // Oldest block range first, whatever the upload order; a listing carries no allocations, and says whose word each file is.
    const list = await store.list(CHAIN_ID, REWARDS);
    expect(list.map((f) => [f.root, f.suppliedBy])).toEqual([
      [first.root, AGENT],
      [second.root, "operator"],
    ]);
    expect(list[0]).not.toHaveProperty("allocations");
    expect(list[0]).toMatchObject({ fromBlock: "100", toBlock: "199", totals: first.totals });
    expect(await store.list(1, REWARDS)).toEqual([]);

    // What one holder is allocated, file by file, without the files.
    const alice = await store.holdingsOf(CHAIN_ID, REWARDS, ALICE);
    expect(alice.map((h) => h.summary.root)).toEqual([first.root]);
    expect(alice[0]!.allocations).toEqual(
      first.allocations.filter((a) => a.account === ALICE).map((a) => ({ token: a.token, amount: BigInt(a.amount) })).sort((a, b) => (a.token.toLowerCase() < b.token.toLowerCase() ? -1 : 1)),
    );
    expect(alice[0]!.summary).not.toHaveProperty("allocations");
    expect((await store.holdingsOf(CHAIN_ID, REWARDS, BOB)).map((h) => h.summary.root)).toEqual([first.root, second.root]);
    expect(await store.holdingsOf(CHAIN_ID, REWARDS, "0x9999999999999999999999999999999999999999")).toEqual([]);
  });

  it("keeps each file's tree as bytes, and proofs come out of it", async () => {
    const tree = await store.tree(CHAIN_ID, REWARDS, first.root);
    expect(tree).toEqual(await treeOf(first));
    expect(packedRoot(tree!)).toBe(first.root);
    for (const a of first.allocations) expect(packedProof(tree!, a.account, a.token, BigInt(a.amount))).toBeDefined();
    expect(await store.tree(CHAIN_ID, REWARDS, `0x${"00".repeat(32)}`)).toBeNull();
  });

  it("replaces what a file says about its allocations only when told to", async () => {
    const corrected = { ...first, uri: "https://example.org/corrected" };
    expect(await store.save(corrected, await treeOf(first), "operator")).toBe(false);
    expect((await store.get(CHAIN_ID, REWARDS, first.root))!.uri).toBe("");

    expect(await store.save(corrected, await treeOf(first), "operator", true)).toBe(true);
    expect(await store.get(CHAIN_ID, REWARDS, first.root)).toEqual(corrected);
    // The holders behind the root are found as before, under the corrected file.
    const alice = await store.holdingsOf(CHAIN_ID, REWARDS, ALICE);
    expect(alice.map((h) => [h.summary.uri, h.summary.suppliedBy])).toEqual([[corrected.uri, "operator"]]);
  });
});
