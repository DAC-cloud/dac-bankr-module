import { afterAll, beforeAll, describe, expect, it } from "vitest";
import type { PostgresStore } from "../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, MAIN, REWARDS, USDC } from "./fixtures.ts";
import { isolatedStore } from "./pg.ts";

// Runs only against a real database: TEST_DATABASE_URL=postgres://... pnpm test
const url = process.env.TEST_DATABASE_URL;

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

  it("stores files and finds them by root, by contract and by holder", async () => {
    expect(await store.knows(CHAIN_ID, REWARDS)).toBe(false);
    expect(await store.save(second)).toBe(true);
    expect(await store.save(first)).toBe(true);
    expect(await store.save(first)).toBe(false); // a repeat upload changes nothing
    expect(await store.knows(CHAIN_ID, REWARDS)).toBe(true);
    expect(await store.knows(1, REWARDS)).toBe(false);
    expect(await store.has(CHAIN_ID, REWARDS, first.root)).toBe(true);
    expect(await store.has(CHAIN_ID, REWARDS, `0x${"00".repeat(32)}`)).toBe(false);

    expect(await store.get(CHAIN_ID, REWARDS, first.root)).toEqual(first);
    expect(await store.get(CHAIN_ID, REWARDS, `0x${"00".repeat(32)}`)).toBeNull();

    // Oldest block range first, whatever the upload order; a listing carries no allocations.
    const list = await store.list(CHAIN_ID, REWARDS);
    expect(list.map((f) => f.root)).toEqual([first.root, second.root]);
    expect(list[0]).not.toHaveProperty("allocations");
    expect(list[0]).toMatchObject({ fromBlock: "100", toBlock: "199", totals: first.totals });
    expect((await store.listFor(CHAIN_ID, REWARDS, ALICE)).map((f) => f.root)).toEqual([first.root]);
    expect((await store.listFor(CHAIN_ID, REWARDS, BOB)).map((f) => f.root)).toEqual([first.root, second.root]);
    expect(await store.list(1, REWARDS)).toEqual([]);
  });

  it("replaces what a file says about its allocations only when told to", async () => {
    const corrected = { ...first, uri: "https://example.org/corrected" };
    expect(await store.save(corrected)).toBe(false);
    expect((await store.get(CHAIN_ID, REWARDS, first.root))!.uri).toBe("");

    expect(await store.save(corrected, true)).toBe(true);
    expect(await store.get(CHAIN_ID, REWARDS, first.root)).toEqual(corrected);
    // The holders behind the root are found as before.
    expect((await store.listFor(CHAIN_ID, REWARDS, ALICE)).map((f) => f.uri)).toEqual([corrected.uri]);
  });
});
