import { getAddress, parseAbiItem, type Address, type PublicClient } from "viem";

/** One ERC-20 transfer of the index token, with the time of its block. */
export interface Transfer {
  blockNumber: bigint;
  logIndex: number;
  /** Block timestamp, unix seconds. */
  timestamp: number;
  from: Address;
  to: Address;
  value: bigint;
}

const byPosition = (a: Transfer, b: Transfer) =>
  a.blockNumber === b.blockNumber ? a.logIndex - b.logIndex : a.blockNumber < b.blockNumber ? -1 : 1;

/**
 * One history out of several tokens' histories, in chain order. Used when more
 * than one token counts as the same holding (a token and its wrapped form).
 */
export function mergeTransfers(histories: Transfer[][]): Transfer[] {
  return histories.length === 1 ? histories[0]! : histories.flat().sort(byPosition);
}

interface AlchemyTransfer {
  blockNum: string;
  uniqueId: string;
  from: string;
  to: string | null;
  rawContract: { value: string | null };
  metadata: { blockTimestamp: string };
}

/**
 * The whole transfer history of `token` up to `toBlock`, from Alchemy's Transfers
 * API (`alchemy_getAssetTransfers`). One request returns up to 1000 transfers
 * with their block timestamps, which plain `eth_getLogs` cannot do on a free
 * plan (it is limited to tiny block ranges there).
 */
export async function fetchTransfersAlchemy(
  rpcUrl: string,
  token: Address,
  toBlock: bigint,
  fetchFn: typeof fetch = fetch,
): Promise<Transfer[]> {
  const transfers: Transfer[] = [];
  let pageKey: string | undefined;
  const seen = new Set<string>();

  do {
    const params: Record<string, unknown> = {
      fromBlock: "0x0",
      toBlock: `0x${toBlock.toString(16)}`,
      contractAddresses: [token],
      category: ["erc20"],
      withMetadata: true,
      excludeZeroValue: true,
      maxCount: "0x3e8",
      order: "asc",
    };
    if (pageKey) params.pageKey = pageKey;

    const body = await askAlchemy(rpcUrl, params, fetchFn);

    for (const t of body.transfers) {
      // uniqueId is "<tx hash>:log:<log index>"
      const logIndex = Number(t.uniqueId.split(":").pop());
      if (!t.to || t.rawContract.value === null || Number.isNaN(logIndex)) {
        throw new Error(`unexpected transfer record ${t.uniqueId}`);
      }
      // Holding time is measured by these: a record without one would silently
      // cost its account all its weight.
      const timestamp = Math.floor(Date.parse(t.metadata?.blockTimestamp) / 1000);
      if (!Number.isSafeInteger(timestamp)) throw new Error(`transfer record ${t.uniqueId} has no block time`);
      transfers.push({
        blockNumber: BigInt(t.blockNum),
        logIndex,
        timestamp,
        from: getAddress(t.from),
        to: getAddress(t.to),
        value: BigInt(t.rawContract.value),
      });
    }
    // A provider that hands the same page out again would be asked for it for ever.
    if (body.pageKey !== undefined && (body.pageKey === pageKey || seen.has(body.pageKey))) {
      throw new Error("the transfers API repeats a page it already gave: the history cannot be read to its end");
    }
    pageKey = body.pageKey;
    if (pageKey) seen.add(pageKey);
  } while (pageKey);

  return transfers.sort(byPosition);
}

interface AlchemyPage {
  transfers: AlchemyTransfer[];
  pageKey?: string;
}

/** How often a page is asked for again when the provider is busy, and how long the first wait is. */
export const ALCHEMY_RETRY = { attempts: 6, firstWaitMs: 500 };

/**
 * One page, asked for again when the provider says it is busy (HTTP 429 or a
 * server error, with whatever body), waiting twice as long each time. A page
 * that is refused for good stops the history, with the status in the message:
 * a history with a hole in it is worse than none.
 */
