// A tranche's price curve as the tooling works it out, held to the numbers of Bankr's rebalancer
// (AuctionMath.multiplierE18 of its verified source), and the names it gives a plan's refusals.
import { describe, expect, it } from "vitest";
import { encodeErrorResult, toFunctionSelector } from "viem";
import { auctionRefusal, bankrAuctionErrorsAbi, curveBps, curveReaches, explainRevert, knownErrorsAbi, settled } from "../src/index.ts";

// A tranche in the stocks' session: half an hour, 100 bps over at the start, a knee of 62 and a floor of 112.
const live = { startAt: 1_000_000, endAt: 1_001_800, premiumBps: 100, kneeBps: 62, floorBps: 112 };

describe("a tranche's ask against its start reference", () => {
  it("starts at the premium, meets the reference at 15% of its time, the knee at 75% and the floor at 90%", () => {
    expect(curveBps(live, 1_000_000)).toBe(100);
    expect(curveBps(live, 1_000_135)).toBeCloseTo(50, 5); // half of the premium phase
    expect(curveBps(live, 1_000_270)).toBeCloseTo(0, 9);
    expect(curveBps(live, 1_000_810)).toBeCloseTo(-31, 5); // halfway to the knee
    expect(curveBps(live, 1_001_350)).toBe(-62);
    expect(curveBps(live, 1_001_485)).toBeCloseTo(-87, 5); // halfway from the knee to the floor
    expect(curveBps(live, 1_001_620)).toBe(-112);
    expect(curveBps(live, 1_001_799)).toBe(-112);
  });

  it("stands at the premium before the start and at the floor after the end", () => {
    expect(curveBps(live, 999_000)).toBe(100);
    expect(curveBps(live, 2_000_000)).toBe(-112);
  });

  it("never says the ask is lower than the rebalancer has it: elapsed time is floored to a bps of the duration", () => {
    // One second is 5.55 bps of half an hour: the rebalancer counts 5.
    expect(curveBps(live, 1_000_001)).toBeCloseTo(100 - (100 * 5) / 1_500, 9);
  });

  it("says when the ask reaches a discount, and that it never reaches one under its floor", () => {
    expect(curveReaches(live, 0)).toBe(1_000_270);
    expect(curveReaches(live, 62)).toBe(1_001_350);
    expect(curveReaches(live, 112)).toBe(1_001_620);
    expect(curveReaches(live, 113)).toBeUndefined();
    // What it names is a moment at which the ask is there.
    for (const bps of [1, 10, 37, 61, 63, 100, 111]) {
      const at = curveReaches(live, bps)!;
      expect(curveBps(live, at), `${bps} bps`).toBeLessThanOrEqual(-bps + 1e-9);
      expect(curveBps(live, at - 2), `${bps} bps, two seconds before`).toBeGreaterThan(-bps);
    }
  });

  it("takes the terms as the chain gives them", () => {
    const fromChain = { startAt: 1_000_000n, endAt: 1_001_800n, premiumBps: 100, kneeBps: 62, floorBps: 112 };
    expect(curveBps(fromChain, 1_001_350)).toBe(-62);
    expect(curveReaches(fromChain, 62)).toBe(1_001_350);
  });
});

describe("a holding that counts as settled", () => {
  it("is within a tenth of its target, or 25 bps for a small one", () => {
    expect(settled(916, 833)).toBe(true);
    expect(settled(917, 833)).toBe(false);
    expect(settled(750, 833)).toBe(true);
    expect(settled(749, 833)).toBe(false);
    expect(settled(125, 100)).toBe(true);
    expect(settled(126, 100)).toBe(false);
  });

  it("is sold down to nothing, if it is an exit", () => {
    expect(settled(3.9, 0)).toBe(true);
    expect(settled(4, 0)).toBe(false);
  });
});

describe("naming what Bankr's rebalancer refuses a plan's step with", () => {
  it("names the refusal, its arguments, and what to do about it", () => {
    const data = encodeErrorResult({ abi: bankrAuctionErrorsAbi, errorName: "NoReferenceHistory", args: ["0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842"] });
    expect(explainRevert({ data })).toMatch(/^NoReferenceHistory\(0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842\): .*plan poke/);
    expect(explainRevert({ data: toFunctionSelector("PlanInProgress()") })).toMatch(/^PlanInProgress\(\): .*tolerance/);
    expect(explainRevert({ data: toFunctionSelector("NotIndexRebalancer()") })).toBe("NotIndexRebalancer()");
  });

  it("names a refusal a view reports as four bytes, arguments or not", () => {
    expect(auctionRefusal("0x00000000")).toBe("none");
    expect(auctionRefusal(toFunctionSelector("NoReferenceHistory(address)"))).toMatch(/^NoReferenceHistory: .*plan poke/);
    expect(auctionRefusal(toFunctionSelector("NoEligiblePair()"))).toMatch(/^NoEligiblePair\(\): /);
    expect(auctionRefusal("0xdeadbeef")).toBe("0xdeadbeef");
  });

  it("names the filler's own refusals, and the auction's behind one", () => {
    const short = encodeErrorResult({ abi: knownErrorsAbi, errorName: "RouteShort", args: [600n, 610n] });
    expect(explainRevert({ data: short })).toMatch(/^RouteShort\(600, 610\): .*fallen far enough/);
    const nothing = encodeErrorResult({ abi: knownErrorsAbi, errorName: "NothingToFill", args: [toFunctionSelector("TrancheOver()")] });
    expect(explainRevert({ data: nothing })).toMatch(/^NothingToFill\(0x[0-9a-f]{8}\): TrancheOver\(\): .*next one/);
  });

  it("shares no selector with the module's own errors, so neither list can speak for the other", () => {
    const selector = (e: { name: string; inputs: readonly { type: string }[] }) => toFunctionSelector(`${e.name}(${e.inputs.map((i) => i.type).join(",")})`);
    const ours = new Set<string>(knownErrorsAbi.map(selector));
    expect(bankrAuctionErrorsAbi.map(selector).filter((s) => ours.has(s))).toEqual([]);
  });
});
