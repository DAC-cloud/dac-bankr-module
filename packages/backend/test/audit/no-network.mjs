// Security review harness for `src/server.ts`: loaded ahead of it, so that it
// can be started as it is in production and still reach nothing and bind nothing.
//   node --import tsx --import ./test/audit/no-network.mjs src/server.ts
import net from "node:net";

// Every request to the RPC fails, as when the endpoint is down or the key is
// wrong. With AUDIT_CHAIN_ID set, the one question the server asks at startup
// (eth_chainId) is answered, so that it gets as far as choosing its store.
globalThis.fetch = async (_url, init) => {
  const chainId = process.env.AUDIT_CHAIN_ID;
  const body = chainId && typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
  if (body?.method === "eth_chainId") {
    return new Response(JSON.stringify({ jsonrpc: "2.0", id: body.id, result: `0x${Number(chainId).toString(16)}` }), {
      headers: { "content-type": "application/json" },
    });
  }
  throw new TypeError("fetch failed");
};
// No port, whatever the server decides: where it would listen, it stops instead.
net.Server.prototype.listen = function (port, hostname) {
  // With no hostname Node binds the wildcard address: every interface of the machine.
  console.error(`AUDIT: the server would listen now: port ${port}, hostname ${hostname === undefined ? "none given (every interface)" : hostname}`);
  process.exit(42);
};
