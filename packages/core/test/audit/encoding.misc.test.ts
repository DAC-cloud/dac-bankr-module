// AUDIT: small disagreements between what the encoders accept and what the contracts accept,
// and the builder-code suffix on every kind of calldata the library prepares.
import { describe, expect, it } from "vitest";
import {
  decodeAbiParameters,
  decodeFunctionData,
  encodeAbiParameters,
  erc20Abi,
  getAddress,
  type Address,
  type Hex,
} from "viem";
import {
  DAC_CLOUD_BUILDER_CODE,
  PROPOSAL,
  claimTransaction,
  dealAbi,
  decodeEpochProposal,
  encodeClaim,
  encodeCreateProposal,
  encodeIndexPerformanceConfig,
  payableBatches,
  proposals,
  readBuilderCodes,
  rewardsAbi,
  withBuilderCodes,
  type AccountEntry,
  type EpochFile,
} from "../../src/index.ts";

const USDC = getAddress("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913");
const ALICE = getAddress("0x00000000000000000000000000000000000a11ce");
const REWARDS = getAddress("0x00000000000000000000000000000000000feed5");

describe("AUDIT evaluator terms the encoders accept and the contracts refuse", () => {
  const performance = { hurdle: 11n * 10n ** 17n, target: 16n * 10n ** 17n, curve: [0n, 10n ** 18n], rewardShare: 10n ** 18n, closeAfter: 0n };

  it("fixed: a curve coefficient beyond 1e24 is refused, as the contract refuses it (IndexPerformanceEvaluator: MAX_COEFFICIENT)", () => {
    expect(() => encodeIndexPerformanceConfig({ ...performance, curve: [0n, 10n ** 24n + 1n] })).toThrow(/at most a million/);
    expect(() => encodeIndexPerformanceConfig({ ...performance, curve: [-(10n ** 24n) - 1n, 10n ** 18n] })).toThrow(/at most a million/);
    expect(() => encodeIndexPerformanceConfig({ ...performance, curve: [-(10n ** 24n), 10n ** 24n] })).not.toThrow();
  });

  // The time unlock's terms were among these. Its encoder now refuses what the
  // contract refuses: see "refuses a time unlock the contract would refuse" in
  // test/deals.test.ts.

  it("a hurdle below the start: rewards for an index that FELL (both sides accept it; say so in the tooling)", () => {
    // 0.5e18 = unlocking begins when the index stands at half of where it started; everything is unlocked at 0.6.
    expect(() => encodeIndexPerformanceConfig({ ...performance, hurdle: 5n * 10n ** 17n, target: 6n * 10n ** 17n })).not.toThrow();
  });
});

describe("AUDIT decodeEpochProposal", () => {
  const encode = (tokens: Address[], totals: bigint[]): Hex =>
    encodeAbiParameters(
      [{ type: "bytes32" }, { type: "uint64" }, { type: "uint64" }, { type: "address[]" }, { type: "uint256[]" }, { type: "string" }],
      [`0x${"11".repeat(32)}`, 100n, 199n, tokens, totals, ""],
    );

  it("fixed: a proposal whose tokens and totals do not pair up is refused, as the contract refuses it", () => {
    expect(() => decodeEpochProposal(encode([USDC], [1n, 999_999n]))).toThrow(/1 tokens and 2 totals/);
    expect(() => decodeEpochProposal(encode([USDC, ALICE], [1n]))).toThrow(/2 tokens and 1 totals/);
    expect(decodeEpochProposal(encode([USDC, ALICE], [1n, 2n])).totals).toEqual([
      { token: USDC, total: 1n },
      { token: ALICE, total: 2n },
    ]);
  });

  it("is the inverse of proposals.publishEpoch for a real file", () => {
    const file = {
      root: `0x${"22".repeat(32)}`, fromBlock: "100", toBlock: "199", uri: "https://example.org/x",
      totals: [{ token: USDC, total: "5" }, { token: ALICE, total: (2n ** 256n - 1n).toString() }],
    } as unknown as EpochFile;
    const proposal = proposals.publishEpoch(file);
    expect(proposal.typ).toBe(PROPOSAL.PUBLISH_EPOCH);
    expect(decodeEpochProposal(proposal.data)).toEqual({
      root: file.root, fromBlock: 100n, toBlock: 199n, uri: file.uri,
      totals: [{ token: USDC, total: 5n }, { token: ALICE, total: 2n ** 256n - 1n }],
    });
  });
});

