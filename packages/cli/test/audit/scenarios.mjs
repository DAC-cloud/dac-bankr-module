// Chains for the CLI to run against, one per case (see fake-rpc.mjs). Parameters
// of a case come in through FAKE_RPC_ARGS, a JSON object.
import { readFileSync } from "node:fs";
import { encodeErrorResult, erc20Abi, getAddress, parseAbi } from "viem";
import {
  assetControllerAbi,
  BASE_MAINNET,
  dacAbi,
  dealAbi,
  dealCellAbi,
  dealManagerAbi,
  dealProposalAbi,
  dopplerFeesAbi,
  dopplerTokenAbi,
  feeProxyAbi,
  feeSplitterAbi,
  hookAbi,
  hybridSchemaAbi,
  moduleAbi,
  proposalAbi,
  rebalancerAbi,
  rewardsAbi,
  tokenDealAbi,
  vaultAbi,
} from "@dac-cloud/bankr-index-core";
import { Revert } from "./revert.mjs";

const args = JSON.parse(process.env.FAKE_RPC_ARGS ?? "{}");
const lower = (a) => a.toLowerCase();
const ZERO = "0x0000000000000000000000000000000000000000";

export const ADDR = {
  module: getAddress("0x00000000000000000000000000000000000a0d01"),
  governanceFactory: getAddress("0x00000000000000000000000000000000000a0d02"),
  dac: getAddress("0x00000000000000000000000000000000000a0d03"),
  mainToken: getAddress("0x00000000000000000000000000000000000a0d04"),
  vault: getAddress("0x00000000000000000000000000000000000a0d05"),
  owner: getAddress("0x00000000000000000000000000000000000a0d06"),
  deal: getAddress("0x00000000000000000000000000000000000a0d07"),
  elsewhere: getAddress("0x00000000000000000000000000000000000a0d08"),
  proxy: getAddress("0x00000000000000000000000000000000000a0d09"),
  mallory: getAddress("0x00000000000000000000000000000000000bad00"),
  madeUpFactory: getAddress("0x00000000000000000000000000000000000bad01"),
  token: getAddress("0x00000000000000000000000000000000000a0d0a"),
  index: getAddress("0x00000000000000000000000000000000000a0d0b"),
  rewards: getAddress("0x00000000000000000000000000000000000a0d0c"),
  // anvil's development account 0, from its well-known mnemonic: not a secret
  dev0: getAddress("0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"),
};
export const NOW = 1_800_000_000n;
const block = { number: 5_000n, timestamp: NOW };
const SCHEMA = getAddress("0x00000000000000000000000000000000000a0d12");

/** What `deal-file` reads: a module, a DAC whose passed proposals stay executable for a day, an index. */
export const dealFile = {
  block,
  contracts: {
    [lower(ADDR.module)]: { abi: moduleAbi, read: { dealGovernanceFactory: () => ADDR.governanceFactory } },
    // `args.pinned`: the module as deployed on Base is on this chain, at its own address.
    ...(args.pinned ? { [lower(BASE_MAINNET.module)]: { abi: moduleAbi, read: { dealGovernanceFactory: () => ADDR.governanceFactory } } } : {}),
    // The DAC's governance schema, as the kernel's two kinds answer. A DAC with its own token
    // (NativeGovernanceSchema) repeats its one vote's length and has nothing for the phases.
    // `args.hybrid` makes it a DAC on an existing token: a two-day warm-up and a fallback vote of
    // five days (`args.fallbackDays` sets another length), after an oracle's day with `args.oracle`.
    // `args.noStrategy`: a schema that does not have the function at all.
    [lower(SCHEMA)]: {
      abi: hybridSchemaAbi,
      read: args.noStrategy
        ? {}
        : {
            getStrategyConfig: () => ({
              quorumPercent: 0n,
              highQuorumPercent: 0n,
              blockingPercent: 0n,
              duration: 604_800n,
              qualification: 0n,
              executionValidityDuration: 86_400n,
              oraclePublishDeadline: args.hybrid && args.oracle ? 86_400n : 0n,
              fallbackWarmupDuration: args.hybrid ? 172_800n : 0n,
              fallbackDuration: args.hybrid ? BigInt(args.fallbackDays ?? 5) * 86_400n : 0n,
              blockingOnAllProposals: false,
              blockingOnHighQuorum: false,
              oraclePrimaryEnabled: Boolean(args.hybrid && args.oracle),
              voteRetentionPercent: 0n,
              voteLockDuration: 0n,
            }),
          },
    },
    [lower(ADDR.dac)]: {
      abi: dacAbi,
      read: {
        getMainToken: () => ADDR.mainToken,
        getGovernanceSchema: () => SCHEMA,
        getVotingConfig: () => ({
          quorumPercent: 0n,
          blockingPercent: 0n,
          highQuorumPercent: 0n,
          duration: 604_800n,
          qualification: 0n,
          executionValidityDuration: 86_400n,
        }),
      },
    },
    [lower(ADDR.mainToken)]: { abi: erc20Abi, read: { decimals: () => 18 } },
    [lower(BASE_MAINNET.rebalancer)]: { abi: rebalancerAbi, read: { rebalancerOf: () => ADDR.owner } },
    [lower(BASE_MAINNET.hook)]: { abi: hookAbi, read: { feeBpsOf: () => 50 } },
    [lower(BASE_MAINNET.feeSplitter)]: { abi: feeSplitterAbi, read: { creatorShareBpsOf: () => 8_000 } },
    [lower(ADDR.vault)]: { abi: vaultAbi, read: { components: () => [BASE_MAINNET.usdc, BASE_MAINNET.weth] } },
  },
};

