import { getAddress, type Address, type Hex, type PublicClient } from "viem";
import { buildTree, type EpochFile, type OnChainEpoch } from "@dac-cloud/bankr-index-core";

export const CHAIN_ID = 8453;
export const REWARDS = "0x2222222222222222222222222222222222222222" as Address;
export const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" as Address;
export const MAIN = "0x1111111111111111111111111111111111111111" as Address;
export const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
export const BOB = getAddress("0x0000000000000000000000000000000000000b0b");

export function epochFile(fromBlock: number, toBlock: number, amounts: { account: Address; token: Address; amount: bigint }[]): EpochFile {
  const totals = new Map<Address, bigint>();
  for (const a of amounts) totals.set(a.token, (totals.get(a.token) ?? 0n) + a.amount);
  return {
    version: 1,
    chainId: CHAIN_ID,
    rewards: REWARDS,
    index: "0x3333333333333333333333333333333333333333",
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
    return { readContract, getChainId: async () => CHAIN_ID } as unknown as PublicClient;
  }
}
