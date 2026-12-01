import { describe, expect, it } from "vitest";
import { zeroAddress, type Address } from "viem";
import {
  CURVES,
  DEAL_KIND,
  EVALUATOR_KIND,
  dealFile,
  encodeAttachConfig,
  encodeCreateConfig,
  encodeIndexPerformanceConfig,
  encodeTimeUnlockConfig,
  encodeTokenDealConfig,
  encodeTokenV4DealConfig,
  proposals,
  rawProposalFile,
  type AttachConfig,
  type CreateConfig,
  type IndexPerformanceConfig,
  type TimeUnlockConfig,
  type TokenDealConfig,
  type TokenV4DealConfig,
} from "../src/index.ts";
import { fixture } from "./fixture.ts";

const address = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;

// Every field its own value, so that two fields swapped cannot pass.
const token: TokenDealConfig = {
  token: address(0xa1),
  proxy: address(0xa2),
  index: address(0xa3),
  feeShare: 950_000_000_000_000_000n,
  vestingRecipient: address(0xa4),
  vestingLocked: 15_000_000_000n * 10n ** 18n,
  holderFeeShareBps: 2_000,
  claimDelay: 3_600n,
  governance: { executionDelay: 21_600n, lockRoles: false },
};

const tokenV4: TokenV4DealConfig = {
  token: address(0xc1),
  proxy: address(0xc2),
  quote: address(0xc3),
  feeShare: 583_300_000_000_000_000n,
  vestingRecipient: address(0xc4),
  vestingLocked: 14_000_000_000n * 10n ** 18n,
  holderFeeShareBps: 1_500,
  claimDelay: 7_200n,
  governance: { executionDelay: 43_200n, lockRoles: true },
};

const attach: AttachConfig = {
  vault: address(0xb1),
  currentRebalancer: address(0xb2),
  requireFeeRecipient: true,
  expectedFeeBps: 50,
  expectedCreatorShareBps: 6_000,
  expectedComponents: [address(0xc1), address(0xc2), address(0xc3)],
  rewards: { holderFeeShareBps: 2_500, investToleranceBps: 300, claimDelay: 86_400n },
  governance: { executionDelay: 0n, lockRoles: true },
};

const create: CreateConfig = {
  name: "DAC Stocks Index",
  symbol: "DACX",
  components: [address(0xd1), address(0xd2)],
  weightsBps: [6_000, 4_000],
  feeBps: 50,
  holderShareBps: 0,
  deadMintAmount: 1_000_000n,
  creatorBuyAmount: 150_000_000n,
  creatorBuyMinShares: 148n * 10n ** 18n,
  salt: `0x${"5a".repeat(32)}`,
  sponsor: address(0xd3),
  rewards: { holderFeeShareBps: 1_000, investToleranceBps: 150, claimDelay: 7_200n },
  governance: { executionDelay: 43_200n, lockRoles: false },
};

// Milestones: 30% after 90 days, 60% after 180, 90% after a year; nothing before the first month is out;
// the deal closed after 400 days.
const unlock: TimeUnlockConfig = {
  start: 1_800_000_000n,
  cliff: 2_592_000n,
  schedule: [
    { elapsed: 7_776_000n, share: 300_000_000_000_000_000n },
    { elapsed: 15_552_000n, share: 600_000_000_000_000_000n },
    { elapsed: 31_536_000n, share: 900_000_000_000_000_000n },
  ],
  linear: false,
  closeAfter: 34_560_000n,
};

// Rewards from 10% up to 60% up, mostly near the target, with a little at the hurdle and a dip a curve may have.
const performance: IndexPerformanceConfig = {
  hurdle: 1_100_000_000_000_000_000n,
  target: 1_600_000_000_000_000_000n,
  curve: [50_000_000_000_000_000n, -150_000_000_000_000_000n, 1_100_000_000_000_000_000n],
  rewardShare: 800_000_000_000_000_000n,
  closeAfter: 15_552_000n,
};

