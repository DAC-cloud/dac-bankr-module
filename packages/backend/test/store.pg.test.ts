import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { PostgresStore } from "../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, MAIN, REWARDS, USDC } from "./fixtures.ts";

// Runs only against a real database: TEST_DATABASE_URL=postgres://... pnpm test
const url = process.env.TEST_DATABASE_URL;

describe.skipIf(!url)("PostgresStore", () => {
  let store: PostgresStore;
  const first = epochFile(100, 199, [
    { account: ALICE, token: USDC, amount: 60n },
    { account: ALICE, token: MAIN, amount: 123_456_789_012_345_678_901_234_567_890n },
    { account: BOB, token: USDC, amount: 40n },
  ]);
  const second = epochFile(200, 299, [{ account: BOB, token: USDC, amount: 5n }]);

  beforeAll(async () => {
    store = await PostgresStore.connect(url!);
  });
  afterAll(async () => {
    await store.close();
  });

  it("stores files and finds them by root, by contract and by holder", async () => {
    await store.save(second);
    await store.save(first);
    await store.save(first); // a repeat upload changes nothing

    expect(await store.get(CHAIN_ID, REWARDS, first.root)).toEqual(first);
    expect(await store.get(CHAIN_ID, REWARDS, `0x${"00".repeat(32)}`)).toBeNull();

    // Oldest block range first, whatever the upload order.
    expect((await store.list(CHAIN_ID, REWARDS)).map((f) => f.root)).toEqual([first.root, second.root]);
    expect((await store.listFor(CHAIN_ID, REWARDS, ALICE)).map((f) => f.root)).toEqual([first.root]);
    expect((await store.listFor(CHAIN_ID, REWARDS, BOB)).map((f) => f.root)).toEqual([first.root, second.root]);
    expect(await store.list(1, REWARDS)).toEqual([]);
  });
});
