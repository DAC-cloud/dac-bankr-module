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

    const response = await fetchFn(rpcUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "alchemy_getAssetTransfers", params: [params] }),
    });
    const body = (await response.json()) as {
      result?: { transfers: AlchemyTransfer[]; pageKey?: string };
      error?: { message: string };
    };
    if (!body.result) throw new Error(`alchemy_getAssetTransfers failed: ${body.error?.message ?? response.status}`);

    for (const t of body.result.transfers) {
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
    pageKey = body.result.pageKey;
  } while (pageKey);

  return transfers.sort(byPosition);
}

const transferEvent = parseAbiItem("event Transfer(address indexed from, address indexed to, uint256 value)");

/**
 * The same history from standard `eth_getLogs`, for any RPC. `fromBlock` should
 * be the block the token was created in (see `findBlockByTimestamp`).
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

      // Recent nodes put the block timestamp on the log itself.
      const inline = (log as { blockTimestamp?: string | bigint }).blockTimestamp;
      let timestamp = inline !== undefined ? Number(BigInt(inline)) : timestamps.get(log.blockNumber);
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

/** The first block whose timestamp is at or after `timestamp`. */
export async function findBlockByTimestamp(client: PublicClient, timestamp: bigint): Promise<bigint> {
  let low = 0n;
  let high = await client.getBlockNumber();
  while (low < high) {
    const mid = (low + high) / 2n;
    const block = await client.getBlock({ blockNumber: mid });
    if (block.timestamp < timestamp) low = mid + 1n;
    else high = mid;
  }
  return low;
}
