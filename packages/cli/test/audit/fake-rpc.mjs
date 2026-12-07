// Security review harness: a chain for the CLI to talk to, without a port and
// without a network. Loaded into the CLI's own process ahead of it:
//
//   node --import tsx --import ./test/audit/fake-rpc.mjs src/index.ts <command...>
//
// It replaces `fetch`. JSON-RPC sent to FAKE_RPC_URL is answered from the
// scenario module named by FAKE_RPC_SCENARIO (export FAKE_RPC_CASE picks one of
// its cases); every request is appended to FAKE_RPC_LOG as a line of JSON, so a
// test can read back exactly what the CLI asked for and what it sent.
import { appendFileSync } from "node:fs";
import { decodeAbiParameters, decodeFunctionData, deploylessCallViaBytecodeBytecode, encodeFunctionResult, keccak256, multicall3Abi, toHex } from "viem";
import { POOL_PROBE_CODE, poolProbeAbi } from "@dac-cloud/bankr-index-core";
import { Revert } from "./revert.mjs";

const RPC = process.env.FAKE_RPC_URL ?? "http://rpc.invalid/";
const LOG = process.env.FAKE_RPC_LOG;
const cases = await import(process.env.FAKE_RPC_SCENARIO);
const scenario = cases[process.env.FAKE_RPC_CASE ?? "default"];
if (!scenario) throw new Error(`no scenario ${process.env.FAKE_RPC_CASE}`);

const MULTICALL3 = "0xca11bde05977b3631167028862be2a173976ca11";
const hex = (n) => toHex(BigInt(n));
const log = (entry) => LOG && appendFileSync(LOG, JSON.stringify(entry, (_, v) => (typeof v === "bigint" ? v.toString() : v)) + "\n");

const head = () => ({ number: scenario.block?.number ?? 1_000n, timestamp: scenario.block?.timestamp ?? 1_700_000_000n });
const blockObject = (number, timestamp) => ({
  number: hex(number),
  timestamp: hex(timestamp),
  hash: `0x${"11".repeat(32)}`,
  parentHash: `0x${"22".repeat(32)}`,
  baseFeePerGas: "0x64",
  gasLimit: "0x1c9c380",
  gasUsed: "0x0",
  miner: `0x${"00".repeat(20)}`,
  difficulty: "0x0",
  totalDifficulty: "0x0",
  extraData: "0x",
  logsBloom: `0x${"00".repeat(256)}`,
  mixHash: `0x${"00".repeat(32)}`,
  nonce: "0x0000000000000000",
  receiptsRoot: `0x${"00".repeat(32)}`,
  sha3Uncles: `0x${"00".repeat(32)}`,
  size: "0x0",
  stateRoot: `0x${"00".repeat(32)}`,
  transactionsRoot: `0x${"00".repeat(32)}`,
  transactions: [],
  uncles: [],
});

const NO_WORD = `0x${"00".repeat(32)}`;

/**
 * Code that is run in the call, not deployed: the client wraps it, and the
 * call for it, in a constructor. The one such code the tooling runs is the
 * probe that asks accounts whether they are pools (src/tooling/PoolProbe.sol):
 * each account answers for itself, and one that fails says nothing.
 */
async function runCode(data, from, blockTag) {
  if (!data.startsWith(deploylessCallViaBytecodeBytecode)) throw new Revert();
  const [code, inner] = decodeAbiParameters([{ type: "bytes" }, { type: "bytes" }], `0x${data.slice(deploylessCallViaBytecodeBytecode.length)}`);
  if (code !== POOL_PROBE_CODE) throw new Revert();
  const { args } = decodeFunctionData({ abi: poolProbeAbi, data: inner });
  const word = async (account, selector) => {
    try {
      const answer = await ethCall({ to: account, data: selector, from }, blockTag);
      return answer.length >= 66 ? `0x${answer.slice(2, 66)}` : NO_WORD;
    } catch (error) {
      if (!(error instanceof Revert)) throw error;
      return NO_WORD;
    }
  };
  const token0 = [];
  const token1 = [];
  for (const account of args[0]) {
    token0.push(await word(account, "0x0dfe1681"));
    token1.push(await word(account, "0xd21220a7"));
  }
  return encodeFunctionResult({ abi: poolProbeAbi, functionName: "ask", result: [token0, token1] });
}

