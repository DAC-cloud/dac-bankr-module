import { serve } from "@hono/node-server";
import { createPublicClient, http, type PublicClient } from "viem";
import { base } from "viem/chains";
import { createApp } from "./app.ts";
import { MemoryStore, PostgresStore, type EpochStore } from "./store.ts";

// PORT          port to listen on (Railway sets it)
// RPC_URL       Base RPC used to read epoch state and claims (BASE_RPC_URL works too)
// DATABASE_URL  PostgreSQL. Required in production; elsewhere files are kept in memory without it
// UPLOAD_TOKEN  secret for uploading an epoch before its root is on-chain, at least 16 characters.
//               Without it nothing can be uploaded for a contract the service does not serve yet
const port = Number(process.env.PORT ?? 8080);
const rpcUrl = process.env.RPC_URL ?? process.env.BASE_RPC_URL;
if (!rpcUrl) throw new Error("RPC_URL is required");

const uploadToken = process.env.UPLOAD_TOKEN || undefined;
if (uploadToken && uploadToken.length < 16) throw new Error("UPLOAD_TOKEN must be at least 16 characters");

// An RPC URL usually carries its key, and client errors quote the URL.
const redact = (text: string) => text.replaceAll(rpcUrl, "<rpc>");

// Reads that arrive together go out as one multicall instead of one request each.
const client = createPublicClient({ chain: base, transport: http(rpcUrl), batch: { multicall: true } }) as PublicClient;
const chainId = await client.getChainId().catch((error: unknown) => {
  throw new Error(redact(`cannot reach the RPC: ${error instanceof Error ? error.message : String(error)}`));
});

let store: EpochStore;
if (process.env.DATABASE_URL) {
  store = await PostgresStore.connect(process.env.DATABASE_URL);
} else if (process.env.NODE_ENV === "production" && process.env.ALLOW_MEMORY_STORE !== "1") {
  // In memory, every restart would lose the files holders need for their claims.
  throw new Error("DATABASE_URL is required in production (ALLOW_MEMORY_STORE=1 keeps files in memory anyway)");
} else {
  console.warn("DATABASE_URL is not set: allocation files are kept in memory and lost on restart");
  store = new MemoryStore();
}

const app = createApp({
  store,
  clientFor: (id) => (id === chainId ? client : undefined),
  uploadToken,
  epochsTtl: 5_000,
  redact,
});

const server = serve({ fetch: app.fetch, port }, () => console.log(`allocations API for chain ${chainId} on :${port}`));

// In a container the server is the first process, and a first process is not
// stopped by a signal it does not handle: without this, every redeploy would
// wait out the platform's kill timeout and cut the requests still open.
let stopping = false;
const stop = (signal: string) => {
  if (stopping) return;
  stopping = true;
  console.log(`${signal}: finishing open requests`);
  server.close(() => {
    void (store instanceof PostgresStore ? store.close() : Promise.resolve()).finally(() => process.exit(0));
  });
  // A request that will not finish does not hold the stop.
  setTimeout(() => process.exit(0), 10_000).unref();
};
process.on("SIGTERM", () => stop("SIGTERM"));
process.on("SIGINT", () => stop("SIGINT"));
