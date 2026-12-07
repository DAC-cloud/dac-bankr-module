// AUDIT: the two ways a transfer history is read (Alchemy's Transfers API, plain eth_getLogs), and
// the search for a block by its time, on a chain where five blocks carry one second.
import { describe, expect, it } from "vitest";
import { getAddress, type Address, type PublicClient } from "viem";
import { fetchTransfersAlchemy, fetchTransfersLogs, findBlockByTimestamp } from "../../src/index.ts";

const TOKEN = getAddress("0x4dA646F0D27bEc4731e92429e5073E89C94585B4");
const ZERO = "0x0000000000000000000000000000000000000000" as Address;
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const BOB = getAddress("0x0000000000000000000000000000000000000b0b");
const ts5 = (block: bigint | number) => 1_700_000_000 + Math.floor(Number(block) / 5);

interface FakeLog {
  blockNumber: bigint;
  logIndex: number;
  args: { from?: Address; to?: Address; value?: bigint };
  blockTimestamp?: bigint | null;
}

/** A node that answers getLogs from a list, and counts what it is asked. */
function node(logs: FakeLog[], head = 1_000_000n) {
  const ranges: [bigint, bigint][] = [];
  const blocksAsked: bigint[] = [];
  const client = {
    getLogs: async ({ fromBlock, toBlock }: { fromBlock: bigint; toBlock: bigint }) => {
      ranges.push([fromBlock, toBlock]);
      // In the order a node may return them: not sorted here on purpose.
      return logs.filter((l) => l.blockNumber >= fromBlock && l.blockNumber <= toBlock).reverse();
    },
    getBlock: async ({ blockNumber }: { blockNumber: bigint }) => {
      blocksAsked.push(blockNumber);
      return { number: blockNumber, timestamp: BigInt(ts5(blockNumber)) };
    },
    getBlockNumber: async () => head,
  } as unknown as PublicClient;
  return { client, ranges, blocksAsked };
}

describe("AUDIT fetchTransfersLogs", () => {
  const logs: FakeLog[] = [
    { blockNumber: 10n, logIndex: 3, args: { from: ZERO, to: ALICE, value: 100n } },
    { blockNumber: 10_009n, logIndex: 1, args: { from: ALICE, to: BOB, value: 40n } }, // last block of the first chunk
    { blockNumber: 10_010n, logIndex: 0, args: { from: BOB, to: ALICE, value: 1n } }, // first block of the second
    { blockNumber: 10_010n, logIndex: 7, args: { from: ALICE, to: BOB, value: 0n } }, // a transfer of nothing
    { blockNumber: 10_011n, logIndex: 2, args: { from: ALICE, to: BOB } }, // an ERC-721-shaped Transfer: no value
    { blockNumber: 25_000n, logIndex: 9, args: { from: BOB, to: ZERO, value: 5n } },
  ];

  it("asks for every block once, in chunks that neither overlap nor leave a gap, and puts the records in chain order", async () => {
    const { client, ranges, blocksAsked } = node(logs);
    const transfers = await fetchTransfersLogs(client, TOKEN, 10n, 25_000n);
    expect(ranges).toEqual([[10n, 10_009n], [10_010n, 20_009n], [20_010n, 25_000n]]);
    expect(transfers.map((t) => [t.blockNumber, t.logIndex, t.value])).toEqual([[10n, 3, 100n], [10_009n, 1, 40n], [10_010n, 0, 1n], [25_000n, 9, 5n]]);
    // Five blocks to a second: the records' times come from their own blocks, one request per block.
    expect(transfers.map((t) => t.timestamp)).toEqual([10n, 10_009n, 10_010n, 25_000n].map(ts5));
    // (The fake node returns each chunk's logs newest first, hence the sort.)
    expect([...blocksAsked].sort((a, b) => Number(a - b))).toEqual([10n, 10_009n, 10_010n, 25_000n]);
  });

  it("takes the time a node writes on the log itself", async () => {
    const { client, blocksAsked } = node(logs.map((l) => ({ ...l, blockTimestamp: BigInt(ts5(l.blockNumber)) })));
    const transfers = await fetchTransfersLogs(client, TOKEN, 10n, 25_000n);
    expect(transfers.map((t) => t.timestamp)).toEqual([10n, 10_009n, 10_010n, 25_000n].map(ts5));
    expect(blocksAsked).toEqual([]);
  });

  it("fixed: a node that writes `blockTimestamp: null` on its logs is asked for the blocks instead", async () => {
    // viem's formatLog passes a null through as null (utils/formatters/log.ts).
    const { client, blocksAsked } = node(logs.map((l) => ({ ...l, blockTimestamp: null })));
    const transfers = await fetchTransfersLogs(client, TOKEN, 10n, 25_000n);
    expect(transfers.map((t) => t.timestamp)).toEqual([10n, 10_009n, 10_010n, 25_000n].map(ts5));
    expect(blocksAsked.length).toBeGreaterThan(0);
  });

  it("at five blocks per second a chunk of 10,000 blocks is 33 minutes of chain: a year of history is 15,768 requests per token", () => {
    const blocksPerYear = 5n * 86_400n * 365n;
    expect(blocksPerYear / 10_000n).toBe(15_768n);
    // At the 2 s blocks the repository's comments assume it would be 1,576.
    expect((86_400n * 365n) / 2n / 10_000n).toBe(1_576n);
  });
});