async function askAlchemy(rpcUrl: string, params: Record<string, unknown>, fetchFn: typeof fetch): Promise<AlchemyPage> {
  let last = "no answer";
  for (let attempt = 0; attempt < ALCHEMY_RETRY.attempts; attempt++) {
    if (attempt > 0) await new Promise((resolve) => setTimeout(resolve, ALCHEMY_RETRY.firstWaitMs * 2 ** (attempt - 1)));
    const response = await fetchFn(rpcUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "alchemy_getAssetTransfers", params: [params] }),
    });
    const text = await response.text();
    const busy = response.status === 429 || response.status >= 500;
    let body: { result?: AlchemyPage; error?: { code?: number; message?: string } } | undefined;
    try {
      body = JSON.parse(text) as typeof body;
    } catch {
      body = undefined;
    }
    if (body?.result) return body.result;
    last = body?.error?.message ?? `HTTP ${response.status}`;
    // Alchemy also reports its rate limit inside a JSON-RPC error.
    if (!busy && body?.error?.code !== 429) break;
  }
  throw new Error(`alchemy_getAssetTransfers failed: ${last}`);
}

export const transferEvent = parseAbiItem("event Transfer(address indexed from, address indexed to, uint256 value)");

/**
 * The same history from standard `eth_getLogs`, for any RPC. `fromBlock` should
 * be the block the token was created in (see `findBlockByTimestamp`). Base
 * makes five blocks a second, so a chunk of 10,000 blocks is 33 minutes of
 * chain and a year of history some 16,000 requests: for anything but a young
 * token, the Transfers API above is the practical way.
 */
export async function fetchTransfersLogs(
  client: PublicClient,
  token: Address,
  fromBlock: bigint,
  toBlock: bigint,
  chunkSize = 10_000n,
): Promise<Transfer[]> {
  const transfers: Transfer[] = [];
  const timestamps = new Map<bigint, number>();

  for (let start = fromBlock; start <= toBlock; start += chunkSize) {
    const end = start + chunkSize - 1n < toBlock ? start + chunkSize - 1n : toBlock;
    const logs = await client.getLogs({ address: token, event: transferEvent, fromBlock: start, toBlock: end });

    for (const log of logs) {
      if (log.args.value === undefined || !log.args.from || !log.args.to || log.args.value === 0n) continue;

      // Recent nodes put the block timestamp on the log itself; some write the field and leave it empty.
      const inline = (log as { blockTimestamp?: string | bigint | null }).blockTimestamp;
      let timestamp = inline !== undefined && inline !== null ? Number(BigInt(inline)) : timestamps.get(log.blockNumber);
      if (timestamp === undefined) {
        timestamp = Number((await client.getBlock({ blockNumber: log.blockNumber })).timestamp);
      }
      if (!Number.isSafeInteger(timestamp)) throw new Error(`no block time for block ${log.blockNumber}`);
      timestamps.set(log.blockNumber, timestamp);

      transfers.push({
        blockNumber: log.blockNumber,
        logIndex: log.logIndex,
        timestamp,
        from: getAddress(log.args.from),
        to: getAddress(log.args.to),
        value: log.args.value,
      });
    }
  }

  return transfers.sort(byPosition);
}

/**
 * The first block whose timestamp is at or after `timestamp`. Base puts five
 * blocks in a second, so this is the first of those that carry it. A time the
 * chain has not reached has no such block, and is refused.
 */
export async function findBlockByTimestamp(client: PublicClient, timestamp: bigint): Promise<bigint> {
  let low = 0n;
  let high = await client.getBlockNumber();
  const head = await client.getBlock({ blockNumber: high });
  if (head.timestamp < timestamp) throw new Error(`the chain has not reached the time ${timestamp}: its newest block is of ${head.timestamp}`);
  while (low < high) {
    const mid = (low + high) / 2n;
    const block = await client.getBlock({ blockNumber: mid });
    if (block.timestamp < timestamp) low = mid + 1n;
    else high = mid;
  }
  return low;
}