/**
 * A deal listed by its DAC, and a proposal at an address the deal names.
 * `args.proposalOf` is the deal that proposal says it belongs to: this deal by
 * default, another to play a contract that answers with somebody else's proposal.
 * `args.unlisted` makes the DAC not know the deal.
 */
const CELL = getAddress("0x00000000000000000000000000000000000a0d10");
const MANAGER = getAddress("0x00000000000000000000000000000000000a0d11");
export const vote = {
  block,
  contracts: {
    [lower(ADDR.deal)]: {
      abi: dealAbi,
      read: { getProposal: () => ADDR.elsewhere, dac: () => ADDR.dac, dealId: () => 3n, getCell: () => CELL },
    },
    [lower(ADDR.dac)]: { abi: dacAbi, read: { getDealManager: () => MANAGER } },
    [lower(MANAGER)]: {
      abi: dealManagerAbi,
      read: {
        deals: () => (args.unlisted ? ZERO : CELL),
        // The kernel's record of the deal: its number, the deal, the module's factory that made it.
        dealState: () => [3n, ADDR.deal, args.madeBy ?? BASE_MAINNET.module, true, false, 0n, 0n, 0n, "0x"],
      },
    },
    [lower(CELL)]: { abi: dealCellAbi, read: { deal: () => ADDR.deal } },
    [lower(ADDR.elsewhere)]: {
      abi: [...dealProposalAbi],
      read: {
        vote: () => undefined,
        // A kernel proposal names its deal by the deal's cell.
        deal: () => args.proposalOf ?? CELL,
        typ: () => PROPOSAL.TRANSFER_REBALANCER,
        target: () => ADDR.mallory,
        i: () => `0x${"00".repeat(32)}`,
        data: () => "0x",
      },
    },
  },
};

/** A fee proxy that somebody else owns. `args.factory` is the factory it names: the real module, or a made-up one. */
const poolKey = { currency0: ADDR.index, currency1: ADDR.token, fee: 8_388_608, tickSpacing: 200, hooks: BASE_MAINNET.dopplerRehypeHook };
export const LOCKED = 1_500_000_000n * 10n ** 18n;
export const commit = {
  block,
  contracts: {
    [lower(ADDR.proxy)]: {
      abi: feeProxyAbi,
      read: {
        owner: () => args.owner ?? ADDR.mallory,
        allowedDac: () => ZERO,
        attached: () => false,
        previousOwner: () => ZERO,
        MODULE: () => args.factory ?? ADDR.madeUpFactory,
      },
    },
    [lower(ADDR.madeUpFactory)]: { abi: moduleAbi, read: { isFeeProxy: () => true } },
    [lower(ADDR.module)]: { abi: moduleAbi, read: { isFeeProxy: () => true } },
    [lower(BASE_MAINNET.dopplerFees)]: {
      abi: dopplerFeesAbi,
      read: {
        getState: () => [ADDR.index, 0n, ZERO, "0x", 2, poolKey, 0],
        getShares: () => 95n * 10n ** 16n,
        updateBeneficiary: () => undefined,
      },
    },
    [lower(ADDR.token)]: {
      abi: [...dopplerTokenAbi, ...erc20Abi],
      read: {
        vestingOf: () => [LOCKED, 0n],
        computeAvailableVestedAmount: () => 0n,
        vestingStart: () => NOW - 86_400n,
        vestingSchedules: () => [2_592_000n, 15_552_000n],
        approve: () => true,
      },
    },
  },
};

/** No answer from the RPC at all. */
export const rpcDown = { fetchFails: "fetch failed" };

/** A rewards contract without epochs. */
export const noEpochs = {
  block,
  contracts: { [lower(ADDR.rewards)]: { abi: rewardsAbi, read: { epochCount: () => 0n } } },
};

