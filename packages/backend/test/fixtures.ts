import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { buildTree, type EpochFile, type OnChainEpoch } from "@dac-cloud/bankr-index-core";

export const CHAIN_ID = 8453;
export const REWARDS = "0x2222222222222222222222222222222222222222" as Address;
export const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" as Address;
export const MAIN = "0x1111111111111111111111111111111111111111" as Address;
export const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
export const BOB = getAddress("0x0000000000000000000000000000000000000b0b");
export const INDEX = getAddress("0x3333333333333333333333333333333333333333");
export const DEAL = getAddress("0x000000000000000000000000000000000000dea1");
export const CELL = getAddress("0x000000000000000000000000000000000000ce11");
export const STAKE_TOKEN = getAddress("0x00000000000000000000000000000000005744e0");

export function epochFile(fromBlock: number, toBlock: number, amounts: { account: Address; token: Address; amount: bigint }[]): EpochFile {
  const totals = new Map<Address, bigint>();
  for (const a of amounts) totals.set(a.token, (totals.get(a.token) ?? 0n) + a.amount);
  return {
    version: 1,
    chainId: CHAIN_ID,
    rewards: REWARDS,
    index: INDEX,
    fromBlock: String(fromBlock),
    toBlock: String(toBlock),
    windowStart: fromBlock * 2,
    windowEnd: (toBlock + 1) * 2,
    excluded: [],
    totals: [...totals].map(([token, total]) => ({ token, total: total.toString() })),
    holders: new Set(amounts.map((a) => a.account)).size,
    totalWeight: "1",
    root: buildTree(amounts).root as Hex,
    allocations: amounts.map((a) => ({ account: a.account, token: a.token, amount: a.amount.toString() })),
    uri: "",
  };
}

/** Stands in for the chain: the epochs a rewards contract has, and what was claimed. */
export class FakeChain {
  epochs: OnChainEpoch[] = [];
  totals = new Map<string, bigint>();
  claimed = new Set<string>();
  /** How many times the chain was read. */
  reads = 0;
  /** When set, every read fails: the RPC is down. */
  down = false;
  /** Who has how much stake in the deal behind the rewards contract. */
  stake = new Map<Address, bigint>();
  /** The block the contract was made in: where its first epoch starts. */
  firstBlock = 100n;
  /** How many times an account was asked whether a signature is its own (a contract account's check). */
  asked = 0;

  /** Where the next epoch starts: after the last one that stands, as the contract has it. */
  get nextFromBlock(): bigint {
    const standing = this.epochs.filter((e) => !e.cancelled).at(-1);
    return standing ? standing.toBlock + 1n : this.firstBlock;
  }

  /** Records `file` as published. `over` changes what the contract recorded for it. */
  publish(file: EpochFile, claimableAt: number, over: Partial<OnChainEpoch> = {}): bigint {
    const epochId = BigInt(this.epochs.length + 1);
    this.epochs.push({
      epochId,
      root: file.root,
      fromBlock: BigInt(file.fromBlock),
      toBlock: BigInt(file.toBlock),
      claimableAt,
      cancelled: false,
      tokens: file.totals.map((t) => t.token),
      ...over,
    });
    for (const t of file.totals) this.totals.set(`${epochId}:${t.token.toLowerCase()}`, BigInt(t.total));
    return epochId;
  }

  markClaimed(epochId: bigint, account: Address, token: Address) {
    this.claimed.add(`${epochId}:${account.toLowerCase()}:${token.toLowerCase()}`);
  }

  client(): PublicClient {
    const readContract = async ({ functionName, args }: { functionName: string; args?: readonly unknown[] }) => {
      this.reads++;
      if (this.down) throw new Error("socket hang up at https://rpc.example/v2/SECRET-KEY");
      if (functionName === "epochCount") return BigInt(this.epochs.length);
      // The contract's token, and the way from it to the deal's stake.
      if (functionName === "index") return INDEX;
      if (functionName === "nextFromBlock") return this.nextFromBlock;
      if (functionName === "deal") return DEAL;
      if (functionName === "getCell") return CELL;
      if (functionName === "stakeToken") return STAKE_TOKEN;
      if (functionName === "balanceOf") return this.stake.get(getAddress(args![0] as Address)) ?? 0n;
      if (functionName === "epoch") {
        const e = this.epochs[Number(args![0] as bigint) - 1]!;
        return { ...e, claimableAt: BigInt(e.claimableAt) };
      }
      if (functionName === "epochTotal") {
        const [epochId, token] = args as [bigint, Address];
        return this.totals.get(`${epochId}:${token.toLowerCase()}`) ?? 0n;
      }
      if (functionName === "claimed") {
        const [epochId, account, token] = args as [bigint, Address, Address];
        return this.claimed.has(`${epochId}:${account.toLowerCase()}:${token.toLowerCase()}`);
      }
      throw new Error(`unexpected read ${functionName}`);
    };
    return {
      readContract,
      getChainId: async () => CHAIN_ID,
      // Two seconds a block, as the files above have it.
      getBlock: async ({ blockNumber }: { blockNumber: bigint }) => {
        this.reads++;
        if (this.down) throw new Error("socket hang up at https://rpc.example/v2/SECRET-KEY");
        return { number: blockNumber, timestamp: blockNumber * 2n };
      },
      // No contract accounts here: a signature that is not an ordinary one is nobody's.
      verifyTypedData: async () => {
        this.asked++;
        return false;
      },
    } as unknown as PublicClient;
  }
}