const strings = (value: unknown): unknown =>
  typeof value === "bigint"
    ? value.toString()
    : Array.isArray(value)
      ? value.map(strings)
      : value && typeof value === "object"
        ? Object.fromEntries(Object.entries(value).map(([k, v]) => [k, strings(v)]))
        : value;

describe("deal terms for the DAC core CLI", () => {
  it("keeps the fixture the Forge test decodes into the contracts' own structs", () => {
    fixture("deals.json", {
      kinds: DEAL_KIND,
      evaluators: EVALUATOR_KIND,
      token: { config: strings(token), encoded: encodeTokenDealConfig(token) },
      tokenV4: { config: strings(tokenV4), encoded: encodeTokenV4DealConfig(tokenV4) },
      attach: { config: strings(attach), encoded: encodeAttachConfig(attach) },
      create: { config: strings(create), encoded: encodeCreateConfig(create) },
      unlock: { config: strings(unlock), encoded: encodeTimeUnlockConfig(unlock) },
      performance: { config: strings(performance), encoded: encodeIndexPerformanceConfig(performance) },
    });
  });

  it("names the curves by what they pay halfway to the target", () => {
    const at = (curve: readonly bigint[], x: bigint) => curve.reduceRight((y, c) => (y * x) / 10n ** 18n + c, 0n);
    const half = 5n * 10n ** 17n;
    expect(at(CURVES.linear, half)).toBe(half);
    expect(at(CURVES.square, half)).toBe(half / 2n);
    expect(at(CURVES.cube, half)).toBe(half / 4n);
    for (const curve of Object.values(CURVES)) {
      expect(at(curve, 0n)).toBe(0n);
      expect(at(curve, 10n ** 18n)).toBe(10n ** 18n);
    }
  });

  it("refuses evaluator terms the contract would refuse", () => {
    expect(() => encodeIndexPerformanceConfig({ ...performance, target: performance.hurdle })).toThrow(/above the hurdle/);
    expect(() => encodeIndexPerformanceConfig({ ...performance, hurdle: 0n })).toThrow(/above zero/);
    expect(() => encodeIndexPerformanceConfig({ ...performance, curve: [] })).toThrow(/coefficients/);
    expect(() => encodeIndexPerformanceConfig({ ...performance, curve: Array(9).fill(1n) })).toThrow(/coefficients/);
    expect(() => encodeIndexPerformanceConfig({ ...performance, rewardShare: 10n ** 18n + 1n })).toThrow(/at most all/);
  });

  it("refuses a time unlock the contract would refuse", () => {
    const point = (elapsed: bigint, share: bigint) => ({ elapsed, share });
    const one = 10n ** 18n;
    expect(() => encodeTimeUnlockConfig({ ...unlock, schedule: [], closeAfter: 0n })).toThrow(/has to close the deal/);
    expect(() => encodeTimeUnlockConfig({ ...unlock, schedule: [point(10n, 1n), point(10n, 2n)], cliff: 0n })).toThrow(/later than the one before/);
    expect(() => encodeTimeUnlockConfig({ ...unlock, schedule: [point(10n, 2n), point(20n, 1n)], cliff: 0n })).toThrow(/never falls/);
    expect(() => encodeTimeUnlockConfig({ ...unlock, schedule: [point(0n, one)], cliff: 0n, closeAfter: 0n })).toThrow(/no schedule/);
    expect(() => encodeTimeUnlockConfig({ ...unlock, schedule: [point(10n, one + 1n)], cliff: 0n })).toThrow(/at most all/);
    expect(() => encodeTimeUnlockConfig({ ...unlock, cliff: 31_536_001n })).toThrow(/cliff/);
    expect(() => encodeTimeUnlockConfig({ ...unlock, closeAfter: 31_535_999n })).toThrow(/before the schedule has run/);
    expect(() =>
      encodeTimeUnlockConfig({ ...unlock, schedule: Array.from({ length: 25 }, (_, i) => point(BigInt(i + 1), BigInt(i))), cliff: 0n }),
    ).toThrow(/at most 24/);

    // What it takes: the plain schedule, a share at the start, and an evaluator that only closes the deal.
    encodeTimeUnlockConfig({ start: 0n, cliff: 0n, schedule: [point(86_400n, one)], linear: true, closeAfter: 0n });
    encodeTimeUnlockConfig({ start: 0n, cliff: 0n, schedule: [point(0n, one / 5n), point(86_400n, one)], linear: true, closeAfter: 86_400n });
    encodeTimeUnlockConfig({ start: 0n, cliff: 0n, schedule: [], linear: false, closeAfter: 86_400n });
  });

  it("refuses an index whose components and weights do not pair up", () => {
    expect(() => encodeCreateConfig({ ...create, weightsBps: [10_000] })).toThrow(/weight/);
  });

  it("writes a deal file the DAC core CLI takes as it is", () => {
    const file = dealFile("token", encodeTokenDealConfig(token), {
      name: "Community token",
      description: "The token's income, run by its holders",
      module: address(0xe1),
      governanceFactory: address(0xe2),
      fundingToken: address(0xe3),
      fundingAmount: 0n,
      rewardsLimit: 1_000_000n * 10n ** 18n,
      dealRewardPoolPercent: 10n ** 17n,
      approveDeadline: 1_800_000_000n,
      evaluationDeadline: 1_805_000_000n,
      dealDeadline: 1_830_000_000n,
      evaluator: { selector: EVALUATOR_KIND.timeUnlock, config: encodeTimeUnlockConfig(unlock), module: address(0xe1) },
    });

    // The fields of the DAC CLI's deal file schema (dac-cloud-sdk, `dac deal create`).
    expect(Object.keys(file).sort()).toEqual(
      [
        "agentsLimit",
        "approveDeadline",
        "dealConfig",
        "dealDeadline",
        "dealKind",
        "dealRewardPoolPercent",
        "description",
        "evaluationDeadline",
        "evaluatorConfig",
        "evaluatorModuleFactory",
        "evaluatorSelector",
        "fundingAmount",
        "fundingToken",
        "governanceFactory",
        "linkHash",
        "minimalStake",
        "moduleFactory",
        "name",
        "rewardsLimit",
        "vetoEnabled",
      ].sort(),
    );
    expect(file.dealKind).toBe(DEAL_KIND.token);
    // That CLI leaves the veto off unless told; the module refuses such a deal unless its roles are locked.
    expect(file.vetoEnabled).toBe(true);
    // A third-party kind goes through as a selector with its terms already encoded.
    expect(file.dealKind).toMatch(/^0x[0-9a-f]{8}$/);
    expect(file.dealConfig).toMatch(/^0x[0-9a-f]+$/);
    expect(file.evaluatorConfig).toMatch(/^0x[0-9a-f]+$/);
    // Numbers as decimal strings: JSON has no integers this large.
    expect(file.rewardsLimit).toBe("1000000000000000000000000");
    expect(file.fundingAmount).toBe("0");
  });

  it("writes a proposal the DAC core CLI takes as a raw one", () => {
    // The type goes on that CLI's command line. The file holds the rest, `i` as 32 bytes of hex.
    expect(rawProposalFile(proposals.cancelEpoch(7n))).toEqual({ target: zeroAddress, i: `0x${"0".repeat(63)}7`, data: "0x" });

    const funding = rawProposalFile(proposals.fundRewards(address(0xf1), 5n));
    expect(funding.target).toBe(address(0xf1));
    expect(funding.i).toMatch(/^0x[0-9a-f]{64}$/);
    expect(funding.data).toMatch(/^0x[0-9a-f]*$/);
  });
});