async function ethCall({ to, data, from }, blockTag) {
  if (!to) return runCode(data, from, blockTag);
  const address = to.toLowerCase();
  if (address === MULTICALL3) {
    const { functionName, args } = decodeFunctionData({ abi: multicall3Abi, data });
    if (functionName !== "aggregate3") throw new Revert();
    const results = [];
    for (const call of args[0]) {
      try {
        results.push({ success: true, returnData: await ethCall({ to: call.target, data: call.callData, from }, blockTag) });
      } catch (error) {
        if (!(error instanceof Revert) || !call.allowFailure) throw error;
        results.push({ success: false, returnData: error.data });
      }
    }
    return encodeFunctionResult({ abi: multicall3Abi, functionName: "aggregate3", result: results });
  }
  const target = scenario.contracts?.[address];
  if (!target) return "0x"; // no code there
  let call;
  try {
    call = decodeFunctionData({ abi: target.abi, data });
  } catch {
    throw new Revert(); // no such function
  }
  const handler = target.read?.[call.functionName];
  if (!handler) throw new Revert();
  const result = await handler(call.args ?? [], { to, from, data, blockTag });
  return encodeFunctionResult({ abi: target.abi, functionName: call.functionName, result });
}

const sent = [];
async function answer(method, params) {
  const custom = await scenario.rpc?.(method, params);
  if (custom !== undefined) return custom;
  const at = head();
  switch (method) {
    case "eth_chainId":
      return hex(scenario.chainId ?? 8453);
    case "eth_blockNumber":
      return hex(at.number);
    case "eth_getBlockByNumber": {
      const tag = params[0];
      const number = typeof tag === "string" && tag.startsWith("0x") ? BigInt(tag) : at.number;
      return blockObject(number, scenario.timestampOf ? scenario.timestampOf(number) : at.timestamp - (at.number - number));
    }
    case "eth_getCode":
      return scenario.contracts?.[params[0].toLowerCase()] ? "0x00" : "0x";
    case "eth_call":
      return ethCall(params[0], params[1]);
    case "eth_getLogs":
      return scenario.logs ? scenario.logs(params[0]) : [];
    case "eth_getTransactionCount":
      return hex(sent.length);
    case "eth_estimateGas":
      return "0x30d40";
    case "eth_maxPriorityFeePerGas":
      return "0x1";
    case "eth_gasPrice":
      return "0x65";
    case "eth_sendRawTransaction": {
      const hash = keccak256(params[0]);
      sent.push(hash);
      return hash;
    }
    case "eth_getTransactionByHash":
      return null;
    case "eth_getTransactionReceipt":
      return {
        transactionHash: params[0],
        transactionIndex: "0x0",
        blockHash: `0x${"11".repeat(32)}`,
        blockNumber: hex(at.number + 1n),
        from: `0x${"00".repeat(20)}`,
        to: null,
        cumulativeGasUsed: "0x5208",
        gasUsed: "0x5208",
        effectiveGasPrice: "0x65",
        contractAddress: null,
        logs: scenario.receiptLogs ?? [],
        logsBloom: `0x${"00".repeat(256)}`,
        status: "0x1",
        type: "0x2",
      };
    default:
      throw Object.assign(new Error(`the fake chain does not know ${method}`), { code: -32601 });
  }
}

async function respond(request) {
  log({ method: request.method, params: request.params });
  try {
    return { jsonrpc: "2.0", id: request.id, result: await answer(request.method, request.params ?? []) };
  } catch (error) {
    if (error instanceof Revert) {
      return { jsonrpc: "2.0", id: request.id, error: { code: 3, message: "execution reverted", data: error.data } };
    }
    return { jsonrpc: "2.0", id: request.id, error: { code: error.code ?? -32000, message: String(error.message ?? error) } };
  }
}

const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });

globalThis.fetch = async (input, init = {}) => {
  const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
  // The scenario may stand in for anything else the CLI fetches (the allocations API).
  const other = await scenario.http?.(url, init);
  if (other) {
    log({ http: url, method: init.method ?? "GET", headers: init.headers ?? {} });
    return other;
  }
  if (!url.startsWith(new URL(RPC).origin)) {
    log({ refused: url });
    throw new TypeError("fetch failed: the audit harness has no network");
  }
  if (scenario.fetchFails) throw new TypeError(scenario.fetchFails);
  const body = JSON.parse(init.body);
  return json(Array.isArray(body) ? await Promise.all(body.map(respond)) : await respond(body));
};
