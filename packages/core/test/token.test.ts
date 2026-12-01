import { describe, expect, it } from "vitest";
import { decodeFunctionData, erc20Abi, getAddress, toFunctionSelector, type Address, type PublicClient } from "viem";
import {
  BASE_MAINNET,
  buildEpoch,
  checkEpochFile,
  commitTransactions,
  computeWeights,
  DAC_CLOUD_BUILDER_CODE,
  DAC_MESSAGE,
  bankrBuckets,
  bankrEscrowAbi,
  bankrLedgerAbi,
  dopplerFeesAbi,
  holderScope,
  DELAYED_PROPOSALS,
  mergeTransfers,
  poolIdOf,
  PROPOSAL,
  proposals,
  readBuilderCodes,
  readTokenPool,
  readVesting,
  releaseTransaction,
  recomputeEpoch,
  tokenExclusions,
  type Transfer,
} from "../src/index.ts";
import { FakeChain } from "./fake.ts";

// The fake chain makes a block a second, so its epochs are minutes long: the
// rule that an epoch covers at least an hour has a test of its own.
const recompute: typeof recomputeEpoch = (file, client, loadTransfers, options = {}) =>
  recomputeEpoch(file, client, loadTransfers, { minSeconds: 0, ...options });


const ZERO = "0x0000000000000000000000000000000000000000" as Address;
const TOKEN = "0xF77Ed8624B9b07aC71Bdc5FF92832539f9707Ba3" as Address; // Index Maxi
const INDEX = "0x4dA646F0D27bEc4731e92429e5073E89C94585B4" as Address; // BBULL
const WRAPPED = getAddress("0x00000000000000000000000000000000000077a9");
const DEAL = getAddress("0x000000000000000000000000000000000000dea1");
const REWARDS = getAddress("0x00000000000000000000000000000000000feed5");
const PROXY = getAddress("0x000000000000000000000000000000000000f00d");
const DAC = getAddress("0x0000000000000000000000000000000000000dac");
const TREASURY = getAddress("0x00000000000000000000000000000000007ea5e7");
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const BOB = getAddress("0x0000000000000000000000000000000000000b0b");

const MAXI_KEY = { currency0: INDEX, currency1: TOKEN, fee: 8388608, tickSpacing: 200, hooks: BASE_MAINNET.dopplerFees };
const MAXI_POOL_ID = "0x2c64be26c727753322c0e0d74f5514093f182d16a8f4284ad5cc6e67bff54598";

let logIndex = 0;
const t = (block: number, timestamp: number, from: Address, to: Address, value: bigint): Transfer => ({
  blockNumber: BigInt(block),
  logIndex: logIndex++,
  timestamp,
  from,
  to,
  value,
});

describe("poolIdOf", () => {
  it("gives the id Uniswap v4 uses for Index Maxi's pool", () => {
    expect(poolIdOf(MAXI_KEY)).toBe(MAXI_POOL_ID);
  });
});

describe("token deal proposal types", () => {
  it("match the selectors in BnkrIndexTypes.sol", () => {
    expect(PROPOSAL.TRANSFER_PROXY).toBe(toFunctionSelector("transferProxy()"));
    expect(DAC_MESSAGE.TRANSFER_PROXY).toBe(toFunctionSelector("dacTransferProxy()"));
    expect(proposals.transferProxy(BOB)).toEqual({
      typ: PROPOSAL.TRANSFER_PROXY,
      target: getAddress(BOB),
      i: `0x${"00".repeat(32)}`,
      data: "0x",
    });
  });
});

describe("the proposals that wait", () => {
  it("are the three that hand a role to somebody else, as in BnkrRewardsDealBase._waits", () => {
    expect(DELAYED_PROPOSALS).toEqual([
      toFunctionSelector("setFeeRecipient()"),
      toFunctionSelector("transferRebalancer()"),
      toFunctionSelector("transferProxy()"),
    ]);
    expect(DELAYED_PROPOSALS).not.toContain(PROPOSAL.PROPOSE_REBALANCE);
    expect(DELAYED_PROPOSALS).not.toContain(PROPOSAL.PUBLISH_EPOCH);
  });
});

describe("tokenExclusions", () => {
  it("leaves out the escrow, the pool, Doppler, the proxy, the treasury and the wrapper", () => {
    const excluded = tokenExclusions({ token: TOKEN, deal: DEAL, rewards: REWARDS, proxy: PROXY, treasury: TREASURY, wrapped: WRAPPED });
    for (const a of [ZERO, TOKEN, DEAL, REWARDS, PROXY, TREASURY, WRAPPED, BASE_MAINNET.poolManager, BASE_MAINNET.dopplerFees]) {
      expect(excluded).toContain(getAddress(a));
    }
    expect(new Set(excluded).size).toBe(excluded.length);
  });

  it("has no wrapper to leave out in a DAC with its own main token", () => {
    const excluded = tokenExclusions({ token: TOKEN, deal: DEAL, rewards: REWARDS, proxy: PROXY, treasury: TREASURY });
    expect(excluded).not.toContain(getAddress(WRAPPED));
  });
});

