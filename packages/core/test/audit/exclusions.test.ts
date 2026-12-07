// Who is left out of an epoch: the rules the audit of 2026-11 found holes in, as they stand now.
import { describe, expect, it } from "vitest";
import { getAddress, type Address, type PublicClient } from "viem";
import {
  BASE_MAINNET,
  buildEpoch,
  computeWeights,
  DEAD_ADDRESS,
  largestPayees,
  recomputeEpoch,
  type Transfer,
  payeesFrom,
} from "../../src/index.ts";
import { DEAL, FakeChain, REWARDS, TREASURY, ZERO } from "../fake.ts";

const INDEX = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const TOKEN = getAddress("0xF77Ed8624B9b07aC71Bdc5FF92832539f9707Ba3");
const WRAPPED = getAddress("0x00000000000000000000000000000000000077a9");
const USDC = getAddress(BASE_MAINNET.usdc);
const POOL = getAddress(BASE_MAINNET.poolManager);
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const BOB = getAddress("0x0000000000000000000000000000000000000b0b");

const paid = (file: { allocations: { account: Address; amount: string }[] }) =>
  Object.fromEntries(file.allocations.map((a) => [getAddress(a.account), a.amount]));

const verify: typeof recomputeEpoch = (file, client, loadTransfers, options = {}) =>
  recomputeEpoch(file, client, loadTransfers, { minSeconds: 0, ...options });

describe("excluded addresses are compared as addresses, however a history writes them", () => {
  // Blocks 100..199, one per second.
  const window = { fromBlock: 100n, toBlock: 199n, start: 1000, end: 1100 };
  const t = (block: number, logIndex: number, from: Address, to: Address, value: bigint): Transfer => ({
    blockNumber: BigInt(block), logIndex, timestamp: 900 + block, from, to, value,
  });

  it("a history in lower case (an indexer's database, a subgraph) leaves the same accounts out", () => {
    const history = [t(50, 0, ZERO, ALICE, 100n), t(51, 0, ZERO, POOL, 900n), t(52, 0, ZERO, getAddress(DEAD_ADDRESS), 1_000n)];
    const excluded = [ZERO, POOL, DEAD_ADDRESS];
    expect([...computeWeights(history, window, excluded).byAccount.keys()]).toEqual([ALICE]);
    expect([...computeWeights(history, window, excluded.map((a) => a.toLowerCase() as Address)).byAccount.keys()]).toEqual([ALICE]);

    const lower = history.map((x) => ({ ...x, from: x.from.toLowerCase() as Address, to: x.to.toLowerCase() as Address }));
    const w = computeWeights(lower, window, excluded);
    // One spelling comes out, the checksummed one, and neither the pool manager nor the burn address holds.
    expect([...w.byAccount.keys()]).toEqual([ALICE]);
    expect(w.total).toBe(100n * 100n);
  });

  it("an epoch built with such a loader pays the same holders, and verifies with any loader", async () => {
    const chain = new FakeChain("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n).move(INDEX, 51, ZERO, POOL, 900n);
    const lowerCase = async (token: Address, toBlock: bigint) =>
      (await chain.loadTransfers(token, toBlock)).map((x) => ({ ...x, from: x.from.toLowerCase() as Address, to: x.to.toLowerCase() as Address }));

    const input = { client: chain.client(), rewards: REWARDS, totals: [{ token: USDC, total: 1_000n }], toBlock: 199n };
    const honest = await buildEpoch({ ...input, loadTransfers: chain.loadTransfers });
    const file = await buildEpoch({ ...input, loadTransfers: lowerCase });
    expect(paid(file)).toEqual({ [ALICE]: "1000" });
    expect(file.root).toBe(honest.root);
    expect((await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS })).matches).toBe(true);
    expect((await verify(file, chain.client(), lowerCase, { rewards: REWARDS })).matches).toBe(true);
  });
});

