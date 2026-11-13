import { serve } from "@hono/node-server";
import { createPublicClient, http, type PublicClient } from "viem";
import { base } from "viem/chains";
import { createApp } from "./app.ts";
import { MemoryStore, PostgresStore, type EpochStore } from "./store.ts";

// PORT          port to listen on (Railway sets it)
// RPC_URL       Base RPC used to read epoch state and claims
// DATABASE_URL  PostgreSQL; without it files are kept in memory only
// UPLOAD_TOKEN  secret for uploading an epoch before its root is on-chain
const port = Number(process.env.PORT ?? 8080);
const rpcUrl = process.env.RPC_URL ?? process.env.BASE_RPC_URL;
if (!rpcUrl) throw new Error("RPC_URL is required");

const client = createPublicClient({ chain: base, transport: http(rpcUrl) }) as PublicClient;
const chainId = await client.getChainId();

let store: EpochStore;
if (process.env.DATABASE_URL) {
  store = await PostgresStore.connect(process.env.DATABASE_URL);
} else {
  console.warn("DATABASE_URL is not set: allocation files are kept in memory and lost on restart");
  store = new MemoryStore();
}

const app = createApp({
  store,
  clientFor: (id) => (id === chainId ? client : undefined),
  uploadToken: process.env.UPLOAD_TOKEN,
});

serve({ fetch: app.fetch, port }, () => console.log(`allocations API for chain ${chainId} on :${port}`));