describe("holding a token and its wrapped form", () => {
  // Blocks 100..199, one per second: the window runs from second 1000 to second 1100.
  const window = { fromBlock: 100n, toBlock: 199n, start: 1000, end: 1100 };

  it("costs a holder nothing to wrap in the middle of the window", () => {
    const token = [
      t(50, 950, ZERO, ALICE, 10n),
      t(51, 951, ZERO, BOB, 10n),
      t(140, 1040, ALICE, WRAPPED, 6n), // Alice wraps 6 to vote
    ];
    const wrapped = [t(140, 1040, ZERO, ALICE, 6n)];

    const w = computeWeights(mergeTransfers([token, wrapped]), window, [ZERO, WRAPPED]);
    expect(w.byAccount.get(ALICE)).toBe(10n * 100n);
    expect(w.byAccount.get(BOB)).toBe(10n * 100n);
  });

  it("without the wrapped history the wrapper would take the holder's share", () => {
    const token = [t(50, 950, ZERO, ALICE, 10n), t(140, 1040, ALICE, WRAPPED, 6n)];
    const w = computeWeights(token, window, [ZERO, WRAPPED]);
    expect(w.byAccount.get(ALICE)).toBe(10n * 40n + 4n * 60n);
  });

  it("keeps chain order when an unwrap and a transfer share a block", () => {
    const token = [t(50, 950, ZERO, ALICE, 10n), t(60, 960, ALICE, WRAPPED, 10n)];
    const wrapped = [t(60, 960, ZERO, ALICE, 10n)];
    // Block 150: Alice unwraps (wrapped burn, then the token back), then sends it all to Bob.
    wrapped.push(t(150, 1050, ALICE, ZERO, 10n));
    token.push(t(150, 1050, WRAPPED, ALICE, 10n), t(150, 1050, ALICE, BOB, 10n));

    const w = computeWeights(mergeTransfers([token, wrapped]), window, [ZERO, WRAPPED]);
    expect(w.byAccount.get(ALICE)).toBe(10n * 50n);
    expect(w.byAccount.get(BOB)).toBe(10n * 50n);
  });
});

describe("holderScope", () => {
  it("reads a token deal's proxy, treasury and wrapper", async () => {
    const scope = await holderScope(new FakeChain("token", TOKEN, WRAPPED).client(), TOKEN, DEAL, REWARDS);
    expect(scope.heldAs).toEqual([getAddress(WRAPPED)]);
    expect(scope.excluded).toContain(getAddress(TREASURY));
    expect(scope.excluded).toContain(getAddress(PROXY));
    expect(scope.excluded).toContain(getAddress(WRAPPED));
  });

  it("has nothing held in another form when the DAC does not wrap the token", async () => {
    const scope = await holderScope(new FakeChain("token", TOKEN).client(), TOKEN, DEAL, REWARDS);
    expect(scope.heldAs).toEqual([]);
    expect(scope.excluded).toContain(getAddress(TREASURY));
  });

  it("uses the index rules for a deal that names the index as its vault", async () => {
    const scope = await holderScope(new FakeChain("index", INDEX).client(), INDEX, DEAL, REWARDS);
    expect(scope.heldAs).toEqual([]);
    expect(scope.excluded).toContain(getAddress(BASE_MAINNET.hook));
    expect(scope.excluded).not.toContain(getAddress(TREASURY));
  });

  it("refuses a deal that is about something else, rather than guess its kind", async () => {
    // The deal's token is TOKEN; the rewards contract claims to pay holders of INDEX.
    await expect(holderScope(new FakeChain("token", TOKEN).client(), INDEX, DEAL, REWARDS)).rejects.toThrow(/cannot tell what kind/);
    await expect(holderScope(new FakeChain("index", INDEX).client(), TOKEN, DEAL, REWARDS)).rejects.toThrow(/cannot tell what kind/);
  });

  it("does not mistake a failing RPC for either kind", async () => {
    const client = { readContract: async () => Promise.reject(new Error("socket hang up")) } as unknown as PublicClient;
    await expect(holderScope(client, TOKEN, DEAL, REWARDS)).rejects.toThrow("socket hang up");
  });

  it("reads the rules as they stood at the epoch's last block", async () => {
    const chain = new FakeChain("token", TOKEN, WRAPPED);
    const asked: (bigint | undefined)[] = [];
    const client = chain.client();
    const read = client.readContract.bind(client);
    client.readContract = (async (call: { blockNumber?: bigint }) => {
      asked.push(call.blockNumber);
      return read(call as never);
    }) as never;

    await holderScope(client, TOKEN, DEAL, REWARDS, 199n);
    expect(asked.length).toBeGreaterThan(0);
    expect(asked.every((block) => block === 199n)).toBe(true);
  });
});

