import { describe, expect, it } from "vitest";
import { encodeErrorResult, toFunctionSelector } from "viem";
import { explainRevert, knownErrorsAbi } from "../src/index.ts";

describe("naming a contract's refusal", () => {
  it("names a module error with its arguments, wherever the client library buried the data", () => {
    const data = encodeErrorResult({ abi: knownErrorsAbi, errorName: "ExecutionDelayNotPassed", args: [1_794_862_233n] });
    // viem wraps the node's answer several errors deep.
    const thrown = { message: "execution reverted", cause: { cause: { data: { data } } } };
    expect(explainRevert(thrown)).toMatch(/^ExecutionDelayNotPassed\(1794862233\): .*veto/);
    expect(explainRevert({ data })).toMatch(/^ExecutionDelayNotPassed/);
  });

  it("names the kernel's errors a user meets, and says what to do", () => {
    const of = (name: string) => explainRevert({ data: toFunctionSelector(`${name}()`) });
    expect(of("VotingNotStarted")).toMatch(/second after/);
    expect(of("InsufficientGas")).toMatch(/estimate/);
    expect(of("VetoRequired")).toMatch(/vetoEnabled/);
    // One without advice is still named.
    expect(of("ProposalAlreadyExecuted")).toBe("ProposalAlreadyExecuted()");
  });

  it("says nothing about what it does not know", () => {
    expect(explainRevert(new Error("network down"))).toBeUndefined();
    expect(explainRevert({ data: "0xdeadbeef" })).toBeUndefined();
    expect(explainRevert(undefined)).toBeUndefined();
  });

  it("knows the errors by which the contracts refuse a deal's terms", () => {
    const names = knownErrorsAbi.map((e) => e.name);
    for (const name of ["VetoRequired", "InvalidExecutionDelay", "ExecutionWindowTooShort", "ProxyNotAttached", "NotTheRebalancer", "ConfigMismatchParams"]) {
      expect(names, name).toContain(name);
    }
  });
});
