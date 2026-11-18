import { describe, expect, it } from "vitest";
import { createPublicClient, erc20Abi, http, type Address, type PublicClient } from "viem";
import { base } from "viem/chains";
import {
  allocate,
  BASE_MAINNET,
  buildTree,
  checkHistory,
  computeWeights,
  fetchTransfersAlchemy,
  ZERO_ADDRESS,
} from "../src/index.ts";

// Runs only with an Alchemy Base RPC: BASE_RPC_URL=... pnpm test
const rpcUrl = process.env.BASE_RPC_URL;
const AI12 = "0x081e791D7D81C1e109f6Df7B868eC11006764Cd8" as Address; // Bankr's own index
const MAXI = "0xF77Ed8624B9b07aC71Bdc5FF92832539f9707Ba3" as Address; // a token paired with an index
const TO_BLOCK = 56_526_757n;

describe.skipIf(!rpcUrl?.includes("alchemy"))("a live index, from Alchemy's transfer history", () => {
  const client = createPublicClient({ chain: base, transport: http(rpcUrl) }) as PublicClient;

  it("finds both histories complete, balance by balance, and notices one that is not", async () => {
    for (const token of [AI12, MAXI]) {
      const transfers = await fetchTransfersAlchemy(rpcUrl!, token, TO_BLOCK);
      await expect(checkHistory(client, token, transfers, TO_BLOCK), token).resolves.toBeUndefined();
      // The same history without its latest transfer no longer adds up.
      await expect(checkHistory(client, token, transfers.slice(0, -1), TO_BLOCK), token).rejects.toThrow(/incomplete/);
    }
  }, 180_000);

  it("rebuilds every balance, and an epoch from them", async () => {
    const transfers = await fetchTransfersAlchemy(rpcUrl!, AI12, TO_BLOCK);
    expect(transfers.length).toBeGreaterThan(10_000);

    // The history is complete if replaying it gives the on-chain supply.
    const balances = new Map<string, bigint>();
    for (const t of transfers) {
      balances.set(t.from, (balances.get(t.from) ?? 0n) - t.value);
      balances.set(t.to, (balances.get(t.to) ?? 0n) + t.value);
    }
    balances.delete(ZERO_ADDRESS);
    const held = [...balances.values()].reduce((sum, b) => sum + b, 0n);
    const supply = await client.readContract({ address: AI12, abi: erc20Abi, functionName: "totalSupply", blockNumber: TO_BLOCK });
    expect(held).toBe(supply);
    expect([...balances.values()].every((b) => b >= 0n)).toBe(true);

    // One week of blocks (2s each) ending at the pinned block.
    const fromBlock = TO_BLOCK - 302_400n;
    const [start, end] = await Promise.all([
      client.getBlock({ blockNumber: fromBlock }),
      client.getBlock({ blockNumber: TO_BLOCK + 1n }),
    ]);
    const window = { fromBlock, toBlock: TO_BLOCK, start: Number(start.timestamp), end: Number(end.timestamp) };
    const excluded = [ZERO_ADDRESS, AI12, BASE_MAINNET.poolManager, BASE_MAINNET.hook] as Address[];
    const weights = computeWeights(transfers, window, excluded);

    expect(weights.byAccount.size).toBeGreaterThan(50);
    // Nobody can hold more than the whole supply for the whole window.
    expect(weights.total).toBeLessThanOrEqual(supply * BigInt(window.end - window.start));

    const total = 1_000_000_000n; // 1000 USDC
    const allocations = allocate(weights, [{ token: BASE_MAINNET.usdc, total }]);
    const paid = allocations.reduce((sum, a) => sum + a.amount, 0n);
    expect(paid).toBeLessThanOrEqual(total);
    expect(total - paid).toBeLessThan(BigInt(weights.byAccount.size)); // rounding dust only

    const root = buildTree(allocations).root;
    expect(buildTree([...allocations].reverse()).root).toBe(root);
    console.log(`  ${transfers.length} transfers, ${weights.byAccount.size} holders in the window, root ${root}`);
  }, 120_000);
});
