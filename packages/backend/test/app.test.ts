import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { decodeFunctionData, type Account } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { DAC_CLOUD_BUILDER_CODE, EPOCH_LIMITS, readBuilderCodes, rewardsAbi, signUpload, UPLOAD_HEADERS } from "@dac-cloud/bankr-index-core";
import { createApp, hasTooManyParts, MAX_WAITING_FILES } from "../src/app.ts";
import { MemoryStore, type EpochStore } from "../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, FakeChain, MAIN, REWARDS, USDC } from "./fixtures.ts";
import { isolatedStore } from "./pg.ts";

const TOKEN = "upload-secret-for-tests";
// anvil's first two development accounts: an agent with stake in the deal, and somebody without.
const AGENT = privateKeyToAccount("0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80");
const STRANGER = privateKeyToAccount("0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d");
const base = `/v1/${CHAIN_ID}/${REWARDS}`;

// The whole API is tested on the store a deployment uses as well as on the one
// in memory: TEST_DATABASE_URL=postgres://... pnpm test
const databaseUrl = process.env.TEST_DATABASE_URL;

describe.each(databaseUrl ? ["memory", "postgres"] : ["memory"])("allocations API, %s store", (kind) => {
  let database: Awaited<ReturnType<typeof isolatedStore>> | undefined;
  beforeAll(async () => {
    if (kind === "postgres") database = await isolatedStore(databaseUrl!, "api_test");
  });
  afterAll(async () => {
    await database?.close();
  });
  /** An empty store of the kind under test. */
  const emptyStore = async (): Promise<EpochStore> => {
    if (!database) return new MemoryStore();
    await database.reset();
    return database.store;
  };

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
  /** An upload signed by `account`, as `bnkr-index epoch upload` sends it; `over` tampers with it afterwards. */
  const uploadAs = async <T extends { root: string }>(account: Account, file: T, over: { headers?: Record<string, string>; body?: string; at?: number } = {}) => {
    const body = JSON.stringify(file);
    const signed = await signUpload(account, CHAIN_ID, REWARDS, file.root as `0x${string}`, body, over.at ?? clock);
    return app.request(`${base}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", ...signed, ...over.headers },
      body: over.body ?? body,
    });
  };
  const error = async (response: Response) => ((await response.json()) as { error: string }).error;
  const clock = 1_800_000_000;

  beforeEach(async () => {
    chain = new FakeChain();
    chain.stake.set(AGENT.address, 10_000n);
    now = 1_000;
    app = createApp({
      store: await emptyStore(),
      clientFor: (id) => (id === CHAIN_ID ? chain.client() : undefined),
      uploadToken: TOKEN,
      now: () => now,
      clock: () => clock,
      redact: (text) => text.replaceAll("https://rpc.example/v2/SECRET-KEY", "<rpc>"),
    });
  });
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("answers a health check", async () => {
    expect(await (await app.request("/health")).json()).toEqual({ ok: true });
  });

  it("takes an epoch from the operator, before the vote", async () => {
    expect((await upload(first)).status).toBe(401);
    expect((await upload(first, "wrong")).status).toBe(401);
    expect((await upload(first, `${TOKEN}x`)).status).toBe(401);

    const response = await upload(first, TOKEN);
    expect(response.status).toBe(201);
    expect(await response.json()).toEqual({ root: first.root, allocations: 3, stored: true });

    const list = (await (await app.request(`${base}/epochs`)).json()) as { epochs: Record<string, unknown>[] };
    expect(list.epochs).toHaveLength(1);
    expect(list.epochs[0]).toMatchObject({ root: first.root, status: "unpublished", epochId: null, suppliedBy: "operator" });
    // A listing carries no allocations.
    expect(list.epochs[0]).not.toHaveProperty("allocations");
  });

  it("wants the operator's secret under its own name", async () => {
    const send = (authorization: string) =>
      app.request(`${base}/epochs`, { method: "POST", headers: { "content-type": "application/json", authorization }, body: JSON.stringify(first) });
    expect((await send(TOKEN)).status).toBe(401);
    expect((await send(`Basic ${TOKEN}`)).status).toBe(401);
    expect((await send(`bearer${TOKEN}`)).status).toBe(401);
    expect((await send(`Bearer ${TOKEN}`)).status).toBe(201);
  });

  it("does nothing for a rewards contract it does not serve", async () => {
    // Anybody can deploy a contract, publish a root on it and stake in a "deal"
    // of their own making. That buys nothing here: no storage, and not one
    // read of the chain.
    chain.publish(first, 2_000);
    let response = await upload(first);
    expect(response.status).toBe(401);
    response = await uploadAs(AGENT, first);
    expect(response.status).toBe(401);
    expect(await error(response)).toMatch(/not served yet/);

    expect(await (await app.request(`${base}/epochs`)).json()).toEqual({ rewards: REWARDS, epochs: [] });
    const account = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as { allocations: unknown[] };
    expect(account.allocations).toEqual([]);
    expect(chain.reads).toBe(0);
  });

  it("takes a file from an agent with stake in the deal, who signed for it", async () => {
    await upload(second, TOKEN); // the operator's first file makes the contract one it serves

    // Before the vote, as the agents propose it...
    let response = await uploadAs(AGENT, first);
    expect(response.status).toBe(201);
    // ...or once it is published.
    chain.publish(third, 2_000);
    expect((await uploadAs(AGENT, third)).status).toBe(201);

    // The listing says whose word each file is.
    const list = (await (await app.request(`${base}/epochs`)).json()) as { epochs: { root: string; suppliedBy: string }[] };
    expect(Object.fromEntries(list.epochs.map((e) => [e.root, e.suppliedBy]))).toEqual({
      [first.root]: AGENT.address,
      [second.root]: "operator",
      [third.root]: AGENT.address,
    });
    response = await app.request(`${base}/epochs/${first.root}`);
    expect(await response.json()).toEqual(first);
  });

  it("takes an agent's first file for a contract the operator named", async () => {
    app = createApp({
      store: await emptyStore(),
      clientFor: (id) => (id === CHAIN_ID ? chain.client() : undefined),
      uploadToken: TOKEN,
      serves: [REWARDS],
      now: () => now,
      clock: () => clock,
    });
    expect((await uploadAs(AGENT, first)).status).toBe(201);
    expect((await uploadAs(STRANGER, second)).status).toBe(403);
  });

  it("lists every live epoch of a contract the operator named as missing, while it has no file at all", async () => {
    app = createApp({
      store: await emptyStore(),
      clientFor: (id) => (id === CHAIN_ID ? chain.client() : undefined),
      uploadToken: TOKEN,
      serves: [REWARDS],
      now: () => now,
      clock: () => clock,
    });
    chain.publish(first, 500);
    const list = (await (await app.request(`${base}/epochs`)).json()) as { epochs: unknown[]; missing: { epochId: string; root: string }[] };
    expect(list.epochs).toEqual([]);
    expect(list.missing).toEqual([expect.objectContaining({ epochId: "1", root: first.root })]);
  });

  it("takes nothing from anybody else, and reads nothing of what they send", async () => {
    await upload(second, TOKEN);
    chain.publish(first, 2_000);
    const reads = chain.reads;

    // No signature at all: a live root's true allocations used to be enough.
    let response = await upload(first);
    expect(response.status).toBe(401);
    expect(await error(response)).toMatch(/from an agent with stake in the deal, who signs for it, or from the operator/);
    // Headers that are not what they should be.
    for (const [name, value] of [
      [UPLOAD_HEADERS.root, "0x1234"],
      [UPLOAD_HEADERS.content, "nope"],
      [UPLOAD_HEADERS.signer, "0xnobody"],
      [UPLOAD_HEADERS.deadline, "-1"],
      [UPLOAD_HEADERS.deadline, "1e30"],
      [UPLOAD_HEADERS.signature, "0xzz"],
    ] as const) {
      expect((await uploadAs(AGENT, first, { headers: { [name]: value } })).status, name).toBe(401);
    }
    // A signature that has run out, or is good for longer than an upload takes.
    expect(await error(await uploadAs(AGENT, first, { at: clock - 7_200 }))).toMatch(/run out/);
    expect(await error(await uploadAs(AGENT, first, { headers: { [UPLOAD_HEADERS.deadline]: String(clock + 7_200) } }))).toMatch(/at most 3600 seconds|not this signer's/);
    // None of that cost a read of the chain.
    expect(chain.reads).toBe(reads);
    // Somebody else's signature under the agent's name: the agent's stake is read (deal, cell,
    // stake token, balance), and, the name being an agent's, the account is asked itself.
    response = await uploadAs(STRANGER, first, { headers: { [UPLOAD_HEADERS.signer]: AGENT.address } });
    expect(response.status).toBe(401);
    expect(await error(response)).toMatch(/not this signer's/);
    expect([chain.reads - reads, chain.asked]).toEqual([4, 1]);

    // Under a name without stake nobody is asked anything: the node runs no call the sender shaped.
    const OUTSIDER = "0x00000000000000000000000000000000000c0ffe";
    response = await uploadAs(STRANGER, first, { headers: { [UPLOAD_HEADERS.signer]: OUTSIDER } });
    expect(response.status).toBe(401);
    expect(await error(response)).toMatch(/not this signer's/);
    expect(chain.asked).toBe(1);
    // A signature that brings code for an account not made yet (ERC-6492) is not looked into at all.
    const before = chain.reads;
    const wrapped = `0x${"ab".repeat(96)}${"6492".repeat(16)}`;
    response = await uploadAs(STRANGER, first, { headers: { [UPLOAD_HEADERS.signer]: AGENT.address, [UPLOAD_HEADERS.signature]: wrapped } });
    expect(response.status).toBe(401);
    expect([chain.reads - before, chain.asked]).toEqual([0, 1]);

    // A true signature of somebody with no stake in the deal.
    response = await uploadAs(STRANGER, first);
    expect(response.status).toBe(403);
    expect(await error(response)).toMatch(/no stake in this deal/);

    // An agent's signature for another body, or another root.
    response = await uploadAs(AGENT, first, { body: JSON.stringify({ ...first, uri: "https://elsewhere.example" }) });
    expect(response.status).toBe(401);
    expect(await error(response)).toMatch(/not the one that was signed for/);
    response = await uploadAs(AGENT, first, { headers: { [UPLOAD_HEADERS.root]: third.root } });
    expect(response.status).toBe(401);

    // An agent who has left the deal is an outsider again.
    chain.stake.delete(AGENT.address);
    expect((await uploadAs(AGENT, first)).status).toBe(403);
    expect(((await (await app.request(`${base}/epochs`)).json()) as { epochs: unknown[] }).epochs).toHaveLength(1);
  });

  it("an agent has room for a few files that wait for a vote, and only for the epoch that comes next", async () => {
    await upload(second, TOKEN); // served
    const proposal = (n: number, from = 100, to = 199) => epochFile(from, to, [{ account: ALICE, token: USDC, amount: BigInt(1_000 + n) }]);
    for (let n = 0; n < MAX_WAITING_FILES; n++) expect((await uploadAs(AGENT, proposal(n))).status).toBe(201);

    // One more of the same agent's is not kept: each could be as large as a file may be.
    let response = await uploadAs(AGENT, proposal(MAX_WAITING_FILES));
    expect(response.status).toBe(429);
    expect(await error(response)).toMatch(/4 files of this signer's wait for a vote/);
    // Another agent's room is its own, and the operator needs none.
    chain.stake.set(STRANGER.address, 1n);
    expect((await uploadAs(STRANGER, proposal(50))).status).toBe(201);
    expect((await upload(proposal(60), TOKEN)).status).toBe(201);

    // A file that does not start where the next epoch starts could not be published, and is not kept.
    response = await uploadAs(STRANGER, proposal(70, 150, 199));
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/the next epoch of this contract starts at block 100: a file from block 150 could not be published/);

    // One of them is voted in. The others can no longer be published; they go when the next proposal comes.
    chain.publish(proposal(1), 2_000);
    const roots = async () => ((await (await app.request(`${base}/epochs`)).json()) as { epochs: { root: string; status: string }[] }).epochs.map((e) => e.root);
    expect(await roots()).toHaveLength(MAX_WAITING_FILES + 3);
    expect((await uploadAs(AGENT, proposal(80, 200, 299))).status).toBe(201);
    const kept = await roots();
    // The published file, the operator's two, and the new proposal.
    expect(kept.sort()).toEqual([proposal(1).root, second.root, proposal(60).root, proposal(80, 200, 299).root].sort());
    // A published epoch's file is taken whatever waits: it is no proposal. (Lost and rebuilt, say.)
    for (let n = 0; n < MAX_WAITING_FILES - 1; n++) expect((await uploadAs(AGENT, proposal(90 + n, 200, 299))).status).toBe(201);
    expect((await uploadAs(AGENT, proposal(99, 200, 299))).status).toBe(429);
    chain.publish(proposal(99, 200, 299), 2_000);
    expect((await uploadAs(AGENT, proposal(99, 200, 299))).status).toBe(201);
  });

  it("a body with more parts than a file can have is refused before anything is made of it", async () => {
    const bytes = (text: string) => new TextEncoder().encode(text);
    // Thirty megabytes of these cost a gigabyte to parse, and were parsed before the missing root was noticed.
    expect(hasTooManyParts(bytes("[".repeat(EPOCH_LIMITS.allocations + 10_000)))).toBe(true);
    expect(hasTooManyParts(bytes("{},".repeat(EPOCH_LIMITS.allocations + 10_000)))).toBe(true);
    expect(hasTooManyParts(bytes(`[${"0,".repeat(3 * EPOCH_LIMITS.allocations + 100_000)}0]`))).toBe(true);
    // A full file is not: every allocation it may hold, every exclusion, a link of nothing but commas.
    const allocation = `{"account":"${ALICE}","token":"${USDC}","amount":"1"}`;
    const full =
      `{"version":1,"chainId":8453,"rewards":"${REWARDS}","index":"${USDC}","fromBlock":"1","toBlock":"2","windowStart":1,"windowEnd":2,` +
      `"excluded":[${Array.from({ length: EPOCH_LIMITS.excluded }, () => `"${ALICE}"`).join(",")}],"heldAs":[],` +
      `"totals":[${Array.from({ length: EPOCH_LIMITS.tokens }, () => `{"token":"${USDC}","total":"1"}`).join(",")}],` +
      `"floors":[${Array.from({ length: EPOCH_LIMITS.tokens }, () => `{"token":"${USDC}","least":"1","of":"1"}`).join(",")}],` +
      `"holders":1,"totalWeight":"1","root":"0x${"00".repeat(32)}","uri":"${",".repeat(EPOCH_LIMITS.uri)}",` +
      `"allocations":[${Array.from({ length: EPOCH_LIMITS.allocations }, () => allocation).join(",")}]}`;
    expect(hasTooManyParts(bytes(full))).toBe(false);

    // Over the wire: refused as a file, by whoever sends it.
    const response = await app.request(`${base}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${TOKEN}` },
      body: "[".repeat(EPOCH_LIMITS.allocations + 10_000),
    });
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/more parts than a full file has/);
  });

  it("is not a browser's business: no page makes its visitors upload", async () => {
    await upload(second, TOKEN);
    // A form or a plain-text request needs no permission from the service; such a body is not looked at.
    for (const type of ["text/plain", "application/x-www-form-urlencoded", "multipart/form-data", ""]) {
      const response = await app.request(`${base}/epochs`, {
        method: "POST",
        headers: { ...(type ? { "content-type": type } : {}), authorization: `Bearer ${TOKEN}` },
        body: JSON.stringify(first),
      });
      expect(response.status, type).toBe(415);
    }
    // And a JSON request from a page is refused by the browser itself: only reading is allowed across origins.
    const preflight = await app.request(`${base}/epochs`, {
      method: "OPTIONS",
      headers: { origin: "https://evil.example", "access-control-request-method": "POST", "access-control-request-headers": "content-type" },
    });
    expect(preflight.headers.get("access-control-allow-methods")).toBe("GET,HEAD,OPTIONS");
    // Reading stays open to any page.
    const read = await app.request(`${base}/epochs`, { headers: { origin: "https://app.example" } });
    expect(read.headers.get("access-control-allow-origin")).toBe("*");
  });

  it("checks one file at a time", async () => {
    const [a, b] = await Promise.all([upload(first, TOKEN), upload(second, TOKEN)]);
    expect([a.status, b.status].sort()).toEqual([201, 429]);
    expect(await error(a.status === 429 ? a : b)).toMatch(/another file is being checked/);
    // Afterwards the next one is taken.
    expect((await upload(a.status === 429 ? first : second, TOKEN)).status).toBe(201);
  });

  it("says how large a file may be when one is larger", async () => {
    app = createApp({ store: await emptyStore(), clientFor: (id) => (id === CHAIN_ID ? chain.client() : undefined), uploadToken: TOKEN, maxUpload: 512 });
    const response = await upload(first, TOKEN);
    expect(response.status).toBe(413);
    expect(await error(response)).toMatch(/larger than the 0 MB a file may be/);
  });

  it("holds a file to what the chain says of it", async () => {
    await upload(second, TOKEN);
    chain.publish(first, 2_000);

    // The allocations are the real ones, so the root is right; the rest is not.
    const inflated = { ...first, totals: first.totals.map((t) => ({ ...t, total: (BigInt(t.total) + 1n).toString() })) };
    let response = await upload(inflated, TOKEN); // not even from the operator
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/totals/);

    response = await uploadAs(AGENT, { ...first, index: "0x5555555555555555555555555555555555555555" });
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/holders of another token/);

    response = await uploadAs(AGENT, { ...first, windowStart: first.windowStart + 1 });
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/window times are not those of its blocks/);

    response = await uploadAs(AGENT, { ...first, uri: "javascript:alert(1)\u202e" });
    expect(response.status).toBe(400);
    expect(await error(response)).toMatch(/uri is not a short line of text/);
  });

  it("keeps the first file an agent gave for a root unless the operator replaces it", async () => {
    await upload(second, TOKEN);
    chain.publish(first, 2_000);
    const mine = { ...first, uri: "https://mine.example/epoch" };
    const theirs = { ...first, uri: "https://theirs.example/epoch" };
    const stored = async () => ((await (await app.request(`${base}/epochs/${first.root}`)).json()) as { uri: string }).uri;

    expect((await uploadAs(AGENT, theirs)).status).toBe(201);
    // A second agent upload changes nothing...
    const again = await uploadAs(AGENT, mine);
    expect(again.status).toBe(200);
    expect(await again.json()).toMatchObject({ stored: false });
    expect(await stored()).toBe(theirs.uri);
    // ...the operator's does.
    expect((await upload(mine, TOKEN)).status).toBe(201);
    expect(await stored()).toBe(mine.uri);
  });

  it("takes a proposal whose root an earlier epoch already carries", async () => {
    // The same holders and the same total in two epochs give the same root twice.
    await upload(second, TOKEN);
    chain.publish(second, 500);
    const next = { ...second, fromBlock: "300", toBlock: "399", windowStart: 600, windowEnd: 800 };

    const response = await upload(next, TOKEN);
    expect(response.status).toBe(201);
    // An agent's copy for yet another range changes nothing: the root already has its file.
    const other = await uploadAs(AGENT, { ...second, fromBlock: "400", toBlock: "499" });
    expect(await other.json()).toEqual({ root: second.root, stored: false });

    // Until it is published it describes no epoch; afterwards its own, not the earlier one.
    const list = async () =>
      (await (await app.request(`${base}/epochs`)).json()) as {
        epochs: { epochId: string | null; status: string; fromBlock: string }[];
        missing: { epochId: string }[];
      };
    expect((await list()).epochs).toEqual([expect.objectContaining({ fromBlock: "300", epochId: null, status: "unpublished" })]);
    // The earlier epoch carries the same root for other blocks: this file is not its file, so it is missing.
    expect((await list()).missing).toEqual([expect.objectContaining({ epochId: "1" })]);
    chain.publish(next, 600);
    expect((await list()).epochs).toEqual([expect.objectContaining({ fromBlock: "300", epochId: "2", status: "claimable" })]);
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

    // A claim the API prepares says where it came from: DAC.cloud's Base Builder Code ends it.
    expect(readBuilderCodes(view.transaction!.data)).toEqual([DAC_CLOUD_BUILDER_CODE]);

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

  it("hands out the claims of one token alone on request", async () => {
    // A token that refuses to pay this holder fails every transaction it is part of.
    await upload(first, TOKEN);
    chain.publish(first, 500);
    const view = async (query: string) =>
      (await (await app.request(`${base}/accounts/${ALICE}${query}`)).json()) as {
        transaction: { data: `0x${string}`; claims: number } | null;
        transactions: { claims: number }[];
      };
    const tokensIn = (data: `0x${string}`) =>
      (decodeFunctionData({ abi: rewardsAbi, data }).args[0] as readonly { token: string }[]).map((c) => c.token);

    const all = await view("");
    expect(all.transactions).toHaveLength(1);
    expect(all.transaction).toMatchObject({ claims: 2 });
    expect(tokensIn(all.transaction!.data).sort()).toEqual([MAIN, USDC].sort());

    const one = await view(`?token=${MAIN}`);
    expect(tokensIn(one.transaction!.data)).toEqual([MAIN]);
    expect((await view(`?token=0x${"99".repeat(20)}`)).transaction).toBeNull();
    expect((await app.request(`${base}/accounts/${ALICE}?token=nonsense`)).status).toBe(400);
  });

  it("counts a proposal as proposed, and as owed only once it is published", async () => {
    await upload(first, TOKEN);
    const usdc = async () => {
      const response = await app.request(`${base}/accounts/${ALICE}`);
      expect(response.headers.get("cache-control")).toBe("no-store");
      const view = (await response.json()) as { totals: Record<string, string>[] };
      return view.totals.find((t) => t.token === USDC)!;
    };

    // A file nobody has voted on may never pass: it is not owed, not pending.
    expect(await usdc()).toMatchObject({ proposed: "60", allocated: "0", pending: "0", claimable: "0" });
    chain.publish(first, 2_000);
    expect(await usdc()).toMatchObject({ proposed: "0", allocated: "60", pending: "60", claimable: "0" });
    now = 2_000;
    expect(await usdc()).toMatchObject({ proposed: "0", allocated: "60", pending: "0", claimable: "60" });
  });

  it("offers a root that was cancelled and published again under its new epoch only", async () => {
    await upload(first, TOKEN);
    chain.publish(first, 500, { cancelled: true });
    chain.publish(first, 600);

    const view = (await (await app.request(`${base}/accounts/${ALICE}`)).json()) as {
      totals: { token: string; allocated: string; claimable: string }[];
      allocations: { epochId: string; status: string }[];
      transaction: { data: `0x${string}` };
    };
    expect(view.allocations.map((a) => [a.epochId, a.status])).toEqual([
      ["2", "claimable"],
      ["2", "claimable"],
    ]);
    expect(view.totals.find((t) => t.token === USDC)).toMatchObject({ allocated: "60", claimable: "60" });
    const claims = decodeFunctionData({ abi: rewardsAbi, data: view.transaction.data }).args[0] as readonly { epochId: bigint }[];
    expect(claims.every((c) => c.epochId === 2n)).toBe(true);
  });

  it("lists the live epochs it has no file for", async () => {
    // Epoch 1 was published, and nobody gave this service its allocations.
    await upload(second, TOKEN);
    chain.publish(first, 500);
    chain.publish(third, 600, { cancelled: true });

    const list = (await (await app.request(`${base}/epochs`)).json()) as { epochs: unknown[]; missing: Record<string, string>[] };
    expect(list.epochs).toHaveLength(1);
    expect(list.missing).toEqual([{ epochId: "1", root: first.root, status: "claimable", fromBlock: "100", toBlock: "199" }]);

    // One of the deal's agents supplies them (anyone can rebuild the file from the chain), and the gap closes.
    expect((await upload(first)).status).toBe(401);
    expect((await uploadAs(AGENT, first)).status).toBe(201);
    expect(((await (await app.request(`${base}/epochs`)).json()) as { missing: unknown[] }).missing).toEqual([]);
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

  it("answers 502 when the chain fails halfway through an account's claims", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    await upload(first, TOKEN);
    chain.publish(first, 500);
    chain.down = true;
    const response = await app.request(`${base}/accounts/${ALICE}`);
    expect(response.status).toBe(502);
    expect(await error(response)).toBe("could not read the rewards contract on-chain");
  });

  it("remembers a contract's epochs for a while, and never a failed read", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    vi.useFakeTimers({ now: 1_000_000 });
    try {
      const cached = createApp({ store: await emptyStore(), clientFor: () => chain.client(), uploadToken: TOKEN, now: () => now, epochsTtl: 5_000 });
      const post = (file: unknown) =>
        cached.request(`${base}/epochs`, {
          method: "POST",
          headers: { "content-type": "application/json", authorization: `Bearer ${TOKEN}` },
          body: JSON.stringify(file),
        });
      const status = async () =>
        ((await (await cached.request(`${base}/epochs`)).json()) as { epochs: { status: string }[] }).epochs[0]?.status;
      await post(second);

      // A failed read is not remembered: the next request asks the chain again.
      vi.advanceTimersByTime(10_000);
      chain.down = true;
      expect((await cached.request(`${base}/epochs`)).status).toBe(502);
      chain.down = false;
      expect(await status()).toBe("unpublished");

      // Within the window an answer may be a few seconds old; after it, it is fresh.
      chain.publish(second, 500);
      expect(await status()).toBe("unpublished");
      vi.advanceTimersByTime(5_001);
      expect(await status()).toBe("claimable");
    } finally {
      vi.useRealTimers();
    }
  });

  it("reads a contract's epochs once for requests that arrive together", async () => {
    const cached = createApp({
      store: await emptyStore(),
      clientFor: () => chain.client(),
      uploadToken: TOKEN,
      now: () => now,
      clock: () => clock,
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