describe("AUDIT the builder-code suffix leaves every kind of prepared calldata decodable", () => {
  const SUFFIX_BYTES = 29; // 11 ASCII bytes of the code, its length, the schema id, the 16-byte marker

  it("a claim with long proofs, a proposal with dynamic data, an approve", () => {
    const proof = Array.from({ length: 18 }, (_, n) => `0x${(n + 1).toString(16).padStart(2, "0").repeat(32)}` as Hex);
    const claims = Array.from({ length: 100 }, (_, n) => ({ epochId: BigInt(n + 1), account: ALICE, token: USDC, amount: 2n ** 255n + BigInt(n), proof }));
    const plain = encodeClaim(claims);
    const tagged = withBuilderCodes(plain);
    expect((tagged.length - plain.length) / 2).toBe(SUFFIX_BYTES);
    expect(tagged.startsWith(plain)).toBe(true);
    expect(decodeFunctionData({ abi: rewardsAbi, data: tagged }).args).toEqual(decodeFunctionData({ abi: rewardsAbi, data: plain }).args);
    expect(readBuilderCodes(tagged)).toEqual([DAC_CLOUD_BUILDER_CODE]);
    // A hundred claims with proofs for a tree of 200,000 leaves: under the 128 kB a transaction may weigh.
    expect(tagged.length / 2).toBeLessThan(128 * 1024);
    console.log(`  100 claims with 18-deep proofs: ${tagged.length / 2 - 1} bytes of calldata`);

    const file = { root: `0x${"33".repeat(32)}`, fromBlock: "1", toBlock: "2", uri: "u".repeat(2_048), totals: [{ token: USDC, total: "1" }] } as unknown as EpochFile;
    const create = encodeCreateProposal(proposals.publishEpoch(file));
    const createTagged = withBuilderCodes(create);
    expect(decodeFunctionData({ abi: dealAbi, data: createTagged }).args).toEqual(decodeFunctionData({ abi: dealAbi, data: create }).args);

    const approve = "0x095ea7b3000000000000000000000000000000000000000000000000000000000000f00d00000000000000000000000000000000000000000000000000000000000003e8" as Hex;
    expect(decodeFunctionData({ abi: erc20Abi, data: withBuilderCodes(approve) }).args).toEqual([getAddress("0x000000000000000000000000000000000000f00d"), 1_000n]);
  });

  it("the suffix is not part of what a proposal carries: `data` of a proposal is the same with and without it", () => {
    const params = proposals.fundRewards(USDC, 5n);
    const decoded = decodeFunctionData({ abi: dealAbi, data: withBuilderCodes(encodeCreateProposal(params)) });
    expect(decoded.args![0]).toMatchObject({ typ: PROPOSAL.FUND_REWARDS, target: USDC, data: "0x" });
    expect(decodeAbiParameters([{ type: "uint256" }], (decoded.args![0] as { i: Hex }).i)[0]).toBe(5n);
  });
});

describe("AUDIT claim batching", () => {
  const entry = (epochId: bigint, over: Partial<AccountEntry> = {}): AccountEntry => ({
    root: `0x${"ab".repeat(32)}`, epochId, status: "claimable", claimableAt: 0, token: USDC, amount: 5n, proof: [], claimed: false, ...over,
  });

  it("splits by the size it is given, and refuses a size of zero or less (fixed: it never returned)", async () => {
    for (const size of [0, -1, 1.5, Number.NaN]) {
      expect(() => claimTransaction(REWARDS, 8453, ALICE, [entry(1n)], { perTransaction: size })).toThrow(/at least one claim/);
      await expect(payableBatches([], async () => null, size)).rejects.toThrow(/at least one claim/);
    }
    for (const size of [1, 7, 100, 1_000]) {
      const { transactions } = claimTransaction(REWARDS, 8453, ALICE, Array.from({ length: 250 }, (_, n) => entry(BigInt(n + 1))), { perTransaction: size });
      expect(transactions.reduce((sum, t) => sum + t.claims, 0)).toBe(250);
      expect(Math.max(...transactions.map((t) => t.claims))).toBeLessThanOrEqual(size);
    }
  });

  it("payableBatches keeps every payable claim exactly once, in order, whatever fails", async () => {
    const claims = Array.from({ length: 23 }, (_, n) => ({ epochId: BigInt(n + 1), account: ALICE, token: USDC, amount: 1n, proof: [] as Hex[] }));
    for (const bad of [new Set<bigint>(), new Set([1n]), new Set([5n, 6n, 7n]), new Set(claims.map((c) => c.epochId))]) {
      const { batches, leftOut } = await payableBatches(claims, async (batch) => (batch.some((c) => bad.has(c.epochId)) ? "refused" : null), 5);
      expect(batches.flat().map((c) => c.epochId)).toEqual(claims.filter((c) => !bad.has(c.epochId)).map((c) => c.epochId));
      expect(leftOut.map((l) => l.claim.epochId)).toEqual([...bad]);
      expect(batches.every((b) => b.length > 0 && b.length <= 5)).toBe(true);
    }
  });
});
