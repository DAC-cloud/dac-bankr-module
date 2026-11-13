import { beforeEach, describe, expect, it } from "vitest";
import { decodeFunctionData } from "viem";
import { rewardsAbi } from "@dac-cloud/bankr-index-core";
import { createApp } from "../src/app.ts";
import { MemoryStore } from "../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, FakeChain, MAIN, REWARDS, USDC } from "./fixtures.ts";

const TOKEN = "upload-secret";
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

  const upload = (file: unknown, token?: string) =>
    app.request(`${base}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify(file),
    });

  beforeEach(() => {
    chain = new FakeChain();
    now = 1_000;
    app = createApp({
      store: new MemoryStore(),
      clientFor: (id) => (id === CHAIN_ID ? chain.client() : undefined),
      uploadToken: TOKEN,
      now: () => now,
    });
  });

  it("answers a health check", async () => {
    expect(await (await app.request("/health")).json()).toEqual({ ok: true });
  });

  it("takes an epoch before the vote only with the upload token", async () => {
    expect((await upload(first)).status).toBe(401);
    expect((await upload(first, "wrong")).status).toBe(401);

    const response = await upload(first, TOKEN);
    expect(response.status).toBe(201);
    expect(await response.json()).toEqual({ root: first.root, allocations: 3 });

    const list = (await (await app.request(`${base}/epochs`)).json()) as { epochs: { root: string; status: string; epochId: string | null }[] };
    expect(list.epochs).toHaveLength(1);
    expect(list.epochs[0]).toMatchObject({ root: first.root, status: "unpublished", epochId: null });
  });

  it("lets anybody supply the allocations behind a root that is already on-chain", async () => {
    chain.publish(first, 2_000);
    expect((await upload(first)).status).toBe(201);
    // Still not a different, unpublished one.
    expect((await upload(second)).status).toBe(401);
  });

  it("refuses a file that does not match its own root, or its URL", async () => {
    const tampered = structuredClone(first);
    tampered.allocations[0]!.amount = "61";
    const response = await upload(tampered, TOKEN);
    expect(response.status).toBe(400);
    expect(((await response.json()) as { error: string }).error).toMatch(/hash to/);

    const elsewhere = { ...first, rewards: "0x4444444444444444444444444444444444444444" };
    expect((await upload(elsewhere, TOKEN)).status).toBe(400);
    expect((await upload("not json at all", TOKEN)).status).toBe(400);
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

  it("shows a holder with nothing as nothing, not as an error", async () => {
    await upload(second, TOKEN);
    const view = (await (await app.request(`${base}/accounts/${BOB}`)).json()) as { allocations: unknown[]; transaction: unknown };
    expect(view.allocations).toEqual([]);
    expect(view.transaction).toBeNull();
  });

  it("says so when the address is not a rewards contract", async () => {
    const broken = createApp({
      store: new MemoryStore(),
      clientFor: () => ({ readContract: async () => Promise.reject(new Error("no code")) }) as never,
      now: () => 0,
    });
    const response = await broken.request(`${base}/epochs`);
    expect(response.status).toBe(404);
    expect(((await response.json()) as { error: string }).error).toMatch(/no IndexHolderRewards/);
  });

  it("rejects malformed addresses and chains it does not serve", async () => {
    expect((await app.request(`${base}/accounts/0x1234`)).status).toBe(400);
    expect((await app.request(`/v1/${CHAIN_ID}/0x1234/epochs`)).status).toBe(400);
    expect((await app.request(`/v1/1/${REWARDS}/epochs`)).status).toBe(404);
  });
});