describe("a liquidity pool of the token is not a holder, whoever's it is", () => {
  // The shape of a live index (AI12 at block 56526757, measured for the audit): 33.6% of the supply in the
  // Uniswap V3 pool AI12/USDC 0x1888d97c01AbF8A2a8cae539076739Cf3b637fD0, 23.6% in Uniswap v4's PoolManager.
  const V3_POOL = getAddress("0x1888d97c01AbF8A2a8cae539076739Cf3b637fD0");
  const shaped = () =>
    new FakeChain("index", INDEX)
      .move(INDEX, 50, ZERO, V3_POOL, 336n)
      .move(INDEX, 51, ZERO, POOL, 236n)
      .move(INDEX, 52, ZERO, ALICE, 214n)
      .move(INDEX, 53, ZERO, BOB, 214n);
  const input = (chain: FakeChain) => ({
    client: chain.client(),
    rewards: REWARDS,
    loadTransfers: chain.loadTransfers,
    totals: [{ token: USDC, total: 1_000_000n }],
    toBlock: 199n,
  });

  it("a pool that names the token as one of its two is found on the chain and left out", async () => {
    const chain = shaped();
    chain.pools.set(V3_POOL, [INDEX, USDC]);
    const file = await buildEpoch(input(chain));
    // Nothing of the epoch goes to a contract that could not take it out again.
    expect(paid(file)).toEqual({ [ALICE]: "500000", [BOB]: "500000" });
    expect(file.excluded).toContain(V3_POOL);
    expect(file.excluded).toContain(POOL);
    // Whoever verifies finds the same pool by the same rule: nothing to accept by name.
    const verdict = await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(verdict).toMatchObject({ matches: true, problems: [], extraExclusions: [] });
  });

  it("the pool's other side does not matter, nor which of the two the token is", async () => {
    const chain = shaped();
    chain.pools.set(V3_POOL, [USDC, INDEX]);
    expect(paid(await buildEpoch(input(chain)))).toEqual({ [ALICE]: "500000", [BOB]: "500000" });
  });

  it("a pool of two other tokens that happens to hold the index is an account like any other", async () => {
    const chain = shaped();
    chain.pools.set(V3_POOL, [USDC, TOKEN]);
    const file = await buildEpoch(input(chain));
    expect(file.excluded).not.toContain(V3_POOL);
    expect(paid(file)[V3_POOL]).toBe("439790");
  });

  it("a file that pays the pool does not verify: the rule is the chain's, not the builder's", async () => {
    const chain = shaped();
    // Built while nothing said the account was a pool...
    const file = await buildEpoch(input(chain));
    expect(paid(file)[V3_POOL]).toBe("439790");
    // ...and verified on a chain where it says so itself.
    chain.pools.set(V3_POOL, [INDEX, USDC]);
    const verdict = await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS });
    expect(verdict.matches).toBe(false);
    expect(verdict.problems.join(" ")).toMatch(new RegExp(`counts ${V3_POOL} as holders`));
  });

  it("a contract that pools the index some other way has to be named, and is shown for what it is", async () => {
    // A lending market or a vault does not name two tokens. Nothing finds it by rule.
    const chain = shaped();
    chain.contracts.add(V3_POOL);
    const file = await buildEpoch(input(chain));
    expect(paid(file)[V3_POOL]).toBe("439790");
    // What build and verify show: the largest payee is a contract, with 44% of the epoch.
    expect(await largestPayees(chain.client(), file, 2)).toEqual([
      { account: V3_POOL, bps: 4397, contract: true },
      { account: BOB, bps: 2801, contract: false },
    ]);

    // Left out by name, and accepted by name by whoever verifies.
    const without = await buildEpoch({ ...input(chain), exclude: [V3_POOL] });
    expect(paid(without)).toEqual({ [ALICE]: "500000", [BOB]: "500000" });
    expect((await verify(without, chain.client(), chain.loadTransfers, { rewards: REWARDS })).matches).toBe(false);
    expect((await verify(without, chain.client(), chain.loadTransfers, { rewards: REWARDS, acceptExclusions: [V3_POOL] })).matches).toBe(true);
  });

  it("an account with a key that has delegated to some code (EIP-7702) is its owner's, not a contract", async () => {
    const chain = shaped();
    chain.delegated.add(V3_POOL);
    const file = await buildEpoch(input(chain));
    expect((await largestPayees(chain.client(), file, 1))[0]).toEqual({ account: V3_POOL, bps: 4397, contract: false });
  });

  it("an account too small to matter is not asked what it is", async () => {
    // One part in a hundred thousand of the weight: a pool there takes next to nothing, and is not looked at.
    const chain = new FakeChain("index", INDEX).move(INDEX, 50, ZERO, V3_POOL, 1n).move(INDEX, 52, ZERO, ALICE, 100_000n);
    chain.pools.set(V3_POOL, [INDEX, USDC]);
    const file = await buildEpoch(input(chain));
    expect(file.excluded).not.toContain(V3_POOL);
    expect(paid(file)[V3_POOL]).toBe("9");
  });
});

