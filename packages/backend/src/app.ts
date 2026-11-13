import { Hono } from "hono";
import { bodyLimit } from "hono/body-limit";
import { cors } from "hono/cors";
import { HTTPException } from "hono/http-exception";
import { getAddress, isAddress, isHex, type Address, type Hex, type PublicClient } from "viem";
import {
  accountEntries,
  chainNow,
  checkEpochFile,
  claimTransaction,
  readEpochs,
  statusOf,
  type EpochFile,
  type OnChainEpoch,
} from "@dac-cloud/bankr-index-core";
import type { EpochStore } from "./store.ts";

export interface AppConfig {
  store: EpochStore;
  /** A client for a chain id, or undefined if the chain is not served. */
  clientFor: (chainId: number) => PublicClient | undefined;
  /** Secret that lets a caller upload an epoch before its root is on-chain. */
  uploadToken?: string;
  /** Overrides the chain's clock, for tests. */
  now?: () => number;
}

const bad = (message: string) => new HTTPException(400, { message });

function address(value: string, what: string): Address {
  if (!isAddress(value)) throw bad(`${what} is not an address`);
  return getAddress(value);
}

/**
 * Public, read-only API over published reward allocations, plus one upload
 * route. It holds no keys and moves no money: everything it serves can be
 * checked against the Merkle root on-chain.
 */
export function createApp(config: AppConfig) {
  const { store } = config;
  // Epochs open by the chain's clock, so that is the clock the API reports by.
  const timeOn = async (client: PublicClient) => (config.now ? config.now() : chainNow(client));
  const app = new Hono();

  app.use("*", cors());
  app.onError((error, c) => {
    if (error instanceof HTTPException) return c.json({ error: error.message }, error.status);
    console.error(error);
    return c.json({ error: "internal error" }, 500);
  });

  const scope = (chainIdParam: string, rewardsParam: string) => {
    const chainId = Number(chainIdParam);
    const client = Number.isInteger(chainId) ? config.clientFor(chainId) : undefined;
    if (!client) throw new HTTPException(404, { message: `chain ${chainIdParam} is not served` });
    return { chainId, client, rewards: address(rewardsParam, "rewards") };
  };

  /** The live epoch for each root. A root published again after a cancellation maps to the newer one. */
  const onChainByRoot = async (client: PublicClient, rewards: Address) => {
    const byRoot = new Map<string, OnChainEpoch>();
    const epochs = await readEpochs(client, rewards).catch(() => {
      throw new HTTPException(404, { message: "no IndexHolderRewards contract at this address" });
    });
    for (const e of epochs) {
      const known = byRoot.get(e.root.toLowerCase());
      if (!known || known.cancelled) byRoot.set(e.root.toLowerCase(), e);
    }
    return byRoot;
  };

  const summary = (file: EpochFile, epoch: OnChainEpoch | undefined, now: number) => ({
    root: file.root,
    epochId: epoch ? epoch.epochId.toString() : null,
    status: statusOf(epoch, now),
    claimableAt: epoch?.claimableAt ?? null,
    fromBlock: file.fromBlock,
    toBlock: file.toBlock,
    windowStart: file.windowStart,
    windowEnd: file.windowEnd,
    holders: file.holders,
    totals: file.totals,
    uri: file.uri,
  });

  app.get("/health", (c) => c.json({ ok: true }));

  // Every allocation file known for a rewards contract, with its on-chain state.
  app.get("/v1/:chainId/:rewards/epochs", async (c) => {
    const { chainId, client, rewards } = scope(c.req.param("chainId"), c.req.param("rewards"));
    const [files, onChain, now] = await Promise.all([
      store.list(chainId, rewards),
      onChainByRoot(client, rewards),
      timeOn(client),
    ]);
    return c.json({ rewards, epochs: files.map((f) => summary(f, onChain.get(f.root.toLowerCase()), now)) });
  });

  // One full file: every account, token and amount behind a root.
  app.get("/v1/:chainId/:rewards/epochs/:root", async (c) => {
    const { chainId, rewards } = scope(c.req.param("chainId"), c.req.param("rewards"));
    const root = c.req.param("root");
    if (!isHex(root) || root.length !== 66) throw bad("root is not a 32-byte hex value");
    const file = await store.get(chainId, rewards, root as Hex);
    if (!file) throw new HTTPException(404, { message: "no allocation file for this root" });
    return c.json(file);
  });

  // What one holder is owed, with proofs, and the transaction that pays it.
  // Anyone can send that transaction; the contract pays the holder.
  app.get("/v1/:chainId/:rewards/accounts/:account", async (c) => {
    const { chainId, client, rewards } = scope(c.req.param("chainId"), c.req.param("rewards"));
    const account = address(c.req.param("account"), "account");

    const files = await store.listFor(chainId, rewards, account);
    const entries = files.length ? await accountEntries(client, rewards, files, account, await timeOn(client)) : [];
    const { transaction } = claimTransaction(rewards, chainId, account, entries);

    const totals = new Map<Address, { allocated: bigint; claimed: bigint; claimable: bigint; pending: bigint }>();
    for (const e of entries) {
      if (e.status === "cancelled") continue;
      const t = totals.get(e.token) ?? { allocated: 0n, claimed: 0n, claimable: 0n, pending: 0n };
      t.allocated += e.amount;
      if (e.claimed) t.claimed += e.amount;
      else if (e.status === "claimable") t.claimable += e.amount;
      else t.pending += e.amount;
      totals.set(e.token, t);
    }

    return c.json({
      account,
      rewards,
      totals: [...totals].map(([token, t]) => ({
        token,
        allocated: t.allocated.toString(),
        claimed: t.claimed.toString(),
        claimable: t.claimable.toString(),
        pending: t.pending.toString(),
      })),
      allocations: entries.map((e) => ({
        root: e.root,
        epochId: e.epochId === null ? null : e.epochId.toString(),
        status: e.claimed ? "claimed" : e.status,
        claimableAt: e.claimableAt,
        token: e.token,
        amount: e.amount.toString(),
        proof: e.proof,
      })),
      transaction,
    });
  });

  // Publish an allocation file. The file must be consistent with its own root.
  // With the upload token it can arrive before the vote, so holders can inspect
  // a proposed epoch. Without it, the root must already be on-chain: anybody may
  // supply the allocations behind a published root.
  app.post("/v1/:chainId/:rewards/epochs", bodyLimit({ maxSize: 32 * 1024 * 1024 }), async (c) => {
    const { chainId, client, rewards } = scope(c.req.param("chainId"), c.req.param("rewards"));

    let file: EpochFile;
    try {
      file = (await c.req.json()) as EpochFile;
      checkEpochFile(file);
    } catch (error) {
      throw bad(`invalid epoch file: ${error instanceof Error ? error.message : error}`);
    }
    if (file.chainId !== chainId || getAddress(file.rewards) !== rewards) {
      throw bad("the file is for another chain or rewards contract");
    }

    const token = c.req.header("authorization")?.replace(/^Bearer\s+/i, "");
    const trusted = Boolean(config.uploadToken) && token === config.uploadToken;
    if (!trusted && !(await onChainByRoot(client, rewards)).has(file.root.toLowerCase())) {
      throw new HTTPException(401, { message: "this root is not published on-chain; an upload token is required" });
    }

    await store.save(file);
    return c.json({ root: file.root, allocations: file.allocations.length }, 201);
  });

  return app;
}