describe("an epoch for a token whose DAC wraps it", () => {
  const chain = new FakeChain("token", TOKEN, WRAPPED)
    .move(TOKEN, 50, ZERO, ALICE, 100n)
    .move(TOKEN, 51, ZERO, BOB, 100n)
    .move(TOKEN, 120, ALICE, WRAPPED, 100n) // Alice wraps everything
    .move(WRAPPED, 120, ZERO, ALICE, 100n)
    .move(TOKEN, 130, ZERO, TREASURY, 500n); // the treasury's tokens earn nothing

  it("pays the holder who wrapped the same as the one who did not", async () => {
    const file = await buildEpoch({
      client: chain.client(),
      rewards: REWARDS,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: INDEX, total: 1_000n }],
      toBlock: 199n,
    });

    expect(file.heldAs).toEqual([getAddress(WRAPPED)]);
    expect(file.holders).toBe(2);
    const amounts = Object.fromEntries(file.allocations.map((a) => [a.account, a.amount]));
    expect(amounts[getAddress(ALICE)]).toBe("500");
    expect(amounts[getAddress(BOB)]).toBe("500");
    checkEpochFile(file);

    // Anyone recomputing it loads the same two histories and gets the same root.
    const again = await recompute(file, chain.client(), chain.loadTransfers);
    expect(again.problems).toEqual([]);
    expect(again.matches).toBe(true);
  });
});

describe("commitTransactions", () => {
  const RECIPIENT = "0xa384b2Eb96e10ada169291cD04Ee6A157781146a" as Address;

  function client(feeShare: bigint, total: bigint, released: bigint): PublicClient {
    return {
      getChainId: async () => 8453,
      readContract: async ({ functionName }: { functionName: string }) => {
        switch (functionName) {
          case "getState":
            return [INDEX, 0n, ZERO, "0x", 2, MAXI_KEY, 0];
          case "getShares":
            return feeShare;
          case "vestingOf":
            return [total, released];
          case "computeAvailableVestedAmount":
            return 0n;
          case "vestingStart":
            return 1_794_440_545n;
          case "vestingSchedules":
            return [2_592_000n, 31_536_000n];
          default:
            throw new Error(`unexpected read ${functionName}`);
        }
      },
    } as unknown as PublicClient;
  }

  it("moves the fee rights and approves exactly what is still locked", async () => {
    const { transactions, locked } = await commitTransactions(client(95n * 10n ** 16n, 15_000n, 4_000n), {
      token: TOKEN,
      proxy: PROXY,
      recipient: RECIPIENT,
    });
    expect(locked).toBe(11_000n);
    expect(transactions).toHaveLength(2);

    expect(transactions[0]!.to).toBe(BASE_MAINNET.dopplerFees);
    const move = decodeFunctionData({ abi: dopplerFeesAbi, data: transactions[0]!.data });
    expect(move.functionName).toBe("updateBeneficiary");
    expect(move.args).toEqual([MAXI_POOL_ID, getAddress(PROXY)]);

    expect(transactions[1]!.to).toBe(getAddress(TOKEN));
    const approve = decodeFunctionData({ abi: erc20Abi, data: transactions[1]!.data });
    expect(approve.functionName).toBe("approve");
    expect(approve.args).toEqual([getAddress(PROXY), 11_000n]);

    // Whoever sends them, both say where they were prepared.
    for (const tx of transactions) expect(readBuilderCodes(tx.data)).toEqual([DAC_CLOUD_BUILDER_CODE]);
  });

  it("leaves the transactions bare when asked to", async () => {
    const { transactions } = await commitTransactions(client(95n * 10n ** 16n, 15_000n, 4_000n), {
      token: TOKEN,
      proxy: PROXY,
      recipient: RECIPIENT,
      builderCodes: false,
    });
    expect(transactions).toHaveLength(2);
    for (const tx of transactions) expect(readBuilderCodes(tx.data)).toEqual([]);
  });

  it("asks for nothing the account does not have", async () => {
    const { transactions } = await commitTransactions(client(0n, 0n, 0n), { token: TOKEN, proxy: PROXY, recipient: RECIPIENT });
    expect(transactions).toHaveLength(0);
  });
});