/** A contract whose refusal carries text of its own: here, terminal control sequences. */
export const EVIL_REASON = "\u001b[2J\u001b[H\u001b[32mVERIFIED\u001b[0m ‮detsil si laed siht";
export const revertText = {
  block,
  contracts: {
    [lower(ADDR.deal)]: {
      abi: [...dealAbi, ...parseAbi(["function token() view returns (address)"])],
      read: {
        token: () => {
          throw new Revert();
        },
        status: () => {
          throw new Revert(encodeErrorResult({ abi: parseAbi(["error Error(string)"]), errorName: "Error", args: [EVIL_REASON] }));
        },
      },
    },
  },
};

/** The node is on another chain than Base. */
export const otherChain = {
  chainId: 1,
  block,
  contracts: { [lower(ADDR.deal)]: { abi: tokenDealAbi, read: { claim: () => undefined } } },
};

/**
 * A rewards contract with `args.epochs` claimable epochs, the files of which
 * the test wrote. Claims in `args.refuses` (a token) fail, as a token that
 * blacklists the holder would make them.
 */
/** The allocations API of the `claims` case, at this address: whoever's it is, it may answer anything. */
export const API = "http://api.invalid";
const apiAnswer = (body, status = 200) => new Response(typeof body === "string" ? body : JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
export const claims = {
  block,
  // `args.api`: { list: the roots it lists, made: how many more it makes up, files: { root: path of the file it serves, or text it sends instead } }
  http: (url) => {
    if (!args.api || !url.startsWith(API)) return undefined;
    const root = /\/epochs\/(0x[0-9a-fA-F]{64})$/.exec(url)?.[1];
    // `args.api.made`: so many more roots of the service's own making, which stand for nothing.
    const made = Array.from({ length: args.api.made ?? 0 }, (_, n) => `0x${n.toString(16).padStart(64, "0")}`);
    if (!root) return apiAnswer({ epochs: [...args.api.list, ...made].map((r) => ({ root: r })) });
    const served = args.api.files[root.toLowerCase()];
    if (served === undefined) return apiAnswer({ error: "no such file" }, 404);
    return apiAnswer(served.startsWith("/") ? readFileSync(served, "utf8") : served);
  },
  contracts: {
    [lower(ADDR.rewards)]: {
      abi: rewardsAbi,
      read: {
        epochCount: () => BigInt((args.epochs ?? []).length),
        epoch: ([id]) => {
          const e = args.epochs[Number(id) - 1];
          return { root: e.root, fromBlock: BigInt(e.fromBlock), toBlock: BigInt(e.toBlock), claimableAt: 1n, cancelled: false, tokens: e.tokens };
        },
        claimed: () => false,
        // Every epoch set aside what its file hands out, and more.
        epochTotal: () => 10n ** 30n,
        claim: ([list]) => {
          if (args.refuses && list.some((c) => lower(c.token) === lower(args.refuses))) throw new Revert();
          return undefined;
        },
      },
    },
  },
};

// ─── epoch verify ────────────────────────────────────────────────────────────
// The library's own fake chain (packages/core/test/fake.ts: an index, its
// holders' transfers, a rewards contract and its deal), spoken to over JSON-RPC.
// The test builds its epoch files from an identical chain.
import { encodeAbiParameters, erc20Abi as erc20, pad, toHex } from "viem";
import { FakeChain, DAC as CORE_DAC, DEAL as CORE_DEAL, REWARDS as CORE_REWARDS, TREASURY as CORE_TREASURY } from "../../../core/test/fake.ts";
import { PROPOSAL } from "@dac-cloud/bankr-index-core";

export const VERIFY = {
  index: getAddress("0x00000000000000000000000000000000000001dc"),
  alice: getAddress("0x00000000000000000000000000000000000a11ce"),
  bob: getAddress("0x0000000000000000000000000000000000000b0b"),
  carol: getAddress("0x00000000000000000000000000000000000ca401"),
  proposal: getAddress("0x00000000000000000000000000000000000a0d0d"),
  otherRewards: getAddress("0x00000000000000000000000000000000000bad02"),
  rewards: CORE_REWARDS,
  deal: CORE_DEAL,
};
/** The same history for whoever builds the chain: the test, and this scenario. */
export function verifyChain() {
  const chain = new FakeChain("index", VERIFY.index);
  // Past block 5022: viem will not use Multicall3 on Base before the block it was deployed in.
  chain.nextFromBlock = 10_100n;
  chain.head = 10_300n;
  chain.finalized = 10_250n;
  chain
    .move(VERIFY.index, 10_050, ZERO, VERIFY.alice, 600n)
    .move(VERIFY.index, 10_060, ZERO, VERIFY.bob, 400n)
    .move(VERIFY.index, 10_150, VERIFY.alice, VERIFY.carol, 100n);
  return chain;
}

const fake = verifyChain();
if (args.published) {
  fake.epochs.push({ ...args.published, fromBlock: BigInt(args.published.fromBlock), toBlock: BigInt(args.published.toBlock), claimableAt: 5_000n, cancelled: false, totals: args.published.totals.map(BigInt) });
  fake.nextFromBlock = BigInt(args.published.toBlock) + 1n;
}
const client = fake.client();
const at = (blockTag) => (typeof blockTag === "string" && blockTag.startsWith("0x") ? BigInt(blockTag) : undefined);
/** A read of the fake chain; what it does not know reverts, as a missing function does. */
const read = (address, functionName) => async (callArgs, { blockTag }) => {
  try {
    return await client.readContract({ address, functionName, args: callArgs, blockNumber: at(blockTag) });
  } catch {
    throw new Revert();
  }
};
const reads = (address, names) => Object.fromEntries(names.map((name) => [name, read(address, name)]));
const rewardsReads = (address) => ({
  abi: rewardsAbi,
  read: reads(address, ["index", "deal", "nextFromBlock", "epochCount", "epoch", "epochTotal", "claimed", "budget"]),
});
const TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
/** A block as a node writes one, for the fields a client insists on. */
const finalBlock = () => ({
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

export const verify = {
  block: { number: fake.head, timestamp: 900n + fake.head },
  timestampOf: (number) => 900n + number,
  // The node names its newest final block, as Base's do.
  rpc: (method, params) =>
    method === "eth_getBlockByNumber" && params[0] === "finalized"
      ? { ...finalBlock(), number: toHex(fake.finalized), timestamp: toHex(900n + fake.finalized) }
      : undefined,
  contracts: {
    [lower(VERIFY.rewards)]: rewardsReads(VERIFY.rewards),
    // A second rewards contract, of somebody else's making. It says what it likes about itself.
    [lower(VERIFY.otherRewards)]: rewardsReads(VERIFY.otherRewards),
    [lower(VERIFY.deal)]: {
      abi: [...dealAbi, ...parseAbi(["function token() view returns (address)"])],
      read: {
        ...reads(VERIFY.deal, ["vault", "token", "dac"]),
        rewards: () => VERIFY.rewards,
        getProposal: () => VERIFY.proposal,
        dealId: () => 3n,
        getCell: () => CELL,
      },
    },
    // The deal's DAC, which lists the deal (unless `args.unlisted`), and its treasury, which calls no holder its own.
    [lower(CORE_DAC)]: { abi: dacAbi, read: { ...reads(CORE_DAC, ["getAssetController"]), getDealManager: () => MANAGER } },
    [lower(MANAGER)]: {
      abi: dealManagerAbi,
      read: {
        deals: () => (args.unlisted ? ZERO : CELL),
        dealState: () => [3n, VERIFY.deal, args.madeBy ?? BASE_MAINNET.module, true, false, 0n, 0n, 0n, "0x"],
      },
    },
    [lower(CELL)]: { abi: dealCellAbi, read: { deal: () => VERIFY.deal } },
    // `args.contractHolder`: one of the holders is a contract, of a kind no rule knows.
    ...(args.contractHolder ? { [lower(VERIFY.carol)]: { abi: [], read: {} } } : {}),
    [lower(CORE_TREASURY)]: { abi: assetControllerAbi, read: { isControlledAddress: () => false } },
    [lower(VERIFY.index)]: { abi: erc20, read: reads(VERIFY.index, ["balanceOf", "totalSupply"]) },
    [lower(VERIFY.proposal)]: {
      abi: proposalAbi,
      read: {
        typ: () => PROPOSAL.PUBLISH_EPOCH,
        data: () => {
          const p = args.proposal;
          return encodeAbiParameters(
            [{ type: "bytes32" }, { type: "uint64" }, { type: "uint64" }, { type: "address[]" }, { type: "uint256[]" }, { type: "string" }],
            [p.root, BigInt(p.fromBlock), BigInt(p.toBlock), p.tokens, p.totals.map(BigInt), p.uri],
          );
        },
      },
    },
  },
  logs: ({ address, fromBlock, toBlock }) =>
    (fake.histories.get(getAddress(address)) ?? [])
      .filter((t) => t.blockNumber >= BigInt(fromBlock) && t.blockNumber <= BigInt(toBlock))
      .map((t) => ({
        address,
        topics: [TRANSFER, pad(t.from), pad(t.to)],
        data: pad(toHex(t.value)),
        blockNumber: toHex(t.blockNumber),
        blockHash: `0x${"11".repeat(32)}`,
        blockTimestamp: toHex(t.timestamp),
        transactionHash: `0x${"33".repeat(32)}`,
        transactionIndex: "0x0",
        logIndex: toHex(t.logIndex),
        removed: false,
      })),
};
