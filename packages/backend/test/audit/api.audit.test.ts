// The allocations API after the security review of 2026-11: each test here is a finding of
// that review, turned around. The upload rules themselves are in test/app.test.ts.
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { decodeFunctionData, getAddress, type Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { buildEpoch, recomputeEpoch, rewardsAbi, signUpload, type EpochFile } from "@dac-cloud/bankr-index-core";
import { createApp } from "../../src/app.ts";
import { MemoryStore } from "../../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, FakeChain, MAIN, REWARDS, USDC } from "../fixtures.ts";
import { FakeChain as CoreChain, DEAL as CORE_DEAL, REWARDS as CORE_REWARDS } from "../../../core/test/fake.ts";

const TOKEN = "upload-secret-for-tests";
const base = `/v1/${CHAIN_ID}/${REWARDS}`;
const AGENT = privateKeyToAccount("0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80");
const CLOCK = 1_800_000_000;

describe("allocations API, findings of the review", () => {
  let chain: FakeChain;
  let app: ReturnType<typeof createApp>;
  let now: number;

  const first = epochFile(100, 199, [
    { account: ALICE, token: USDC, amount: 60n },
    { account: ALICE, token: MAIN, amount: 3_000n },
    { account: BOB, token: USDC, amount: 40n },
  ]);
  const second = epochFile(200, 299, [{ account: ALICE, token: USDC, amount: 5n }]);

  const upload = (file: unknown, token?: string, path = `${base}/epochs`) =>
    app.request(path, {
      method: "POST",
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify(file),
    });
  /** A body that says whether anybody read it. */
  const watched = (text: string) => {
    let pulled = 0;
    // Nothing is fetched ahead: a pull is somebody reading.
    const stream = new ReadableStream<Uint8Array>(
      {
        pull(controller) {
          pulled++;
          controller.enqueue(new TextEncoder().encode(text));
          controller.close();
        },
      },
      { highWaterMark: 0 },
    );
    return { stream, pulled: () => pulled };
  };

  beforeEach(() => {
    chain = new FakeChain();
    chain.stake.set(AGENT.address, 1n);
    now = 1_000;
    app = createApp({
      store: new MemoryStore(),
      clientFor: (id) => (id === CHAIN_ID ? chain.client() : undefined),
      uploadToken: TOKEN,
      now: () => now,
      clock: () => CLOCK,
    });
  });
  afterEach(() => {
    vi.restoreAllMocks();
  });

  // ─── 1. Whose word a served file is ────────────────────────────────────────

  it("fixed (F1, F1b): an outsider cannot plant its copy of a live epoch; what is served verifies", async () => {
    // A real epoch, worked out from a (fake) chain by the library itself.
    const INDEX = getAddress("0x00000000000000000000000000000000000001dc");
    const ZERO = "0x0000000000000000000000000000000000000000" as Address;
    const core = new CoreChain("index", INDEX);
    core.move(INDEX, 50, ZERO, ALICE, 600n).move(INDEX, 60, ZERO, BOB, 400n);
    // The deal's stake token, for the fake chain: the agent holds some.
    const STAKE = getAddress("0x00000000000000000000000000000000005744e0");
    core.move(STAKE, 10, ZERO, AGENT.address, 1n);
    const client = core.client();
    const inner = client as unknown as { readContract: (call: { functionName: string }) => Promise<unknown> };
    const read = inner.readContract;
    inner.readContract = async (call) => (call.functionName === "getCell" ? CORE_DEAL : call.functionName === "stakeToken" ? STAKE : read(call));

    const honest = await buildEpoch({
      client,
      rewards: CORE_REWARDS,
      loadTransfers: core.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      toBlock: 199n,
      uri: "https://api.example/epochs/{root}",
    });
    core.epochs.push({
      root: honest.root,
      fromBlock: BigInt(honest.fromBlock),
      toBlock: BigInt(honest.toBlock),
      claimableAt: 5_000n,
      cancelled: false,
      tokens: [USDC],
      totals: [1_000n],
    });
    core.nextFromBlock = 200n;

    const api = createApp({ store: new MemoryStore(), clientFor: () => client, uploadToken: TOKEN, serves: [CORE_REWARDS], now: () => 1_000, clock: () => CLOCK });
    const post = (file: unknown, headers: Record<string, string> = {}) =>
      api.request(`/v1/8453/${CORE_REWARDS}/epochs`, {
        method: "POST",
        headers: { "content-type": "application/json", ...headers },
        body: JSON.stringify(file),
      });

    // Published by the agents. The attacker is first with "its" file: one more address in
    // `excluded` used to be all it took to make the service's copy of a correct epoch fail
    // verification, with a link of the attacker's choosing beside it.
    const poisoned = { ...honest, excluded: [...honest.excluded, BOB], uri: "https://evil.example/claim-your-rewards" };
    expect((await post(poisoned)).status).toBe(401);

    // One of the deal's agents gives the file it signed for.
    const body = JSON.stringify(honest);
    const signed = await signUpload(AGENT, 8453, CORE_REWARDS, honest.root, body, CLOCK);
    expect((await post(honest, signed)).status).toBe(201);

    const copy = (await (await api.request(`/v1/8453/${CORE_REWARDS}/epochs/${honest.root}`)).json()) as EpochFile;
    expect(copy).toEqual(honest);
    const verdict = await recomputeEpoch(copy, client, core.loadTransfers, { rewards: CORE_REWARDS, minSeconds: 0 });
    expect(verdict).toMatchObject({ matches: true, problems: [] });
  });

  // ─── 2. Claims the chain would refuse ──────────────────────────────────────

  it("fixed (F2, F7): a claim the epoch did not set aside is not handed out, and the listing shows what is on record", async () => {
    // The operator's file (before the vote) distributes USDC and MAIN...
    await upload(first, TOKEN);
    // ...the epoch that went on-chain with that root set aside USDC only.
    chain.publish(first, 500, { tokens: [USDC] });
    chain.totals.delete(`1:${MAIN.toLowerCase()}`);

    const view = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as {
      totals: { token: string; claimable: string }[];
      allocations: { token: string }[];
      transaction: { to: string; data: `0x${string}` };
    };
    // IndexHolderRewards.claim refuses more than epochTotal[epochId][token], and a transaction is all or nothing:
    // the MAIN claim would have sunk the USDC one with it.
    const claims = decodeFunctionData({ abi: rewardsAbi, data: view.transaction.data }).args[0] as readonly { token: Address; amount: bigint }[];
    expect(claims.map((c) => c.token)).toEqual([USDC]);
    expect(view.totals.map((t) => t.token)).toEqual([USDC]);
    expect(view.allocations.map((a) => a.token)).toEqual([USDC]);

    // The listing states the totals the contract recorded, not the ones that were proposed.
    const list = (await (await app.request(`${base}/epochs`)).json()) as { epochs: { status: string; totals: { token: string; total: string }[] }[] };
    expect(list.epochs[0]).toMatchObject({ status: "claimable", totals: [{ token: USDC, total: "100" }] });
  });

  it("fixed: a root published with less than its file hands out, for one token, pays what fits and no more", async () => {
    await upload(first, TOKEN);
    // On record: 50 USDC, where the file gives Alice 60 and Bob 40.
    chain.publish(first, 500);
    chain.totals.set(`1:${USDC.toLowerCase()}`, 50n);
    const alice = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as { allocations: { token: string }[] };
    const bob = (await (await app.request(`${base}/accounts/${BOB}`)).json()) as { allocations: { token: string; amount: string }[] };
    // Alice's 60 can never be paid out of 50; Bob's 40 can.
    expect(alice.allocations.map((a) => a.token)).toEqual([MAIN]);
    expect(bob.allocations).toEqual([expect.objectContaining({ token: USDC, amount: "40" })]);
  });

  // ─── 3. What an anonymous caller can make the service do ───────────────────

  it("fixed (F3, F3b): a body is not read before the service knows who sent it", async () => {
    await upload(second, TOKEN);
    chain.publish(first, 2_000);
    const reads = chain.reads;
    const send = (headers: Record<string, string>, path = `${base}/epochs`) => {
      const body = watched(JSON.stringify(first));
      return Promise.resolve(
        app.request(path, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: body.stream, duplex: "half" } as RequestInit),
      ).then((response) => ({ status: response.status, pulled: body.pulled() }));
    };

    // Nobody in particular, with or without a wrong secret; for a contract that is served and for one that is not.
    expect(await send({})).toEqual({ status: 401, pulled: 0 });
    expect(await send({ authorization: "Bearer not-the-secret" })).toEqual({ status: 401, pulled: 0 });
    expect(await send({}, `/v1/${CHAIN_ID}/0x9999999999999999999999999999999999999999/epochs`)).toEqual({ status: 401, pulled: 0 });
    expect(await send({ "content-type": "text/plain", authorization: `Bearer ${TOKEN}` })).toEqual({ status: 415, pulled: 0 });
    expect(chain.reads).toBe(reads);

    // The operator's is read.
    expect(await send({ authorization: `Bearer ${TOKEN}` })).toEqual({ status: 201, pulled: 1 });
  });

  it("ok: a claim transaction goes to the contract in the URL, on its chain, and carries that account's claims only", async () => {
    await upload(first, TOKEN);
    await upload(second, TOKEN);
    chain.publish(first, 500);
    chain.publish(second, 600);
    for (const [who, spelling] of [[ALICE, REWARDS.toLowerCase()], [BOB, REWARDS], [ALICE, REWARDS]] as const) {
      const view = (await (await app.request(`/v1/${CHAIN_ID}/${spelling}/accounts/${who.toLowerCase()}`)).json()) as {
        account: string;
        rewards: string;
        transactions: { to: string; data: `0x${string}`; value: string; chainId: number }[];
      };
      expect([view.account, view.rewards]).toEqual([who, REWARDS]);
      expect(view.transactions.length).toBeGreaterThan(0);
      for (const t of view.transactions) {
        expect([t.to, t.value, t.chainId]).toEqual([REWARDS, "0", CHAIN_ID]);
        const claims = decodeFunctionData({ abi: rewardsAbi, data: t.data }).args[0] as readonly { account: Address; epochId: bigint }[];
        expect(claims.length).toBeGreaterThan(0);
        expect(claims.every((c) => c.account === who && c.epochId >= 1n)).toBe(true);
      }
    }
    // A contract the service does not serve gets no transaction, whatever the chain holds.
    const stranger = (await (await app.request(`/v1/${CHAIN_ID}/0x9999999999999999999999999999999999999999/accounts/${ALICE}`)).json()) as { transaction: unknown; transactions: unknown[] };
    expect(stranger).toMatchObject({ transaction: null, transactions: [] });
  });


  it("fixed (F4): a chain has one spelling", async () => {
    await upload(second, TOKEN);
    for (const spelling of ["0x2105", "8453.0", "8.453e3", "%208453%20", "08453", "8453 ", "+8453"]) {
      expect((await app.request(`/v1/${spelling}/${REWARDS}/epochs`)).status, spelling).toBe(404);
    }
    expect((await app.request(`/v1/8453/${REWARDS}/epochs`)).status).toBe(200);
  });

  it("fixed (F3c): what an account is owed is read from the trees kept beside the files, and no file is opened for it", async () => {
    const store = new MemoryStore();
    app = createApp({ store, clientFor: () => chain.client(), uploadToken: TOKEN, now: () => now, clock: () => CLOCK });
    await upload(first, TOKEN);
    await upload(second, TOKEN);
    chain.publish(first, 500);
    chain.publish(second, 600);

    const opened = vi.spyOn(store, "get");
    const trees = vi.spyOn(store, "tree");
    for (let round = 0; round < 3; round++) {
      const view = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as { allocations: { proof: string[] }[] };
      expect(view.allocations).toHaveLength(3);
    }
    // Each tree was fetched once, as bytes, and never worked out from its file again.
    expect(opened).not.toHaveBeenCalled();
    expect(trees).toHaveBeenCalledTimes(2);
  });

  it("the proofs it hands out are the contract's: each leads from its leaf to the published root", async () => {
    await upload(first, TOKEN);
    chain.publish(first, 500);
    const { buildTree, proofFor } = await import("@dac-cloud/bankr-index-core");
    const tree = buildTree(first.allocations.map((a) => ({ account: a.account, token: a.token, amount: BigInt(a.amount) })));
    const view = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as { allocations: { token: Address; proof: string[] }[] };
    for (const a of view.allocations) expect(a.proof).toEqual(proofFor(tree, ALICE, a.token)!.proof);
  });
});