describe("an answer that did not come is never taken for no", () => {
  const V3_POOL = getAddress("0x1888d97c01AbF8A2a8cae539076739Cf3b637fD0");
  const shaped = () => {
    const chain = new FakeChain("index", INDEX)
      .move(INDEX, 50, ZERO, V3_POOL, 336n)
      .move(INDEX, 52, ZERO, ALICE, 332n)
      .move(INDEX, 53, ZERO, BOB, 332n);
    chain.pools.set(V3_POOL, [INDEX, USDC]);
    return chain;
  };
  const input = (chain: FakeChain) => ({
    client: chain.client(),
    rewards: REWARDS,
    loadTransfers: chain.loadTransfers,
    totals: [{ token: USDC, total: 1_000_000n }],
    toBlock: 199n,
  });

  it("the question to the holders does not come back: no file is built, and none verifies", async () => {
    const chain = shaped();
    const file = await buildEpoch(input(chain));
    expect(paid(file)).toEqual({ [ALICE]: "500000", [BOB]: "500000" });
    // Read as answers, a failed call would say "nobody is a pool", and the pool would take a third.
    chain.probeDown = true;
    await expect(buildEpoch(input(chain))).rejects.toThrow(/could not ask the chain which of 3 holders are liquidity pools/);
    await expect(verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS })).rejects.toThrow(/could not ask the chain/);
  });

  it("an account that will not answer stops nobody: it is no pool, the pool beside it still is, and the epoch is built", async () => {
    // What the probe is for (src/tooling/PoolProbe.sol, test/PoolProbe.t.sol): an account that spends the
    // gas of its own question, or fails, takes nothing from the next one's. Asked one by one from outside,
    // such an account could not be told from a node that failed, and holding a ten-thousandth of the
    // token in it would have stopped every epoch from being built.
    const chain = shaped();
    const burner = getAddress("0x000000000000000000000000000000000000b00b");
    chain.move(INDEX, 54, ZERO, burner, 100n);
    chain.unanswering.add(burner);
    chain.contracts.add(burner);
    const file = await buildEpoch(input(chain));
    expect(file.excluded).toContain(V3_POOL);
    expect(Object.keys(paid(file)).sort()).toEqual([ALICE, BOB, burner].sort());
    expect((await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS, minSeconds: 0 })).rootMatches).toBe(true);
    // Left out by name, as any contract that is not a holder in its own right.
    expect(Object.keys(paid(await buildEpoch({ ...input(chain), exclude: [burner] }))).sort()).toEqual([ALICE, BOB].sort());
  });

  it("the batch asked of the DAC and of Bankr fails as a whole, and so does the build", async () => {
    const chain = shaped();
    const other = getAddress("0x000000000000000000000000000000000000c0de");
    chain.move(INDEX, 54, ZERO, other, 200n);
    chain.controlled.add(other);
    chain.batching = true;
    const file = await buildEpoch(input(chain));
    expect(Object.keys(paid(file)).sort()).toEqual([ALICE, BOB].sort());

    // Read as answers, a failed batch would say "nobody is the DAC's": the other deal's contract would be paid.
    chain.batchDown = true;
    await expect(buildEpoch(input(chain))).rejects.toThrow(/rate limited|HTTP request failed/);
    await expect(verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS })).rejects.toThrow(/rate limited|HTTP request failed/);
  });
});

