import { createHash, timingSafeEqual } from "node:crypto";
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
  readEpochTotals,
  statusOf,
  TreeCache,
  type EpochFile,
  type OnChainEpoch,
} from "@dac-cloud/bankr-index-core";
import type { EpochStore, EpochSummary } from "./store.ts";

export interface AppConfig {
  store: EpochStore;
  /** A client for a chain id, or undefined if the chain is not served. */
  clientFor: (chainId: number) => PublicClient | undefined;
  /** Secret that lets a caller upload an epoch before its root is on-chain. */
  uploadToken?: string;
  /** Overrides the chain's clock, for tests. */
  now?: () => number;
  /** How long a contract's epochs are remembered between requests, in milliseconds. Default: not at all. */
  epochsTtl?: number;
  /** Applied to anything logged, to keep secrets such as an RPC key out of the logs. */
  redact?: (text: string) => string;
}

const bad = (message: string) => new HTTPException(400, { message });

function address(value: string, what: string): Address {
  if (!isAddress(value)) throw bad(`${what} is not an address`);
  return getAddress(value);
}

const digest = (text: string) => createHash("sha256").update(text).digest();

/**
 * Public, read-only API over published reward allocations, plus one upload
 * route. It holds no keys and moves no money: everything it serves can be
 * checked against the Merkle root on-chain.
 *
 * It works only for the rewards contracts it serves: those somebody with the
 * upload token has given it a file for. A request about any other address is
 * answered from the store alone, without a call to the chain.
 */
