// AUDIT helper: the repository's fake chain (test/fake.ts) with Base's real clock.
// test/fake.ts gives every block its own second; Base carries FIVE blocks per second
// (measured on mainnet: blocks 60154441..60154500 span 12 s). Nothing in test/fake.ts is changed:
// this wraps it.
import { getAddress, type Address, type PublicClient } from "viem";
import type { EpochFile } from "../../src/index.ts";
import { FakeChain } from "../fake.ts";

/** Timestamp of a block when five blocks share a second: blocks 100..104 carry second 920. */
export const ts5 = (block: bigint | number): number => 900 + Math.floor(Number(block) / 5);

export class Chain5 extends FakeChain {
  override move(token: Address, block: number, from: Address, to: Address, value: bigint): this {
    super.move(token, block, from, to, value);
    this.histories.get(getAddress(token))!.at(-1)!.timestamp = ts5(block);
    return this;
  }

  override client(): PublicClient {
    const inner = super.client() as unknown as { getBlock: (a?: unknown) => Promise<{ number: bigint; timestamp: bigint }> };
    const getBlock = inner.getBlock;
    inner.getBlock = async (args?: unknown) => {
      const block = await getBlock(args);
      return { ...block, timestamp: BigInt(ts5(block.number)) };
    };
    return inner as unknown as PublicClient;
  }
}

/** Records `file` as published on a fake chain, as test/epoch.test.ts does. */
export function publish(chain: FakeChain, file: EpochFile, over: Partial<FakeChain["epochs"][number]> = {}): void {
  chain.epochs.push({
    root: file.root,
    fromBlock: BigInt(file.fromBlock),
    toBlock: BigInt(file.toBlock),
    claimableAt: 1_000n,
    cancelled: false,
    tokens: file.totals.map((t) => t.token),
    totals: file.totals.map((t) => BigInt(t.total)),
    ...over,
  });
  chain.nextFromBlock = BigInt(file.toBlock) + 1n;
}
