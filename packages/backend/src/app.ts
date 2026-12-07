import { createHash, timingSafeEqual } from "node:crypto";
import { Hono, type Context, type Next } from "hono";
import { bodyLimit } from "hono/body-limit";
import { cors } from "hono/cors";
import { HTTPException } from "hono/http-exception";
import {
  getAddress,
  isAddress,
  isErc6492Signature,
  isHex,
  keccak256,
  recoverTypedDataAddress,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import {
  agentStake,
  allocationsOf,
  chainNow,
  checkEpochFileGently,
  claimTransaction,
  entriesOf,
  EPOCH_LIMITS,
  packTree,
  packedProof,
  readEpochs,
  readEpochTotals,
  rewardsAbi,
  statusOf,
  TreeCache,
  UPLOAD_HEADERS,
  UPLOAD_VALIDITY_SECONDS,
  uploadTypedData,
  type EpochFile,
  type OnChainEpoch,
  type UploadTicket,
} from "@dac-cloud/bankr-index-core";
import type { EpochStore, EpochSummary } from "./store.ts";

export interface AppConfig {
  store: EpochStore;
  /** A client for a chain id, or undefined if the chain is not served. */
  clientFor: (chainId: number) => PublicClient | undefined;
  /** The operator's secret: it starts the service for a rewards contract, and corrects a file. */
  uploadToken?: string;
  /**
   * Rewards contracts the service takes a first file for from one of the deal's
   * staked agents. For any other contract the operator's first upload decides
   * that it is served.
   */
  serves?: Address[];
  /** The largest upload, in bytes. Default: 32 MB, which holds a full file. */
  maxUpload?: number;
  /** Overrides the chain's clock, for tests. */
  now?: () => number;
  /** Overrides this machine's clock (unix seconds), by which a signed upload's deadline is judged; for tests. */
  clock?: () => number;
  /** How long a contract's epochs are remembered between requests, in milliseconds. Default: not at all. */
  epochsTtl?: number;
  /** Applied to anything logged, to keep secrets such as an RPC key out of the logs. */
  redact?: (text: string) => string;
}

const bad = (message: string) => new HTTPException(400, { message });
const refused = (message: string) => new HTTPException(401, { message });

/**
 * Files one agent can have waiting for a vote on a contract's next epoch. A
 * file whose root is not on-chain is a proposal, and anybody with stake could
 * otherwise have any number of them kept, of any size a file may be.
 */
export const MAX_WAITING_FILES = 4;

/**
 * Whether a body has more parts than an epoch file can have, told from its
 * bytes before anything is made of them. Parsing costs memory by the value,
 * not by the byte: thirty megabytes of nested brackets or of empty objects
 * take a gigabyte to become what is then refused for having no root. An epoch
 * file has a known shape, and so a known most of `{`, `[` and `,`; a link is
 * the one text in it that could hold more of them.
 */
export function hasTooManyParts(body: Uint8Array): boolean {
  const mostOpened = EPOCH_LIMITS.allocations + 2 * EPOCH_LIMITS.tokens + EPOCH_LIMITS.uri + 64;
  const mostCommas = 3 * EPOCH_LIMITS.allocations + EPOCH_LIMITS.excluded + 3 * EPOCH_LIMITS.tokens + EPOCH_LIMITS.uri + 1_024;
  let opened = 0;
  let commas = 0;
  for (let i = 0; i < body.length; i++) {
    const byte = body[i];
    if (byte === 0x7b || byte === 0x5b) {
      if (++opened > mostOpened) return true;
    } else if (byte === 0x2c && ++commas > mostCommas) return true;
  }
  return false;
}

function address(value: string, what: string): Address {
  if (!isAddress(value)) throw bad(`${what} is not an address`);
  return getAddress(value);
}

const digest = (text: string) => createHash("sha256").update(text).digest();
/** Lets whatever else waits on this thread have its turn. */
const pause = () => new Promise<void>((resolve) => setImmediate(resolve));

interface Upload {
  chainId: number;
  client: PublicClient;
  rewards: Address;
  /** Who is uploading: the operator, or an agent's address. */
  by: string;
  /** What an agent signed for. */
  ticket?: UploadTicket;
}

/**
 * Public, read-only API over published reward allocations, plus one upload
 * route. It holds no keys and moves no money: everything it serves can be
 * checked against the Merkle root on-chain.
 *
 * It works only for the rewards contracts it serves: those its operator named
 * or gave a first file for. A request about any other address is answered from
 * the store alone, without a call to the chain.
 *
 * A file is taken from the people who answer for the epoch, and from nobody
 * else: an agent with stake in the deal, who signs for that very file, or the
 * operator. What an upload is asked first costs the service nothing; its body
 * is read only once the caller is known to be one of them.
 */
export function createApp(config: AppConfig) {
  const { store } = config;
  // Epochs open by the chain's clock, so that is the clock the API reports by.
  const timeOn = async (client: PublicClient) => (config.now ? config.now() : chainNow(client));
  const clock = config.clock ?? (() => Math.floor(Date.now() / 1000));
  const redact = config.redact ?? ((text: string) => text);
  const maxUpload = config.maxUpload ?? 32 * 1024 * 1024;
  const named = new Set((config.serves ?? []).map((a) => getAddress(a)));
  const trees = new TreeCache();
  const setAside = new Map<string, Promise<Map<Address, bigint>>>();
  const app = new Hono<{ Variables: { upload: Upload } }>();

  // Reading is for everybody, from any page. Uploads are not a browser's business:
  // no page gets to make its visitors send one.
  app.use("*", cors({ origin: "*", allowMethods: ["GET", "HEAD", "OPTIONS"] }));
  app.onError((error, c) => {
    if (error instanceof HTTPException) return c.json({ error: error.message }, error.status);
    console.error(redact(error instanceof Error ? (error.stack ?? error.message) : String(error)));
    return c.json({ error: "internal error" }, 500);
  });

  const scope = (chainIdParam: string, rewardsParam: string) => {
    // One spelling for a chain: its number in decimal.
    const chainId = /^[1-9][0-9]{0,15}$/.test(chainIdParam) ? Number(chainIdParam) : Number.NaN;
    const client = Number.isSafeInteger(chainId) ? config.clientFor(chainId) : undefined;
    if (!client) throw new HTTPException(404, { message: "this chain is not served" });
    return { chainId, client, rewards: address(rewardsParam, "rewards") };
  };

  // Compared as digests in constant time, so the answer says nothing about the token.
  const tokenDigest = config.uploadToken ? digest(config.uploadToken) : undefined;
  const holdsToken = (header: string) => {
    const token = /^Bearer (.+)$/.exec(header)?.[1];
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

  /** What a live epoch set aside. It never changes once the epoch is published, so it is read once. */
  const totalsOf = (client: PublicClient, rewards: Address, epoch: OnChainEpoch) => {
    const key = `${rewards.toLowerCase()}:${epoch.epochId}`;
    let read = setAside.get(key);
    if (!read) {
      read = readEpochTotals(client, rewards, epoch);
      setAside.set(key, read);
      read.catch(() => setAside.delete(key));
    }
    return read;
  };

  const summary = async (client: PublicClient, file: EpochSummary, epoch: OnChainEpoch | undefined, now: number) => {
    // A file that came before the vote states the totals that were proposed; the
    // epoch may have been published with others. What counts is what is on record.
    const onChain = epoch && !epoch.cancelled ? await fromChain(totalsOf(client, file.rewards, epoch)) : undefined;
    return {
      root: file.root,
      epochId: epoch ? epoch.epochId.toString() : null,
      status: statusOf(epoch, now),
      claimableAt: epoch?.claimableAt ?? null,
      fromBlock: file.fromBlock,
      toBlock: file.toBlock,
      windowStart: file.windowStart,
      windowEnd: file.windowEnd,
      holders: file.holders,
      totals: onChain ? [...onChain].map(([token, total]) => ({ token, total: total.toString() })) : file.totals,
      uri: file.uri,
      suppliedBy: file.suppliedBy ?? null,
    };
  };

  app.get("/health", (c) => c.json({ ok: true }));

  // Every allocation file known for a rewards contract, with its on-chain state.
  app.get("/v1/:chainId/:rewards/epochs", async (c) => {
    const { chainId, client, rewards } = scope(c.req.param("chainId"), c.req.param("rewards"));
    const files = await store.list(chainId, rewards);
    // A contract the service has no file for and was not told to serve costs no
    // call to the chain. One its operator named is read, file or no file: its
    // live epochs are then all missing, and the listing says so.
    if (files.length === 0 && !named.has(rewards)) return c.json({ rewards, epochs: [] });

    const [epochs, now] = await Promise.all([epochsOf(chainId, client, rewards), fromChain(timeOn(client))]);
    // Live epochs this service has no file for: holders are owed something
    // there and cannot be told what. Anyone can rebuild such a file from the
    // chain (`bnkr-index epoch rebuild`); one of the deal's agents uploads it.
    // An epoch is this file's by its root and its blocks, so one that carries a
    // known root for other blocks is missing too.
    const described = new Set(files.map((f) => epochFor(f, epochs)?.epochId));
    const missing = epochs
      .filter((e) => !e.cancelled && !described.has(e.epochId))
      .map((e) => ({
        epochId: e.epochId.toString(),
        root: e.root,
        status: statusOf(e, now),
        fromBlock: e.fromBlock.toString(),
        toBlock: e.toBlock.toString(),
      }));
    return c.json({
      rewards,
      epochs: await Promise.all(files.map((f) => summary(client, f, epochFor(f, epochs), now))),
      missing,
    });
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

  /** A file's tree: the one stored beside it, or, for a file stored before trees were, worked out once. */
  const treeOf = (chainId: number, rewards: Address, root: Hex) =>
    trees.get(TreeCache.keyOf({ chainId, rewards, root }), async () => {
      const stored = await store.tree(chainId, rewards, root);
      if (stored) return stored;
      const file = await store.get(chainId, rewards, root);
      if (!file) throw new Error(`no file for root ${root}`);
      const tree = await packTree(allocationsOf(file), pause);
      await (store as { keepTree?: (c: number, r: Address, root: Hex, tree: Uint8Array) => Promise<void> }).keepTree?.(chainId, rewards, root, tree);
      return tree;
    });

  // What one holder is owed, with proofs, and the transaction that pays it.
  // Anyone can send that transaction; the contract pays the holder.
  app.get("/v1/:chainId/:rewards/accounts/:account", async (c) => {
    const { chainId, client, rewards } = scope(c.req.param("chainId"), c.req.param("rewards"));
    const account = address(c.req.param("account"), "account");

    // What an account is owed changes with every claim: nothing in front of this may keep an answer.
    c.header("Cache-Control", "no-store");
    const held = await store.holdingsOf(chainId, rewards, account);
    const entries = held.length
      ? await fromChain(
          (async () =>
            entriesOf(
              client,
              rewards,
              account,
              held.map((h) => ({
                root: h.summary.root,
                allocations: h.allocations,
                proof: async (token: Address, amount: bigint) => {
                  const proof = packedProof(await treeOf(chainId, rewards, h.summary.root), account, token, amount);
                  if (!proof) throw new Error(`the stored tree of ${h.summary.root} has no leaf for ${account}`);
                  return proof;
                },
              })),
              { now: await timeOn(client), epochs: await epochsOf(chainId, client, rewards), totals: setAside },
            ))(),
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

  /*
   * Publish an allocation file.
   *
   * From the operator (`Authorization: Bearer <token>`): any file, before or
   * after the vote, for any contract, which is thereby served; and over an
   * earlier file for the same root, to correct what it says beside its
   * allocations.
   *
   * From an agent with stake in the deal, for a contract already served: a
   * file it signed for (EIP-712, see `uploadTypedData`), before or after the
   * vote. The first one for a root is kept.
   *
   * From anybody else: nothing, and nothing is read.
   *
   * Either way the file has to hash to its own root, be about this contract's
   * own token and blocks, and, once the root is on-chain, state the totals on
   * record. The rest of what it says is its uploader's word, and the listing
   * says whose.
   */

  /** Who is asking, before a byte of the body is read. */
  const whoUploads = async (c: Context<{ Variables: { upload: Upload } }>, next: Next) => {
    const { chainId, client, rewards } = scope(c.req.param("chainId")!, c.req.param("rewards")!);
    if (!/^application\/json\s*(;|$)/i.test(c.req.header("content-type") ?? "")) {
      throw new HTTPException(415, { message: "an epoch file is sent as application/json" });
    }

    const authorization = c.req.header("authorization");
    if (authorization !== undefined) {
      if (!holdsToken(authorization)) throw refused("not the upload token (send it as `Authorization: Bearer <token>`)");
      c.set("upload", { chainId, client, rewards, by: "operator" });
      return next();
    }

    const header = (name: string) => c.req.header(name) ?? "";
    const [root, signer, deadline, signature, contentHash] = [
      header(UPLOAD_HEADERS.root),
      header(UPLOAD_HEADERS.signer),
      header(UPLOAD_HEADERS.deadline),
      header(UPLOAD_HEADERS.signature),
      header(UPLOAD_HEADERS.content),
    ];
    const hash32 = (value: string) => isHex(value) && value.length === 66;
    if (!hash32(root) || !hash32(contentHash) || !isAddress(signer) || !/^[1-9][0-9]{0,15}$/.test(deadline) || !isHex(signature) || signature.length > 4_096) {
      throw refused("a file is taken from an agent with stake in the deal, who signs for it, or from the operator");
    }
    // Nothing is read from the chain for a contract of the caller's own making.
    if (!named.has(rewards) && !(await store.knows(chainId, rewards))) {
      throw refused("this rewards contract is not served yet: its first file comes from the operator");
    }
    const now = clock();
    if (Number(deadline) < now) throw refused("the signature has run out");
    if (Number(deadline) > now + UPLOAD_VALIDITY_SECONDS) throw refused(`a signature is good for at most ${UPLOAD_VALIDITY_SECONDS} seconds`);

    const ticket: UploadTicket = { root: root as Hex, contentHash: contentHash as Hex, deadline: BigInt(deadline) };
    const typed = uploadTypedData(chainId, rewards, ticket);
    const who = getAddress(signer);
    const notTheirs = () => refused("the signature is not this signer's for this file");
    let signed = false;
    try {
      signed = (await recoverTypedDataAddress({ ...typed, signature: signature as Hex })) === who;
    } catch {
      signed = false;
    }
    // A signature that brings the code of an account not deployed yet (ERC-6492)
    // would have the node run that code. An agent has staked, so its account exists.
    if (!signed && isErc6492Signature(signature as Hex)) throw notTheirs();
    // The stake is read from the deal, by calls of a fixed shape. It comes
    // first: whoever has none uploads nothing, whatever they signed.
    const stake = await fromChain(agentStake(client, rewards, who));
    // A contract account (a multisig, a smart wallet) is asked itself, and only
    // one with stake is asked: nobody else gets the node to run a call they shaped.
    if (!signed && stake > 0n) {
      const ask = client.verifyTypedData as (args: unknown) => Promise<boolean>;
      signed = await fromChain(ask({ ...typed, address: who, signature })).catch((error: unknown) => {
        if (error instanceof HTTPException) throw error;
        return false;
      });
    }
    if (!signed) throw notTheirs();
    if (stake === 0n) throw new HTTPException(403, { message: "the signer has no stake in this deal" });
    c.set("upload", { chainId, client, rewards, by: who, ticket });
    return next();
  };

  // One file is checked at a time: checking takes memory in proportion to the
  // file, and the people who may upload are few.
  let uploading = false;
  const oneAtATime = async (_: Context, next: Next) => {
    if (uploading) throw new HTTPException(429, { message: "another file is being checked: try again in a moment" });
    uploading = true;
    try {
      await next();
    } finally {
      uploading = false;
    }
  };

  app.post(
    "/v1/:chainId/:rewards/epochs",
    whoUploads,
    oneAtATime,
    bodyLimit({
      maxSize: maxUpload,
      onError: (c) => c.json({ error: `the file is larger than the ${Math.floor(maxUpload / (1024 * 1024))} MB a file may be` }, 413),
    }),
    async (c) => {
      const { chainId, client, rewards, by, ticket } = c.get("upload");
      const trusted = by === "operator";

      const body = new Uint8Array(await c.req.arrayBuffer());
      if (ticket && keccak256(body) !== ticket.contentHash) throw refused("the body is not the one that was signed for");
      if (hasTooManyParts(body)) throw bad("invalid epoch file: it has more parts than a full file has");
      let raw: unknown;
      try {
        raw = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(body));
      } catch {
        throw bad("invalid epoch file: the body is not JSON");
      }
      const root = typeof raw === "object" && raw !== null ? (raw as { root?: unknown }).root : undefined;
      if (typeof root !== "string" || !isHex(root) || root.length !== 66) {
        throw bad("invalid epoch file: root is not a 32-byte hex value");
      }
      if (ticket && ticket.root.toLowerCase() !== root.toLowerCase()) throw refused("the file's root is not the one that was signed for");

      // The first file an agent gave for a root is kept: nothing is worked out for a second.
      if (!trusted && (await store.has(chainId, rewards, root as Hex))) {
        return c.json({ root, stored: false }, 200);
      }

      let file: EpochFile;
      let tree: Uint8Array;
      try {
        ({ file, tree } = await checkEpochFileGently(raw, pause));
      } catch (error) {
        throw bad(`invalid epoch file: ${error instanceof Error ? error.message : String(error)}`);
      }
      if (file.chainId !== chainId || file.rewards !== rewards) {
        throw bad("the file is for another chain or rewards contract");
      }

      // What the chain can say of the file's other fields, it says.
      const [index, startBlock, endBlock, epochs, nextFromBlock] = await fromChain(
        Promise.all([
          client.readContract({ address: rewards, abi: rewardsAbi, functionName: "index" }),
          client.getBlock({ blockNumber: BigInt(file.fromBlock) }),
          client.getBlock({ blockNumber: BigInt(file.toBlock) + 1n }),
          epochsOf(chainId, client, rewards),
          client.readContract({ address: rewards, abi: rewardsAbi, functionName: "nextFromBlock" }),
        ]),
      );
      if (getAddress(index) !== file.index) throw bad("the file counts the holders of another token than this contract pays");
      if (Number(startBlock.timestamp) !== file.windowStart || Number(endBlock.timestamp) !== file.windowEnd) {
        throw bad("the file's window times are not those of its blocks");
      }

      // An epoch published with this root for this very block range has its
      // totals on record, and the file has to agree with them. A root can
      // repeat (the same holders and total in two epochs): an epoch that
      // carries it for other blocks says nothing about this file, which is
      // then a proposal like any other.
      const live = epochs.filter((e) => e.root.toLowerCase() === root.toLowerCase() && !e.cancelled);
      const same = live.find((e) => e.fromBlock === BigInt(file.fromBlock) && e.toBlock === BigInt(file.toBlock));
      if (same) {
        const onChain = await fromChain(totalsOf(client, rewards, same));
        const stated = new Map(file.totals.map((t) => [t.token, BigInt(t.total)]));
        if (onChain.size !== stated.size || [...onChain].some(([token, total]) => stated.get(token) !== total)) {
          throw bad("the file's totals are not the ones this root was published with");
        }
      }

      // A file whose root was never published for its blocks is a proposal. An
      // agent's proposal is kept while it can still be published, which is from
      // the contract's next block and no other, and an agent has room for a few.
      const onRecord = (f: { root: string; fromBlock: string; toBlock: string }) =>
        epochs.some((e) => e.root.toLowerCase() === f.root.toLowerCase() && e.fromBlock === BigInt(f.fromBlock) && e.toBlock === BigInt(f.toBlock));
      if (!trusted && !onRecord(file)) {
        if (BigInt(file.fromBlock) !== nextFromBlock) {
          throw bad(`the next epoch of this contract starts at block ${nextFromBlock}: a file from block ${file.fromBlock} could not be published`);
        }
        const waiting = (await store.list(chainId, rewards)).filter((f) => f.suppliedBy !== undefined && f.suppliedBy !== "operator" && !onRecord(f));
        for (const gone of waiting.filter((f) => BigInt(f.fromBlock) !== nextFromBlock)) await store.remove(chainId, rewards, gone.root);
        const theirs = waiting.filter((f) => f.suppliedBy === by && BigInt(f.fromBlock) === nextFromBlock);
        if (theirs.length >= MAX_WAITING_FILES) {
          throw new HTTPException(429, {
            message: `${theirs.length} files of this signer's wait for a vote on this contract's next epoch already: no more are taken until one is published or the epoch has moved on`,
          });
        }
      }

      const stored = await store.save(file, tree, by, trusted);
      return c.json({ root: file.root, allocations: file.allocations.length, stored }, stored ? 201 : 200);
    },
  );

  return app;
}