describe("AUDIT findBlockByTimestamp with five blocks per second", () => {
  it("returns the FIRST of the blocks that carry the second asked for", async () => {
    const { client } = node([], 5_000n);
    for (const block of [0n, 4n, 5n, 1_234n, 4_999n]) {
      const found = await findBlockByTimestamp(client, BigInt(ts5(block)));
      expect(found).toBe(block - (block % 5n));
      expect(ts5(found)).toBe(ts5(block));
      if (found > 0n) expect(ts5(found - 1n)).toBeLessThan(ts5(block));
    }
  });

  it("fixed: a time the chain has not reached has no block, and is refused", async () => {
    const { client } = node([], 5_000n);
    await expect(findBlockByTimestamp(client, BigInt(ts5(5_000n) + 3_600))).rejects.toThrow(/has not reached the time/);
    expect(await findBlockByTimestamp(client, BigInt(ts5(5_000n)))).toBe(5_000n);
  });
});

describe("AUDIT fetchTransfersAlchemy", () => {
  const record = (block: number, log: string, to: string, value = "0x64") => ({
    blockNum: `0x${block.toString(16)}`,
    uniqueId: `0x${"cd".repeat(32)}:log:${log}`,
    from: ZERO,
    to,
    rawContract: { value },
    metadata: { blockTimestamp: "2026-11-12T15:00:18.000Z" },
  });
  const answering = (pages: unknown[][]) => {
    let n = 0;
    const seen: Record<string, unknown>[] = [];
    const fetchFn: typeof fetch = async (_url, init) => {
      seen.push(JSON.parse(String(init!.body)).params[0]);
      const transfers = pages[n]!;
      n++;
      return new Response(JSON.stringify({ result: { transfers, ...(n < pages.length ? { pageKey: `page-${n}` } : {}) } }));
    };
    return { fetchFn, seen };
  };

  it("follows the pages, reads the log index as Alchemy writes it (decimal; verified live), and sorts by position in the chain", async () => {
    const { fetchFn, seen } = answering([
      [record(200, "12", ALICE), record(200, "3", BOB)],
      [record(100, "40", ALICE)],
    ]);
    const transfers = await fetchTransfersAlchemy("https://example.invalid", TOKEN, 300n, fetchFn);
    expect(transfers.map((t) => [Number(t.blockNumber), t.logIndex])).toEqual([[100, 40], [200, 3], [200, 12]]);
    expect(seen.map((p) => p.pageKey)).toEqual([undefined, "page-1"]);
    expect(seen[0]).toMatchObject({ fromBlock: "0x0", toBlock: "0x12c", category: ["erc20"], excludeZeroValue: true, order: "asc", maxCount: "0x3e8" });
    expect(transfers[0]!.timestamp).toBe(Date.UTC(2026, 10, 12, 15, 0, 18) / 1000);
  });

  it("a provider that hands the same page out again stops the history, instead of being asked for ever", async () => {
    let asked = 0;
    const fetchFn: typeof fetch = async () => {
      asked++;
      return new Response(JSON.stringify({ result: { transfers: [record(100, String(asked), ALICE)], pageKey: asked % 2 ? "page-a" : "page-b" } }));
    };
    await expect(fetchTransfersAlchemy("https://example.invalid", TOKEN, 300n, fetchFn)).rejects.toThrow(/repeats a page it already gave/);
    // First page, "page-a", "page-b", and "page-a" again is one too many.
    expect(asked).toBe(3);
  });

  it("refuses a record without a time, a recipient or a value, rather than guess", async () => {
    for (const broken of [
      { ...record(1, "0", ALICE), metadata: {} },
      { ...record(1, "0", ALICE), to: null },
      { ...record(1, "0", ALICE), rawContract: { value: null } },
      { ...record(1, "0", ALICE), uniqueId: "0xabc:log:zz" },
    ]) {
      await expect(fetchTransfersAlchemy("https://example.invalid", TOKEN, 300n, answering([[broken]]).fetchFn)).rejects.toThrow(/transfer record|unexpected/);
    }
  });

  it("FINDING (info): the same record on two pages is kept twice (the balance check that follows is what catches it)", async () => {
    const { fetchFn } = answering([[record(100, "1", ALICE)], [record(100, "1", ALICE)]]);
    expect(await fetchTransfersAlchemy("https://example.invalid", TOKEN, 300n, fetchFn)).toHaveLength(2);
  });
});