export function createApp(config: AppConfig) {
  const { store } = config;
  // Epochs open by the chain's clock, so that is the clock the API reports by.
  const timeOn = async (client: PublicClient) => (config.now ? config.now() : chainNow(client));
  const redact = config.redact ?? ((text: string) => text);
  const trees = new TreeCache();
  const app = new Hono();

  app.use("*", cors());
  app.onError((error, c) => {
    if (error instanceof HTTPException) return c.json({ error: error.message }, error.status);
    console.error(redact(error instanceof Error ? (error.stack ?? error.message) : String(error)));
    return c.json({ error: "internal error" }, 500);
  });

  const scope = (chainIdParam: string, rewardsParam: string) => {
    const chainId = Number(chainIdParam);
    const client = Number.isInteger(chainId) ? config.clientFor(chainId) : undefined;
    if (!client) throw new HTTPException(404, { message: `chain ${chainIdParam} is not served` });
    return { chainId, client, rewards: address(rewardsParam, "rewards") };
  };

  // Compared as digests in constant time, so the answer says nothing about the token.
  const tokenDigest = config.uploadToken ? digest(config.uploadToken) : undefined;
  const holdsToken = (header: string | undefined) => {
    const token = header?.replace(/^Bearer\s+/i, "");
    return Boolean(tokenDigest && token && timingSafeEqual(digest(token), tokenDigest));
  };

  const ttl = config.epochsTtl ?? 0;
  const epochCache = new Map<string, { at: number; epochs: Promise<OnChainEpoch[]> }>();
  /** The contract's epochs, read once for requests that arrive close together. */
  const epochsOf = (chainId: number, client: PublicClient, rewards: Address): Promise<OnChainEpoch[]> => {
    const key = `${chainId}:${rewards}`;
    const hit = epochCache.get(key);
    if (hit && Date.now() - hit.at < ttl) return hit.epochs;

    const epochs = readEpochs(client, rewards).catch((error: unknown) => {
      epochCache.delete(key);
      console.error(redact(error instanceof Error ? error.message : String(error)));
      throw new HTTPException(502, { message: "could not read the rewards contract on-chain" });
    });
    if (ttl > 0) epochCache.set(key, { at: Date.now(), epochs });
    return epochs;
  };

  /**
   * The epoch a file describes: the one published with its root for its own
   * block range, the live one if there is one, else the last cancelled attempt.
   * A root stands for a list of allocations and can repeat (the same holders
   * and total in two epochs), so an epoch that carries the root for other
   * blocks is not this file's.
   */
  const epochFor = (file: EpochSummary, epochs: OnChainEpoch[]): OnChainEpoch | undefined => {
    const mine = epochs.filter(
      (e) =>
        e.root.toLowerCase() === file.root.toLowerCase() &&
        e.fromBlock === BigInt(file.fromBlock) &&
        e.toBlock === BigInt(file.toBlock),
    );
    return mine.find((e) => !e.cancelled) ?? mine.at(-1);
  };

  /** Any failure to read the chain is the upstream's, not the caller's and not ours. */
  const fromChain = <T>(read: Promise<T>): Promise<T> =>
    read.catch((error: unknown) => {
      if (error instanceof HTTPException) throw error;
      console.error(redact(error instanceof Error ? error.message : String(error)));
      throw new HTTPException(502, { message: "could not read the rewards contract on-chain" });
    });

  const summary = (file: EpochSummary, epoch: OnChainEpoch | undefined, now: number) => ({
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
    const files = await store.list(chainId, rewards);
    if (files.length === 0) return c.json({ rewards, epochs: [] });

    const [epochs, now] = await Promise.all([epochsOf(chainId, client, rewards), fromChain(timeOn(client))]);
    // Live epochs whose allocations this service was never given: holders are
    // owed something there and cannot be told what. Anyone can rebuild such a
    // file from the chain (`bnkr-index epoch rebuild`) and upload it.
    const known = new Set(files.map((f) => f.root.toLowerCase()));
    const missing = epochs
      .filter((e) => !e.cancelled && !known.has(e.root.toLowerCase()))
      .map((e) => ({
        epochId: e.epochId.toString(),
        root: e.root,
        status: statusOf(e, now),
        fromBlock: e.fromBlock.toString(),
        toBlock: e.toBlock.toString(),
      }));
    return c.json({ rewards, epochs: files.map((f) => summary(f, epochFor(f, epochs), now)), missing });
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

    // What an account is owed changes with every claim: nothing in front of this may keep an answer.
    c.header("Cache-Control", "no-store");
    const files = await store.listFor(chainId, rewards, account);
    const entries = files.length
      ? await fromChain(
          (async () =>
            accountEntries(client, rewards, files, account, {
              now: await timeOn(client),
              epochs: await epochsOf(chainId, client, rewards),
              trees,
            }))(),
        )
      : [];
    // One token only, on request: a token that refuses to pay this account
    // fails every transaction it is part of, and the others should not wait.
    const only = c.req.query("token");
    const { transaction, transactions } = claimTransaction(rewards, chainId, account, entries, {
      token: only === undefined ? undefined : address(only, "token"),
    });

    // `allocated` is what published epochs give the account: claimed, claimable
    // now, or pending in a challenge window. A file whose epoch is not
    // published is a proposal, which may never pass: it is `proposed`, and
    // counted as nothing else.
    type Totals = { allocated: bigint; claimed: bigint; claimable: bigint; pending: bigint; proposed: bigint };
    const totals = new Map<Address, Totals>();
    for (const e of entries) {
      if (e.status === "cancelled") continue;
      const t = totals.get(e.token) ?? { allocated: 0n, claimed: 0n, claimable: 0n, pending: 0n, proposed: 0n };
      if (e.status === "unpublished") t.proposed += e.amount;
      else {
        t.allocated += e.amount;
        if (e.claimed) t.claimed += e.amount;
        else if (e.status === "claimable") t.claimable += e.amount;
        else t.pending += e.amount;
      }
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
        proposed: t.proposed.toString(),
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
      // `transaction` claims everything claimable, or its first hundred claims;
      // `transactions` is all of them, for an account with more than that.
      transaction,
      transactions,
    });
  });

  // Publish an allocation file.
  //
  // With the upload token a file can arrive before the vote, so holders can
  // inspect a proposed epoch, and it can replace an earlier file for the same
  // root. Without the token, anybody may supply the allocations behind a root
  // that is live on a contract this service already serves, and nothing else:
  // that keeps the service from storing, or reading the chain, for a contract
  // of the caller's own making.
  //
  // Either way the file has to hash to its own root, and once the root is
  // on-chain its block range and totals have to be the ones on record.
  app.post("/v1/:chainId/:rewards/epochs", bodyLimit({ maxSize: 32 * 1024 * 1024 }), async (c) => {
    const { chainId, client, rewards } = scope(c.req.param("chainId"), c.req.param("rewards"));

    // Who is asking comes first; the costly checks only after.
    const trusted = holdsToken(c.req.header("authorization"));
    if (!trusted && !(await store.knows(chainId, rewards))) {
      throw new HTTPException(401, { message: "this rewards contract is not served yet; an upload token is required" });
    }

    let raw: unknown;
    try {
      raw = await c.req.json();
    } catch {
      throw bad("invalid epoch file: the body is not JSON");
    }
    const root = typeof raw === "object" && raw !== null ? (raw as { root?: unknown }).root : undefined;
    if (typeof root !== "string" || !isHex(root) || root.length !== 66) {
      throw bad("invalid epoch file: root is not a 32-byte hex value");
    }

    // Whoever came first with the allocations behind a root has supplied them:
    // nothing an outsider sends afterwards is stored, so nothing is read or
    // worked out for it.
    if (!trusted && (await store.has(chainId, rewards, root as Hex))) {
      return c.json({ root, stored: false }, 200);
    }

    const epochs = await epochsOf(chainId, client, rewards);
    const live = epochs.filter((e) => e.root.toLowerCase() === root.toLowerCase() && !e.cancelled);
    if (!trusted && live.length === 0) {
      throw new HTTPException(401, { message: "this root is not published on-chain; an upload token is required" });
    }

    let file: EpochFile;
    try {
      file = checkEpochFile(raw);
    } catch (error) {
      throw bad(`invalid epoch file: ${error instanceof Error ? error.message : String(error)}`);
    }
    if (file.chainId !== chainId || file.rewards !== rewards) {
      throw bad("the file is for another chain or rewards contract");
    }

    // An epoch published with this root for this very block range has its
    // totals on record, and the file has to agree with them. A root can repeat
    // (the same holders and total in two epochs): an epoch that carries it for
    // other blocks says nothing about this file, which is then a proposal like
    // any other, and so needs the token.
    const same = live.find((e) => e.fromBlock === BigInt(file.fromBlock) && e.toBlock === BigInt(file.toBlock));
    if (same) {
      const onChain = await fromChain(readEpochTotals(client, rewards, same));
      const stated = new Map(file.totals.map((t) => [t.token, BigInt(t.total)]));
      if (onChain.size !== stated.size || [...onChain].some(([token, total]) => stated.get(token) !== total)) {
        throw bad("the file's totals are not the ones this root was published with");
      }
    } else if (!trusted) {
      throw bad("the file's block range is not the one this root was published for");
    }

    const stored = await store.save(file, trusted);
    return c.json({ root: file.root, allocations: file.allocations.length, stored }, stored ? 201 : 200);
  });

  return app;
}
