// What the check of a transfer history against the token (checkHistory / loadHoldings) lets
// through. README: "every balance the transfer history gives must be the one the token reports
// ... both at the block before the epoch starts and at its last block". The audit of 2026-11
// built epochs that paid the wrong amounts from faulty histories with no error; each of those
// histories is refused now. What still cannot be seen is said at the end.
import { describe, expect, it } from "vitest";
import { getAddress, type Address } from "viem";
import { ALCHEMY_RETRY, BASE_MAINNET, buildEpoch, fetchTransfersAlchemy, type Transfer } from "../../src/index.ts";
import { FakeChain, REWARDS, ZERO } from "../fake.ts";
import { Chain5 } from "./chain5.ts";

const INDEX = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const USDC = getAddress(BASE_MAINNET.usdc);
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const BOB = getAddress("0x0000000000000000000000000000000000000b0b");

const build = (chain: FakeChain, loadTransfers = chain.loadTransfers) =>
  buildEpoch({ client: chain.client(), rewards: REWARDS, loadTransfers, totals: [{ token: USDC, total: 1_000n }], toBlock: 199n });
const paid = (file: { allocations: { account: Address; amount: string }[] }) => Object.fromEntries(file.allocations.map((a) => [a.account, a.amount]));

describe("a history with nothing from before the epoch is held to a token that had no holder then", () => {
  // Alice holds the whole supply since block 50. In block 150 she redeems (burn) and Bob buys (mint).
  const chain = () =>
    new FakeChain("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n).move(INDEX, 150, ALICE, ZERO, 100n).move(INDEX, 150, ZERO, BOB, 100n);

  it("honest history: half each", async () => {
    expect(paid(await build(chain()))).toEqual({ [ALICE]: "500", [BOB]: "500" });
  });

  it("fixed: a history that starts too late and lost one record inside the epoch is refused", async () => {
    const c = chain();
    // Lost: everything before the epoch (the mint to Alice), and Alice's burn in block 150.
    // It used to pay Bob everything: Alice held the whole supply for half of the epoch.
    const lossy = async (token: Address, toBlock: bigint) =>
      (await c.loadTransfers(token, toBlock)).filter((t) => t.blockNumber >= 100n && !(t.from === ALICE && t.to === ZERO));
    expect((await lossy(INDEX, 199n)).length).toBe(1);
    await expect(build(c, lossy)).rejects.toThrow(/incomplete: it has nothing before block 100, where the supply was already 100/);
  });

  it("a token that really had no holder before the epoch builds as before", async () => {
    const c = new FakeChain("index", INDEX).move(INDEX, 120, ZERO, ALICE, 100n).move(INDEX, 160, ZERO, BOB, 100n);
    expect(paid(await build(c))).toEqual({ [ALICE]: "666", [BOB]: "333" });
  });

  it("the same two records lost from a history that kept any older record are caught: the check itself works", async () => {
    // Somebody else's mint and burn before the epoch, both kept, are enough to switch the check on.
    const CAROL = getAddress("0x00000000000000000000000000000000000ca401");
    const c = chain().move(INDEX, 60, ZERO, CAROL, 1n).move(INDEX, 61, CAROL, ZERO, 1n);
    const lossy = async (token: Address, toBlock: bigint) =>
      (await c.loadTransfers(token, toBlock)).filter((t) => !(t.to === ALICE && t.from === ZERO) && !(t.from === ALICE && t.to === ZERO));
    expect((await lossy(INDEX, 199n)).map((t) => Number(t.blockNumber)).sort((a, b) => a - b)).toEqual([60, 61, 150]);
    await expect(build(c, lossy)).rejects.toThrow(/incomplete: it accounts for 0 at block 99, the supply is 100/);
  });
});

describe("records inside the epoch are held to the chain's own blocks", () => {
  // Alice and Bob hold 100 each; in block 120 Alice gives Bob 50.
  const chain = () =>
    new FakeChain("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n).move(INDEX, 51, ZERO, BOB, 100n).move(INDEX, 120, ALICE, BOB, 50n);

  it("honest history", async () => {
    // Alice: 100 x 20 + 50 x 80 = 6000; Bob: 100 x 20 + 150 x 80 = 14000.
    expect(paid(await build(chain()))).toEqual({ [ALICE]: "300", [BOB]: "700" });
  });

  it("fixed: a record reported in another block of the epoch is not what the chain has in that block", async () => {
    const c = chain();
    const shifted = async (token: Address, toBlock: bigint) =>
      (await c.loadTransfers(token, toBlock)).map((t) => (t.blockNumber === 120n ? { ...t, blockNumber: 180n, timestamp: 900 + 180 } : t));
    // It used to move 20% of the epoch from Bob to Alice.
    await expect(build(c, shifted)).rejects.toThrow(/gives block 180 1 transfer\(s\), and they are not the 0 the chain has there/);
  });

  it("fixed: a record with the right block and a wrong time is held to the block's time", async () => {
    const c = chain();
    // The source reports block 120 at second 1090 (it is 1020). The window is 1000..1100.
    const wrongTime = async (token: Address, toBlock: bigint) =>
      (await c.loadTransfers(token, toBlock)).map((t) => (t.blockNumber === 120n ? { ...t, timestamp: 1090 } : t));
    await expect(build(c, wrongTime)).rejects.toThrow(/gives block 120 the time 1090, the chain says 1020/);
  });

  it("fixed: a time outside the epoch is refused, not moved to its edge", async () => {
    const c = chain();
    // Second 0 (a source that lost its timestamps and filled in zero), and a time in the far future.
    for (const timestamp of [0, 4_000_000_000]) {
      const garbled = async (token: Address, toBlock: bigint) =>
        (await c.loadTransfers(token, toBlock)).map((t) => (t.blockNumber === 120n ? { ...t, timestamp } : t));
      await expect(build(c, garbled), String(timestamp)).rejects.toThrow(/the chain says 1020|rules out|out of order/);
    }
  });

  it("fixed: times that run backwards are refused: the same seconds were counted twice", async () => {
    // On Base's clock. Alice holds 100; she receives 100 more in block 150 (second 930),
    // and 1 in block 160, which the source reports at second 921 (it is 932).
    const c = new Chain5("index", INDEX).move(INDEX, 50, ZERO, ALICE, 100n).move(INDEX, 51, ZERO, BOB, 100n);
    c.move(INDEX, 150, ZERO, ALICE, 100n).move(INDEX, 160, ZERO, ALICE, 1n);
    // Seconds 920..939. Alice: 100 x 10 + 200 x 2 + 201 x 8 = 3008. Bob: 100 x 20 = 2000.
    expect((await build(c)).totalWeight).toBe("5008");

    const backwards = async (token: Address, toBlock: bigint) =>
      (await c.loadTransfers(token, toBlock)).map((t) => (t.blockNumber === 160n ? { ...t, timestamp: 921 } : t));
    await expect(build(c, backwards)).rejects.toThrow(/the time 921, the chain says 932|out of order/);
  });

  it("what is still not seen: two records that cancel out, lost from blocks the spread does not reach", async () => {
    // Twenty blocks with a transfer each; sixteen of them and the last are looked at. A pair lost
    // from a block that is not, with balances the same at both ends, goes through.
    const c = new FakeChain("index", INDEX).move(INDEX, 50, ZERO, ALICE, 1_000n).move(INDEX, 51, ZERO, BOB, 1_000n);
    for (let block = 101; block <= 139; block += 2) {
      c.move(INDEX, block, ALICE, BOB, 1n);
      // Block 103 is the second of the twenty: with a step of two, the spread takes the first, third, ...
      if (block === 103) c.move(INDEX, 103, ALICE, BOB, 500n).move(INDEX, 103, BOB, ALICE, 500n);
    }
    const honest = await build(c);
    const lossy = async (token: Address, toBlock: bigint) => (await c.loadTransfers(token, toBlock)).filter((t) => t.value !== 500n);
    // The pair cancels within its block, so the weights are the same too: nothing is lost by missing it.
    // A pair across two unsampled blocks would move weight for the time between them: the README says so.
    expect((await build(c, lossy)).root).toBe(honest.root);
  });
});

describe("a provider that is busy is asked again", () => {
  const page = (n: number): Transfer[] => [{ blockNumber: BigInt(n), logIndex: 0, timestamp: 1, from: ZERO, to: ALICE, value: 1n }];
  const answer = (calls: number, last: number) =>
    new Response(
      JSON.stringify({
        result: {
          transfers: page(calls).map((t) => ({
            blockNum: `0x${t.blockNumber.toString(16)}`,
            uniqueId: `0x${"ab".repeat(32)}:log:0`,
            from: t.from,
            to: t.to,
            rawContract: { value: "0x1" },
            metadata: { blockTimestamp: "2026-11-12T15:00:18.000Z" },
          })),
          ...(calls < last ? { pageKey: `k${calls}` } : {}),
        },
      }),
      { status: 200 },
    );

  it("fixed: a 429 with an empty body, as Alchemy sent during the audit, costs a wait and not the history", async () => {
    const wait = ALCHEMY_RETRY.firstWaitMs;
    ALCHEMY_RETRY.firstWaitMs = 1;
    try {
      // Refused once on page 40 of 45: thirty-nine pages of work used to be thrown away.
      let calls = 0;
      let refused = false;
      const busyOnce: typeof fetch = async () => {
        if (calls === 39 && !refused) {
          refused = true;
          return new Response("", { status: 429 });
        }
        calls++;
        return answer(calls, 45);
      };
      const transfers = await fetchTransfersAlchemy("https://example.invalid", INDEX, 199n, busyOnce);
      expect(transfers.length).toBe(45);
      expect(refused).toBe(true);

      // Refused for good: the status is in the message, after as many tries as it gets.
      let asked = 0;
      const limited: typeof fetch = async () => {
        asked++;
        return new Response("", { status: 429 });
      };
      await expect(fetchTransfersAlchemy("https://example.invalid", INDEX, 199n, limited)).rejects.toThrow(/alchemy_getAssetTransfers failed: HTTP 429/);
      expect(asked).toBe(ALCHEMY_RETRY.attempts);

      // A refusal that is not about being busy is not asked again.
      asked = 0;
      const wrong: typeof fetch = async () => {
        asked++;
        return new Response(JSON.stringify({ error: { code: -32602, message: "invalid params" } }), { status: 400 });
      };
      await expect(fetchTransfersAlchemy("https://example.invalid", INDEX, 199n, wrong)).rejects.toThrow(/invalid params/);
      expect(asked).toBe(1);
    } finally {
      ALCHEMY_RETRY.firstWaitMs = wait;
    }
  });
});
