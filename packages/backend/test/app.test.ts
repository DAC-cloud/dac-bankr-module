import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { decodeFunctionData } from "viem";
import { rewardsAbi } from "@dac-cloud/bankr-index-core";
import { createApp } from "../src/app.ts";
import { MemoryStore } from "../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, FakeChain, MAIN, REWARDS, USDC } from "./fixtures.ts";

const TOKEN = "upload-secret-for-tests";
const base = `/v1/${CHAIN_ID}/${REWARDS}`;

describe("allocations API", () => {
  let chain: FakeChain;
  let app: ReturnType<typeof createApp>;
  let now: number;

  const first = epochFile(100, 199, [
    { account: ALICE, token: USDC, amount: 60n },
    { account: ALICE, token: MAIN, amount: 3_000n },
    { account: BOB, token: USDC, amount: 40n },
  ]);
  const second = epochFile(200, 299, [{ account: ALICE, token: USDC, amount: 5n }]);
  const third = epochFile(300, 399, [{ account: BOB, token: USDC, amount: 7n }]);

  const upload = (file: unknown, token?: string) =>
    app.request(`${base}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify(file),
    });
  const error = async (response: Response) => ((await response.json()) as { error: string }).error;

  beforeEach(() => {
    chain = new FakeChain();
    now = 1_000;
    app = createApp({
      store: new MemoryStore(),
      clientFor: (id) => (id === CHAIN_ID ? chain.client() : undefined),
      uploadToken: TOKEN,
      now: () => now,
      redact: (text) => text.replaceAll("https://rpc.example/v2/SECRET-KEY", "<rpc>"),
    });
  });
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("answers a health check", async () => {
    expect(await (await app.request("/health")).json()).toEqual({ ok: true });
  });

  it("takes an epoch before the vote only with the upload token", async () => {
    expect((await upload(first)).status).toBe(401);
    expect((await upload(first, "wrong")).status).toBe(401);
    expect((await upload(first, `${TOKEN}x`)).status).toBe(401);

    const response = await upload(first, TOKEN);
    expect(response.status).toBe(201);
    expect(await response.json()).toEqual({ root: first.root, allocations: 3, stored: true });

    const list = (await (await app.request(`${base}/epochs`)).json()) as { epochs: Record<string, unknown>[] };
    expect(list.epochs).toHaveLength(1);
    expect(list.epochs[0]).toMatchObject({ root: first.root, status: "unpublished", epochId: null });
    // A listing carries no allocations.
    expect(list.epochs[0]).not.toHaveProperty("allocations");
  });

  it("does nothing for a rewards contract it does not serve", async () => {
    // Anybody can deploy a contract and publish a root on it. Without the
    // token that buys nothing here: no storage, and not one read of the chain.
    chain.publish(first, 2_000);
    const response = await upload(first);
    expect(response.status).toBe(401);
    expect(await error(response)).toMatch(/not served yet/);

    expect(await (await app.request(`${base}/epochs`)).json()).toEqual({ rewards: REWARDS, epochs: [] });
    const account = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as { allocations: unknown[] };
    expect(account.allocations).toEqual([]);
    expect(chain.reads).toBe(0);
  });

  it("lets anybody supply the allocations behind a live root of a contract it serves", async () => {
    await upload(second, TOKEN); // the operator's first file makes the contract one it serves
    chain.publish(first, 2_000);

    const response = await upload(first);
    expect(response.status).toBe(201);
    // Still not an unpublished one, nor one whose epoch was cancelled.
    expect((await upload(third)).status).toBe(401);
    chain.publish(third, 2_000, { cancelled: true });
    expect((await upload(third)).status).toBe(401);
  });

  it("holds a file for a published root to what the contract recorded", async () => {
    await upload(second, TOKEN);
    chain.publish(first, 2_000);

    // The allocations are the real ones, so the root is right; the rest is not.
    const shifted = { ...first, fromBlock: "90" };
    let response = await upload(shifted);
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/block range/);

    const inflated = { ...first, totals: first.totals.map((t) => ({ ...t, total: (BigInt(t.total) + 1n).toString() })) };
    response = await upload(inflated, TOKEN); // not even with the token
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/totals/);
  });

  it("keeps the first file for a root unless the token holder replaces it", async () => {
    await upload(second, TOKEN);
    chain.publish(first, 2_000);
    const mine = { ...first, uri: "https://mine.example/epoch" };
    const theirs = { ...first, uri: "https://theirs.example/epoch" };
    const stored = async () => ((await (await app.request(`${base}/epochs/${first.root}`)).json()) as { uri: string }).uri;

    expect((await upload(theirs)).status).toBe(201);
    // A second upload without the token changes nothing...
    const again = await upload(mine);
    expect(again.status).toBe(200);
    expect(await again.json()).toMatchObject({ stored: false });
    expect(await stored()).toBe(theirs.uri);
    // ...the operator's does.
    expect((await upload(mine, TOKEN)).status).toBe(201);
    expect(await stored()).toBe(mine.uri);
  });

  it("stores a clean copy of what it is sent", async () => {
    const noisy = {
      ...first,
      comment: "<script>alert(1)</script>",
      allocations: first.allocations.map((a) => ({ ...a, account: a.account.toLowerCase(), extra: "x".repeat(100) })),
    };
    expect((await upload(noisy, TOKEN)).status).toBe(201);
    expect(await (await app.request(`${base}/epochs/${first.root}`)).json()).toEqual(first);
  });

  it("refuses a file that does not match its own root, or its URL", async () => {
    const tampered = structuredClone(first);
    tampered.allocations[0]!.amount = "61";
    const response = await upload(tampered, TOKEN);
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/hash to/);

    const elsewhere = { ...first, rewards: "0x4444444444444444444444444444444444444444" };
    expect((await upload(elsewhere, TOKEN)).status).toBe(400);
    expect((await upload({ ...first, rewards: "nope" }, TOKEN)).status).toBe(400);
    expect((await upload({ ...first, fromBlock: "x" }, TOKEN)).status).toBe(400);
    expect((await upload("not json at all", TOKEN)).status).toBe(400);
    expect((await upload({ root: 5 }, TOKEN)).status).toBe(400);
  });

  it("serves the full file behind a root", async () => {
    await upload(first, TOKEN);
    expect(await (await app.request(`${base}/epochs/${first.root}`)).json()).toEqual(first);
    expect((await app.request(`${base}/epochs/0x${"00".repeat(32)}`)).status).toBe(404);
    expect((await app.request(`${base}/epochs/nonsense`)).status).toBe(400);
  });

  it("follows an epoch from proposal to challenge window to claimable", async () => {
    await upload(first, TOKEN);
    const account = async () =>
      (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as {
        totals: { token: string; allocated: string; claimed: string; claimable: string; pending: string }[];
        allocations: { status: string; epochId: string | null; proof: string[] }[];
        transaction: { to: string; data: `0x${string}`; chainId: number } | null;
      };

    // Proposed, not on-chain.
    let view = await account();
    expect(view.allocations.map((a) => a.status)).toEqual(["unpublished", "unpublished"]);
    expect(view.transaction).toBeNull();

    // Published, inside its challenge window.
    chain.publish(first, 2_000);
    view = await account();
    expect(view.allocations.map((a) => a.status)).toEqual(["challenge", "challenge"]);
    expect(view.totals.find((t) => t.token === USDC)).toMatchObject({ allocated: "60", pending: "60", claimable: "0" });
    expect(view.transaction).toBeNull();

    // Window over: one transaction claims both tokens.
    now = 2_000;
    view = await account();
    expect(view.allocations.map((a) => a.status)).toEqual(["claimable", "claimable"]);
    expect(view.totals.find((t) => t.token === USDC)).toMatchObject({ claimable: "60", pending: "0" });
    expect(view.transaction).toMatchObject({ to: REWARDS, chainId: CHAIN_ID, value: "0" });

    const call = decodeFunctionData({ abi: rewardsAbi, data: view.transaction!.data });
    expect(call.functionName).toBe("claim");
    const claims = call.args[0] as readonly { epochId: bigint; account: string; token: string; amount: bigint }[];
    expect(claims.map((c) => [c.epochId, c.account, c.token, c.amount])).toEqual(
      expect.arrayContaining([
        [1n, ALICE, USDC, 60n],
        [1n, ALICE, MAIN, 3_000n],
      ]),
    );
  });

  it("drops what has been claimed and adds up several epochs", async () => {
    await upload(first, TOKEN);
    await upload(second, TOKEN);
    chain.publish(first, 500);
    chain.publish(second, 600);
    chain.markClaimed(1n, ALICE, USDC);

    const view = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as {
      totals: { token: string; allocated: string; claimed: string; claimable: string }[];
      allocations: { status: string }[];
      transaction: { data: `0x${string}` } | null;
    };
    expect(view.totals.find((t) => t.token === USDC)).toMatchObject({ allocated: "65", claimed: "60", claimable: "5" });
    expect(view.allocations.map((a) => a.status).sort()).toEqual(["claimable", "claimable", "claimed"]);

    const claims = decodeFunctionData({ abi: rewardsAbi, data: view.transaction!.data }).args[0] as readonly { epochId: bigint; token: string }[];
    expect(claims.map((c) => [c.epochId, c.token])).toEqual(expect.arrayContaining([[1n, MAIN], [2n, USDC]]));
    expect(claims).toHaveLength(2);
  });

  it("pays a root that was published for two block ranges in both epochs", async () => {
    // The same holders and the same total give the same root twice.
    await upload(second, TOKEN);
    chain.publish(second, 500);
    chain.publish(second, 600, { fromBlock: 300n, toBlock: 399n });

    const view = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as {
      totals: { claimable: string }[];
      allocations: { epochId: string; status: string }[];
      transaction: { data: `0x${string}` };
    };
    expect(view.allocations.map((a) => [a.epochId, a.status])).toEqual([
      ["1", "claimable"],
      ["2", "claimable"],
    ]);
    expect(view.totals[0]).toMatchObject({ claimable: "10" });
    const claims = decodeFunctionData({ abi: rewardsAbi, data: view.transaction.data }).args[0] as readonly { epochId: bigint }[];
    expect(claims.map((c) => c.epochId)).toEqual([1n, 2n]);
  });

  it("shows a holder with nothing as nothing, not as an error", async () => {
    await upload(second, TOKEN);
    const view = (await (await app.request(`${base}/accounts/${BOB}`)).json()) as { allocations: unknown[]; transaction: unknown };
    expect(view.allocations).toEqual([]);
    expect(view.transaction).toBeNull();
  });

  it("says the chain could not be read, without passing the RPC's secrets on", async () => {
    const logged = vi.spyOn(console, "error").mockImplementation(() => {});
    await upload(first, TOKEN);
    chain.down = true;

    const response = await app.request(`${base}/epochs`);
    expect(response.status).toBe(502);
    expect(await error(response)).toBe("could not read the rewards contract on-chain");
    // Not in the answer, and not in the log either.
    expect(logged.mock.calls.flat().join(" ")).toContain("<rpc>");
    expect(logged.mock.calls.flat().join(" ")).not.toContain("SECRET-KEY");
  });

  it("reads a contract's epochs once for requests that arrive together", async () => {
    const cached = createApp({
      store: new MemoryStore(),
      clientFor: () => chain.client(),
      uploadToken: TOKEN,
      now: () => now,
      epochsTtl: 60_000,
    });
    await cached.request(`${base}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${TOKEN}` },
      body: JSON.stringify(second),
    });
    chain.publish(second, 500);
    await cached.request(`${base}/epochs`);
    const reads = chain.reads;
    await cached.request(`${base}/epochs`);
    await cached.request(`${base}/epochs`);
    expect(chain.reads).toBe(reads);
  });

  it("rejects malformed addresses and chains it does not serve", async () => {
    expect((await app.request(`${base}/accounts/0x1234`)).status).toBe(400);
    expect((await app.request(`/v1/${CHAIN_ID}/0x1234/epochs`)).status).toBe(400);
    expect((await app.request(`/v1/1/${REWARDS}/epochs`)).status).toBe(404);
  });
});