describe("every contract that takes a hundredth of an epoch is looked at, however many payees stand above it", () => {
  it("the twelfth of twelve equal holders is a contract: it is found, where the ten largest alone were looked at before", async () => {
    const chain = new FakeChain("index", INDEX);
    const holders = Array.from({ length: 12 }, (_, n) => getAddress(`0x${(0xa000 + n).toString(16).padStart(40, "0")}`));
    holders.forEach((holder, n) => chain.move(INDEX, 50 + n, ZERO, holder, 1_000n));
    // Sorted as the payees are, the last of them: a vault of some kind, which no rule knows.
    const vault = [...holders].sort((a, b) => (a < b ? -1 : 1)).at(-1)!;
    chain.contracts.add(vault);
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 120_000n }],
      toBlock: 199n,
    });
    const top = await largestPayees(chain.client(), file, 10);
    expect(top.some((p) => p.contract)).toBe(false);
    const all = await payeesFrom(chain.client(), file);
    expect(all).toHaveLength(12);
    expect(all.filter((p) => p.contract).map((p) => p.account)).toEqual([vault]);
    // Below a hundredth nobody is asked: a file can pay two hundred thousand accounts.
    expect(await payeesFrom(chain.client(), file, 900)).toEqual([]);
  });
});

describe("the DAC's own contracts are not holders, whichever of its deals they belong to", () => {
  it("a token deal does not pay the DAC's main token held by another deal's rewards contract", async () => {
    // A DAC on TOKEN, whose main token is TOKEN wrapped. It runs this token deal, and an index deal
    // whose holders' budget (the kernel's deal reward pool, paid in the main token) sits in that
    // deal's own IndexHolderRewards contract, which the kernel lists as the DAC's own.
    const OTHER_REWARDS = getAddress("0x0000000000000000000000000000000000fee2d5");
    const chain = new FakeChain("token", TOKEN, WRAPPED)
      .move(TOKEN, 50, ZERO, ALICE, 100n)
      .move(TOKEN, 51, ZERO, BOB, 100n)
      // 300 TOKEN wrapped and sitting in the other deal's rewards contract.
      .move(TOKEN, 60, ZERO, WRAPPED, 300n)
      .move(WRAPPED, 60, ZERO, OTHER_REWARDS, 300n)
      // The treasury's wrapped tokens earn nothing, as intended.
      .move(TOKEN, 61, ZERO, WRAPPED, 5_000n)
      .move(WRAPPED, 61, ZERO, TREASURY, 5_000n);
    chain.controlled.add(OTHER_REWARDS);

    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      toBlock: 199n,
    });
    expect(paid(file)).toEqual({ [ALICE]: "500", [BOB]: "500" });
    expect(file.excluded).toContain(OTHER_REWARDS);
    expect(file.excluded).toContain(TREASURY);
    expect(file.excluded).toContain(DEAL);
    expect((await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS })).matches).toBe(true);
  });

  it("leaves out what Bankr's launch factory calls its own: a Launch v4 token's vesting escrow holds the unvested allocation", async () => {
    const ESCROW = getAddress("0x00000000000000000000000000000000000e5c70");
    const chain = new FakeChain("token", TOKEN)
      .move(TOKEN, 50, ZERO, ALICE, 100n)
      .move(TOKEN, 51, ZERO, BOB, 100n)
      .move(TOKEN, 52, ZERO, ESCROW, 15_000n);
    chain.bankrSuite.add(ESCROW);

    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      toBlock: 199n,
    });
    expect(paid(file)).toEqual({ [ALICE]: "500", [BOB]: "500" });
    expect(file.excluded).toContain(ESCROW);
    expect((await verify(file, chain.client(), chain.loadTransfers, { rewards: REWARDS })).matches).toBe(true);
  });
});
