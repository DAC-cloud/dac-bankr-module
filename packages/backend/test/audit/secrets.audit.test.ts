// The allocations API after the security review of 2026-11: the RPC URL (it carries the provider's
// key) in what the service logs, what it refuses to start with, and how it keeps its trees.
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createPublicClient, http, type PublicClient } from "viem";
import { base as baseChain } from "viem/chains";
import { allocationsOf, hideUrl, packTree } from "@dac-cloud/bankr-index-core";
import { createApp } from "../../src/app.ts";
import { MemoryStore } from "../../src/store.ts";
import { ALICE, BOB, CHAIN_ID, epochFile, FakeChain, REWARDS, USDC } from "../fixtures.ts";

const HERE = dirname(fileURLToPath(import.meta.url));
const BACKEND = resolve(HERE, "../..");

/** Starts the real server.ts with an RPC that never answers. It exits at its first read of the chain; nothing listens. */
function startServer(rpcUrl: string, env: Record<string, string> = {}): Promise<{ code: number | null; output: string }> {
  return new Promise((done, failed) => {
    const child = spawn(process.execPath, ["--import", "tsx", "--import", join(HERE, "no-network.mjs"), "src/server.ts"], {
      cwd: BACKEND,
      env: { PATH: process.env.PATH ?? "", HOME: process.env.HOME ?? "", RPC_URL: rpcUrl, UPLOAD_TOKEN: "an-upload-secret-of-the-operator", ...env },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let output = "";
    child.stdout.on("data", (chunk: Buffer) => (output += chunk.toString()));
    child.stderr.on("data", (chunk: Buffer) => (output += chunk.toString()));
    child.on("error", failed);
    child.on("close", (code) => done({ code, output }));
  });
}

describe("the RPC URL in the service's logs", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("ok: at startup the URL is replaced when it is written the way viem writes it", async () => {
    const { code, output } = await startServer("https://rpc.invalid/v2/SECRETKEY123");
    expect(code).toBe(1);
    expect(output).toContain("cannot reach the RPC");
    expect(output).toContain("<rpc>");
    expect(output).not.toContain("SECRETKEY123");
    expect(output).not.toContain("an-upload-secret-of-the-operator");
  }, 30_000);

  it.each([
    ["an explicit default port", "https://rpc.invalid:443/v2/SECRETKEY123"],
    ["a carriage return at the end (a variable pasted, or sourced from a .env, with Windows line ends)", "https://rpc.invalid/v2/SECRETKEY123\r"],
    ["a user name and password in front", "https://user:pass@rpc.invalid/v2/SECRETKEY123"],
    ["upper case in the host", "https://RPC.invalid/v2/SECRETKEY123"],
    ["a space at the end", "https://rpc.invalid/v2/SECRETKEY123 "],
    ["the key in the query", "https://rpc.invalid/rpc?apikey=SECRETKEY123"],
  ])("fixed (F8): server.ts does not print the key at startup when RPC_URL has %s", async (_, rpcUrl) => {
    const { code, output } = await startServer(rpcUrl);
    expect(code).toBe(1);
    expect(output).toContain("cannot reach the RPC");
    expect(output).not.toContain("SECRETKEY123");
    expect(output).not.toContain("user:pass");
  }, 30_000);

  it("fixed (F8): nor does any failed read afterwards", async () => {
    const rpcUrl = "https://RPC.invalid/v2/SECRETKEY123";
    const logged = vi.spyOn(console, "error").mockImplementation(() => {});
    const client = createPublicClient({
      chain: baseChain,
      transport: http(rpcUrl, { retryCount: 0, fetchFn: async () => Promise.reject(new TypeError("fetch failed")) }),
    }) as PublicClient;
    const store = new MemoryStore();
    const file = epochFile(100, 199, [{ account: ALICE, token: USDC, amount: 1n }]);
    await store.save(file, await packTree(allocationsOf(file)), "operator");
    const app = createApp({ store, clientFor: () => client, redact: (text) => hideUrl(text, rpcUrl) }); // as server.ts does

    const response = await app.request(`/v1/${CHAIN_ID}/${REWARDS}/epochs`);
    expect(response.status).toBe(502);
    expect(await response.text()).not.toContain("SECRETKEY123");
    const log = logged.mock.calls.flat().join("\n");
    expect(log).toContain("<rpc>");
    expect(log).not.toContain("SECRETKEY123");
  });
});

describe("what server.ts starts with", () => {
  const RPC = "https://rpc.invalid/v2/SECRETKEY123";
  const WOULD_LISTEN = 42; // no-network.mjs stops the process where it would bind its port

  it("ok: in production, no database means no start, unless ALLOW_MEMORY_STORE=1 says so", async () => {
    const refused = await startServer(RPC, { AUDIT_CHAIN_ID: "8453", NODE_ENV: "production" });
    expect(refused.code).toBe(1);
    expect(refused.output).toContain("DATABASE_URL is required in production");

    const allowed = await startServer(RPC, { AUDIT_CHAIN_ID: "8453", NODE_ENV: "production", ALLOW_MEMORY_STORE: "1" });
    expect(allowed.code).toBe(WOULD_LISTEN);
    expect(allowed.output).toContain("kept in memory and lost on restart");

    // Outside production it starts on memory with a warning, as the README says.
    const development = await startServer(RPC, { AUDIT_CHAIN_ID: "8453" });
    expect(development.code).toBe(WOULD_LISTEN);
  }, 30_000);

  it("ok: an upload secret shorter than sixteen characters is refused, and not echoed", async () => {
    const short = await startServer(RPC, { AUDIT_CHAIN_ID: "8453", UPLOAD_TOKEN: "short-secret-15" });
    expect(short.code).toBe(1);
    expect(short.output).toContain("UPLOAD_TOKEN must be at least 16 characters");
    expect(short.output).not.toContain("short-secret-15");
  }, 30_000);

  it("fixed (F15): HOST keeps the server to one interface; the end-to-end scripts keep it to this machine", async () => {
    const local = await startServer(RPC, { AUDIT_CHAIN_ID: "8453", PORT: "18791", HOST: "127.0.0.1" });
    expect(local.code).toBe(WOULD_LISTEN);
    expect(local.output).toContain("would listen now: port 18791, hostname 127.0.0.1");
    // Without it, every interface, as a container needs.
    const open = await startServer(RPC, { AUDIT_CHAIN_ID: "8453", PORT: "18791" });
    expect(open.output).toContain("would listen now: port 18791, hostname none given (every interface)");
    // The scripts start it on a developer's machine, with an upload secret that is printed in the scripts themselves.
    for (const script of ["e2e-fork.sh", "e2e-token-fork.sh"]) {
      const text = readFileSync(join(BACKEND, "../../script", script), "utf8");
      expect(text, script).toMatch(/HOST=127\.0\.0\.1 .*packages\/backend\/src\/server\.ts/);
    }
  }, 30_000);

  it("REWARDS names the contracts whose first file an agent may give, and has to be addresses", async () => {
    const wrong = await startServer(RPC, { AUDIT_CHAIN_ID: "8453", REWARDS: "0x2222222222222222222222222222222222222222,nope" });
    expect(wrong.code).toBe(1);
    expect(wrong.output).toContain("REWARDS is a comma-separated list of addresses");
    const right = await startServer(RPC, { AUDIT_CHAIN_ID: "8453", REWARDS: " 0x2222222222222222222222222222222222222222 , " });
    expect(right.code).toBe(WOULD_LISTEN);
  }, 30_000);
});

describe("answers about one account", () => {
  it("ok: answers about one account are marked no-store, errors included", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const chain = new FakeChain();
    const app = createApp({ store: new MemoryStore(), clientFor: () => chain.client(), uploadToken: "upload-secret-for-tests", now: () => 1_000 });
    const first = epochFile(100, 199, [{ account: ALICE, token: USDC, amount: 60n }]);
    await app.request(`/v1/${CHAIN_ID}/${REWARDS}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: "Bearer upload-secret-for-tests" },
      body: JSON.stringify(first),
    });
    chain.publish(first, 500);

    const ok = await app.request(`/v1/${CHAIN_ID}/${REWARDS}/accounts/${ALICE}`);
    expect([ok.status, ok.headers.get("cache-control"), ok.headers.get("access-control-allow-origin")]).toEqual([200, "no-store", "*"]);
    const bad = await app.request(`/v1/${CHAIN_ID}/${REWARDS}/accounts/${ALICE}?token=nonsense`);
    expect([bad.status, bad.headers.get("cache-control")]).toEqual([400, "no-store"]);
    chain.down = true;
    const down = await app.request(`/v1/${CHAIN_ID}/${REWARDS}/accounts/${ALICE}`);
    expect([down.status, down.headers.get("cache-control")]).toEqual([502, "no-store"]);
  });
});
