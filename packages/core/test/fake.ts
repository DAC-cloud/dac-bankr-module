import {
  ContractFunctionExecutionError,
  ContractFunctionZeroDataError,
  decodeFunctionData,
  encodeFunctionResult,
  getAddress,
  HttpRequestError,
  pad,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { assetControllerAbi, bankrLaunchFactoryAbi, POOL_PROBE_CODE, type Transfer } from "../src/index.ts";

export const ZERO = "0x0000000000000000000000000000000000000000" as Address;
export const REWARDS = getAddress("0x00000000000000000000000000000000000feed5");
export const DEAL = getAddress("0x000000000000000000000000000000000000dea1");
export const PROXY = getAddress("0x000000000000000000000000000000000000f00d");
export const DAC = getAddress("0x0000000000000000000000000000000000000dac");
export const TREASURY = getAddress("0x00000000000000000000000000000000007ea5e7");

export interface FakeEpoch {
  root: Hex;
  fromBlock: bigint;
  toBlock: bigint;
  claimableAt: bigint;
  cancelled: boolean;
  tokens: Address[];
  totals: bigint[];
}

/**
 * Stands in for the chain: tokens whose state is the replay of their transfer
 * histories, one block per second, and a rewards contract with its deal.
 */
export class FakeChain {
  histories = new Map<Address, Transfer[]>();
  epochs: FakeEpoch[] = [];
  claimed = new Set<string>();
  nextFromBlock = 100n;
  head = 300n;
  /** The newest final block; undefined for a node that does not report one. */
  finalized: bigint | undefined = 250n;
  /** A node that names no safe block either. */
  noSafe = false;
  budget = 1_000_000n;
  /** Tokens that keep what is sent to the zero address instead of burning it. */
  keepsAtZero = new Set<Address>();
  /** Accounts that are liquidity pools, and the two tokens each names. */
  pools = new Map<Address, [Address, Address]>();
  /** Accounts the DAC's asset controller calls its own. */
  controlled = new Set<Address>();
  /** Accounts Bankr's launch factory calls its own (a launch's escrow, its distributor). */
  bankrSuite = new Set<Address>();
  /** Accounts that are contracts of some other kind (a wallet, a vault). */
  contracts = new Set<Address>();
  /** Accounts with a key that have delegated to some code (EIP-7702). */
  delegated = new Set<Address>();
  /** Accounts that do not answer when asked what they are: they spend the gas of the question, or fail outright. */
  unanswering = new Set<Address>();
  /** The node fails the call that asks accounts whether they are pools (a rate limit, a node that will not run it). */
  probeDown = false;
  /** A client that batches its questions to the DAC and to Bankr through Multicall3, as a real one does. */
  batching = false;
  /** The node fails the batch of questions as a whole (a rate limit, a call that ran out of gas). */
  batchDown = false;
  private logIndex = 0;

  constructor(
    readonly kind: "token" | "index",
    readonly held: Address,
    readonly wrapped: Address = ZERO,
  ) {}

  /** A transfer of `token` in `block`; from the zero address it is a mint. */
  move(token: Address, block: number, from: Address, to: Address, value: bigint): this {
    const history = this.histories.get(getAddress(token)) ?? [];
    history.push({ blockNumber: BigInt(block), logIndex: this.logIndex++, timestamp: 900 + block, from, to, value });
    this.histories.set(getAddress(token), history);
    return this;
  }

  /** What a transfer loader returns: the token's whole history up to a block. */
  loadTransfers = async (token: Address, toBlock: bigint): Promise<Transfer[]> =>
    (this.histories.get(getAddress(token)) ?? []).filter((t) => t.blockNumber <= toBlock);

  private balance(token: Address, account: Address, at: bigint): bigint {
    let balance = 0n;
    for (const t of this.histories.get(getAddress(token)) ?? []) {
      if (t.blockNumber > at) continue;
      if (t.to === account) balance += t.value;
      if (t.from === account) balance -= t.value;
    }
    return balance;
  }

  client(): PublicClient {
    const missing = (functionName: string) =>
      new ContractFunctionExecutionError(new ContractFunctionZeroDataError({ functionName }), { abi: [], functionName });

    const down = () => new HttpRequestError({ url: "http://rpc.invalid", status: 429, details: "rate limited" });

    const readContract = async (call: {
      address?: Address;
      code?: Hex;
      functionName: string;
      args?: readonly unknown[];
      blockNumber?: bigint;
    }): Promise<unknown> => {
      const { functionName, args = [] } = call;
      const at = call.blockNumber ?? this.head;
      // The probe that is run, not deployed (src/tooling/PoolProbe.sol): each account
      // is asked with gas of its own, and one that fails to answer says nothing.
      if (call.code !== undefined) {
        if (call.code !== POOL_PROBE_CODE || functionName !== "ask") throw new Error("unexpected code run in a call");
        if (this.probeDown) throw down();
        const word = async (account: Address, name: "token0" | "token1"): Promise<Hex> => {
          if (this.unanswering.has(getAddress(account))) return pad("0x");
          const pool = this.pools.get(getAddress(account));
          return pool ? pad(pool[name === "token0" ? 0 : 1]) : pad("0x");
        };
        const accounts = args[0] as Address[];
        return [await Promise.all(accounts.map((a) => word(a, "token0"))), await Promise.all(accounts.map((a) => word(a, "token1")))];
      }
      const token = getAddress(call.address!);
      switch (functionName) {
        // Multicall3: the questions asked of the DAC's treasury and of Bankr's factory, answered in one go.
        case "aggregate3": {
          if (this.batchDown) throw down();
          const calls = args[0] as { target: Address; callData: Hex }[];
          return Promise.all(
            calls.map(async ({ target, callData }) => {
              for (const abi of [assetControllerAbi, bankrLaunchFactoryAbi]) {
                try {
                  const decoded = decodeFunctionData({ abi, data: callData });
                  const result = await readContract({ address: target, functionName: decoded.functionName, args: decoded.args, blockNumber: at });
                  return {
                    success: true,
                    returnData: encodeFunctionResult({ abi, functionName: decoded.functionName, result } as Parameters<typeof encodeFunctionResult>[0]),
                  };
                } catch {
                  // Not this contract's question.
                }
              }
              return { success: false, returnData: "0x" as Hex };
            }),
          );
        }
        // Tokens.
        case "balanceOf": {
          const account = args[0] as Address;
          if (account !== ZERO) return this.balance(token, account, at);
          // What was sent there and kept; mints come from the zero address without debiting it.
          if (!this.keepsAtZero.has(token)) return 0n;
          return (this.histories.get(token) ?? [])
            .filter((t) => t.blockNumber <= at && t.to === ZERO)
            .reduce((sum, t) => sum + t.value, 0n);
        }
        case "totalSupply": {
          // Mints less burns; a token that keeps what goes to the zero address burns nothing.
          let supply = 0n;
          for (const t of this.histories.get(token) ?? []) {
            if (t.blockNumber > at) continue;
            if (t.from === ZERO) supply += t.value;
            if (t.to === ZERO && !this.keepsAtZero.has(token)) supply -= t.value;
          }
          return supply;
        }
        // The rewards contract.
        case "index":
          return this.held;
        case "deal":
          return DEAL;
        case "nextFromBlock":
          return this.nextFromBlock;
        case "budget":
          return this.budget;
        case "epochCount":
          return BigInt(this.epochs.length);
        case "epoch":
          // An epoch that does not exist reads as all zeroes, as on the contract.
          return (
            this.epochs[Number(args[0] as bigint) - 1] ?? {
              root: `0x${"00".repeat(32)}`,
              fromBlock: 0n,
              toBlock: 0n,
              claimableAt: 0n,
              cancelled: false,
              tokens: [],
              totals: [],
            }
          );
        case "epochTotal": {
          const e = this.epochs[Number(args[0] as bigint) - 1]!;
          const n = e.tokens.findIndex((t) => getAddress(t) === getAddress(args[1] as Address));
          return n < 0 ? 0n : e.totals[n]!;
        }
        case "claimed":
          return this.claimed.has(`${args[0]}:${getAddress(args[1] as Address)}:${getAddress(args[2] as Address)}`);
        // The deal: a token deal names its token, an index deal its vault.
        case "token":
          if (this.kind === "index") throw missing(functionName);
          return this.held;
        case "vault":
          if (this.kind === "token") throw missing(functionName);
          return this.held;
        case "wrappedToken":
          if (this.kind === "index") throw missing(functionName);
          return this.wrapped;
        case "proxy":
          return PROXY;
        case "dac":
          return DAC;
        case "getAssetController":
          return TREASURY;
        // What an account says of itself, if it is a pool; what the DAC says of an account.
        case "token0":
        case "token1": {
          const pool = this.pools.get(token);
          if (!pool) throw missing(functionName);
          return pool[functionName === "token0" ? 0 : 1];
        }
        case "isControlledAddress":
          return this.controlled.has(getAddress(args[0] as Address));
        case "isSuite":
          return this.bankrSuite.has(getAddress(args[0] as Address));
        default:
          throw new Error(`unexpected read ${functionName}`);
      }
    };

    return {
      readContract,
      // A real client batches: balances through its own helper, which answers
      // whole or fails; the questions to the DAC and to Bankr through `aggregate3` above.
      ...(this.batching
        ? {
            multicall: async ({ contracts, blockNumber }: { contracts: Parameters<typeof readContract>[0][]; blockNumber?: bigint }) =>
              Promise.all(contracts.map((c) => readContract({ ...c, blockNumber }))),
          }
        : {}),
      getCode: async ({ address }: { address: Address }) =>
        this.delegated.has(getAddress(address))
          ? (`0xef0100${"ab".repeat(20)}` as Hex)
          : this.pools.has(getAddress(address)) || this.contracts.has(getAddress(address)) || this.controlled.has(getAddress(address)) || this.bankrSuite.has(getAddress(address))
            ? ("0x60" as Hex)
            : undefined,
      getLogs: async ({ address, fromBlock, toBlock }: { address: Address; fromBlock: bigint; toBlock: bigint }) =>
        (this.histories.get(getAddress(address)) ?? [])
          .filter((t) => t.blockNumber >= fromBlock && t.blockNumber <= toBlock)
          .map((t) => ({ blockNumber: t.blockNumber, logIndex: t.logIndex, args: { from: t.from, to: t.to, value: t.value } })),
      getBlockNumber: async () => this.head,
      getChainId: async () => 8453,
      getBlock: async ({ blockNumber, blockTag }: { blockNumber?: bigint; blockTag?: string } = {}) => {
        // The newest final block trails the head; the newest safe one a little less.
        const number = blockNumber ?? (blockTag === "finalized" ? this.finalized : blockTag === "safe" ? (this.noSafe ? undefined : this.head - 10n) : this.head);
        if (number === undefined) throw new Error(`this node does not know the ${blockTag} block`);
        return { number, timestamp: 900n + number };
      },
    } as unknown as PublicClient;
  }
}