describe("a token Bankr launched through its own contracts (Launch v4)", () => {
  const RECIPIENT = getAddress("0xa384b2Eb96e10ada169291cD04Ee6A157781146a");
  const WETH = getAddress(BASE_MAINNET.weth);
  const V4 = getAddress("0x939e05d51fc836778f670a8aa9c66b70c250dead");
  const ESCROW = getAddress("0x00000000000000000000000000000000000e5c70");
  const POOL_ID = "0x2b12abb66d224ef9093e0264264ce58b6557ee41ce381c40a5db2c79c5c42e0b" as const;
  const KEY = { currency0: WETH, currency1: V4, fee: 8388608, tickSpacing: 200, hooks: getAddress(BASE_MAINNET.bankrLaunchHook) };
  const { creator, decay } = bankrBuckets(POOL_ID);

  function client(o: { takeover?: boolean; creatorShare?: bigint; decayShare?: bigint; available?: bigint } = {}): PublicClient {
    return {
      getChainId: async () => 8453,
      getCode: async () => "0x60",
      readContract: async ({ functionName, args }: { functionName: string; args?: unknown[] }) => {
        switch (functionName) {
          case "getState": // Doppler does not know it
            return [ZERO, 0n, ZERO, "0x", 0, { currency0: ZERO, currency1: ZERO, fee: 0, tickSpacing: 0, hooks: ZERO }, 0];
          case "poolOf":
            return [POOL_ID, KEY];
          case "vestingEscrowOf":
            return ESCROW;
          case "ctoEligible":
            return o.takeover ?? false;
          case "getShares":
            return args![0] === creator ? (o.creatorShare ?? 5_833n * 10n ** 14n) : (o.decayShare ?? 0n);
          case "getScheduleIdsOf":
            return [0n, 1n];
          case "scheduleOf":
            // The creator's pull schedule, and a push schedule to the holders that is no part of it.
            return args![0] === 0n ? [RECIPIENT, 15_000n, 1_000n, 2_592_000n, 31_536_000n, false] : [RECIPIENT, 7_000n, 0n, 0n, 1n, true];
          case "computeAvailableVestedAmount":
            return o.available ?? 0n;
          case "vestingStart":
            return 1_796_000_000n;
          default:
            throw new Error(`unexpected read ${functionName}`);
        }
      },
    } as unknown as PublicClient;
  }

  it("is read from Bankr's factory when Doppler does not know it", async () => {
    const pool = await readTokenPool(client(), V4);
    expect(pool.kind).toBe("bankr");
    expect(pool.quote).toBe(WETH);
    expect(pool.feeBucket).toBe(creator);
    expect(pool.escrow).toBe(ESCROW);
    expect(pool.locked).toBe(true);
    expect(pool.takeover).toBe(false);
  });

  it("counts the creator's pull schedules in the escrow, not the holders' push ones", async () => {
    const c = client({ available: 300n });
    const v = await readVesting(c, await readTokenPool(c, V4), RECIPIENT);
    expect([v.total, v.released, v.locked, v.available]).toEqual([15_000n, 1_000n, 14_000n, 300n]);
    expect(v.cliffAt).toBe(1_796_000_000 + 2_592_000);
  });

  it("moves both fee buckets on the ledger and approves what is still locked", async () => {
    const { transactions, kind } = await commitTransactions(client({ decayShare: 10n ** 17n }), { token: V4, proxy: PROXY, recipient: RECIPIENT });
    expect(kind).toBe("bankr");
    expect(transactions).toHaveLength(3);
    for (const [n, bucket] of [creator, decay].entries()) {
      expect(transactions[n]!.to).toBe(BASE_MAINNET.bankrLedger);
      const move = decodeFunctionData({ abi: bankrLedgerAbi, data: transactions[n]!.data });
      expect(move.functionName).toBe("updateBeneficiary");
      expect(move.args).toEqual([bucket, getAddress(PROXY)]);
    }
    const approve = decodeFunctionData({ abi: erc20Abi, data: transactions[2]!.data });
    expect(approve.args).toEqual([getAddress(PROXY), 14_000n]);
    expect(transactions[2]!.description).toMatch(/only this account can release/);
  });

  it("commits nothing of a token whose launch allows a community takeover", async () => {
    await expect(commitTransactions(client({ takeover: true }), { token: V4, proxy: PROXY, recipient: RECIPIENT })).rejects.toThrow(/community takeover/);
  });

  it("releases what has vested from the escrow, for the account to send", async () => {
    const { transaction, available } = await releaseTransaction(client({ available: 300n }), { token: V4, recipient: RECIPIENT });
    expect(available).toBe(300n);
    expect(transaction!.to).toBe(ESCROW);
    const call = decodeFunctionData({ abi: bankrEscrowAbi, data: transaction!.data });
    expect(call.functionName).toBe("release");
    expect(call.args).toEqual([300n]);
    expect((await releaseTransaction(client(), { token: V4, recipient: RECIPIENT })).transaction).toBeUndefined();
  });
});
