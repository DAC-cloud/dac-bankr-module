// What a voter is shown before signing a vote: a proposal of the module in words, from all of what
// it carries. The audit of 2026-12 found `proposal vote` printing four bytes for a type and the first
// hundred bytes of the data: a rebalance's weights, and an epoch's tokens, totals and link, were not
// on the screen of whoever voted for them.
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { getAddress, toFunctionSelector } from "viem";
import { describeProposal, KERNEL_PROPOSAL, PROPOSAL, proposals, type EpochFile } from "../../src/index.ts";

const A = getAddress("0x00000000000000000000000000000000000a11ce");
const B = getAddress("0x0000000000000000000000000000000000000b0b");

describe("AUDIT a proposal in words", () => {
  it("every type of the module's is described from what it carries", () => {
    const words = (p: ReturnType<typeof proposals.cancelPlan>) => describeProposal(p)!.join("\n");
    expect(
      words(
        proposals.rebalance([
          { token: A, weightBps: 6_000 },
          { token: B, weightBps: 4_000 },
        ]),
      ),
    ).toBe(`sets the index's target basket:\n  60%  ${A}\n  40%  ${B}`);
    expect(words(proposals.cancelPlan())).toMatch(/cancels the index's running rebalance plan/);
    expect(words(proposals.setMode({ mode: 2, rule: 2, driftBps: 500 }))).toBe("sets the index's rebalancing to automatic, on drift of 5%");
    expect(words(proposals.setMode({ mode: 2, rule: 1, driftBps: 0 }))).toBe("sets the index's rebalancing to automatic, monthly");
    expect(words(proposals.setMode({ mode: 0, rule: 0, driftBps: 0 }))).toBe("sets the index's rebalancing to off");
    expect(words(proposals.setFeeRecipient(A))).toMatch(new RegExp(`makes ${A} the recipient of the index's creator fees, for good`));
    expect(words(proposals.transferRebalancer(A))).toMatch(new RegExp(`offers the index's rebalancer role to ${A}`));
    expect(words(proposals.transferProxy(A))).toMatch(new RegExp(`hands the fee proxy to ${A}`));
    expect(words(proposals.setHolderFeeShare(2_500))).toBe("sets the holders' share of claimed fees to 25%");
    expect(words(proposals.cancelEpoch(7n))).toMatch(/withdraws reward epoch 7/);
    expect(words(proposals.fundRewards(B, 123n))).toMatch(new RegExp(`moves 123 \\(raw\\) of ${B}`));
    expect(words(proposals.invest(5_000_000n))).toMatch(/puts 5000000 \(raw; USDC has six decimals\)/);

    const file = { root: `0x${"11".repeat(32)}`, fromBlock: "100", toBlock: "199", totals: [{ token: B, total: "42" }], uri: "https://example.org/{root}" } as unknown as EpochFile;
    const epoch = words(proposals.publishEpoch(file));
    expect(epoch).toMatch(/publishes a reward epoch for blocks 100\.\.199, root 0x1111/);
    expect(epoch).toMatch(new RegExp(`sets aside 42 \\(raw\\) of ${B}`));
    expect(epoch).toMatch(/said to be at "https:\/\/example\.org\/\{root\}"/);
  });

  it("a type that is not the module's is left to its name, and data that does not read is said to be unreadable", () => {
    expect(describeProposal({ typ: KERNEL_PROPOSAL.REQUEST_TRANCHE, target: A, i: `0x${"00".repeat(32)}`, data: "0x" })).toBeUndefined();
    expect(describeProposal({ ...proposals.rebalance([{ token: A, weightBps: 10_000 }]), data: "0x1234" })).toEqual([
      "its data does not read as a proposal of this type carries it: it could not be executed",
    ]);
    expect(describeProposal({ ...proposals.setMode({ mode: 1, rule: 0, driftBps: 0 }), data: "0x" })![0]).toMatch(/does not read/);
  });

  it("the kernel's own proposal types are named as the kernel names them", (ctx) => {
    const source = fileURLToPath(new URL("../../../../lib/dac-cloud-contracts/src/kernel/governance/AbstractDealManagementProposals.sol", import.meta.url));
    if (!existsSync(source)) return ctx.skip();
    const text = readFileSync(source, "utf8");
    // `bytes4 public constant NAME = IAbstractDealManagementProposals.function.selector;`
    const inKernel = [...text.matchAll(/bytes4 public constant (\w+)\s*=\s*IAbstractDealManagementProposals\.(\w+)\.selector/g)].map((m) => [m[1]!, toFunctionSelector(`${m[2]}()`)]);
    expect(inKernel.length).toBeGreaterThan(0);
    expect(Object.entries(KERNEL_PROPOSAL).sort()).toEqual(inKernel.sort());
    // And none of them is a type of the module's.
    expect(Object.values(KERNEL_PROPOSAL).filter((selector) => (Object.values(PROPOSAL) as string[]).includes(selector))).toEqual([]);
  });
});
