import { describe, expect, it } from "vitest";
import { decodeFunctionData, type Address, type Hex } from "viem";
import {
  DAC_CLOUD_BUILDER_CODE,
  builderCodeDataSuffix,
  claimTransaction,
  encodeClaim,
  readBuilderCodes,
  rewardsAbi,
  withBuilderCodes,
  type AccountEntry,
} from "../src/index.ts";

const MARKER = "80218021802180218021802180218021";
// "bc_5gl5e8w2" in ASCII, its length (11), schema 0, the ERC-8021 marker.
const OURS = `0x62635f35676c35653877320b00${MARKER}`;

const REWARDS = "0x00000000000000000000000000000000000000aa" as Address;
const ALICE = "0x00000000000000000000000000000000000000a1" as Address;
const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" as Address;

const entry = (epochId: bigint): AccountEntry =>
  ({
    epochId,
    root: `0x${"11".repeat(32)}`,
    token: USDC,
    amount: 5n,
    proof: [`0x${"22".repeat(32)}`],
    status: "claimable",
    claimed: false,
    claimableAt: 0,
    fromBlock: 1n,
    toBlock: 2n,
  }) as unknown as AccountEntry;

describe("the Base Builder Code", () => {
  it("is DAC.cloud's, encoded as Base's documentation encodes one", () => {
    expect(DAC_CLOUD_BUILDER_CODE).toBe("bc_5gl5e8w2");
    expect(builderCodeDataSuffix()).toBe(OURS);
    // The worked example of docs.base.org/specifications/builder-codes.
    expect(builderCodeDataSuffix(["bc_b7k3p9da"])).toBe(`0x62635f62376b33703964610b00${MARKER}`);
  });

  it("goes at the very end of the calldata, and is read back from there", () => {
    const call = "0xa9059cbb000000000000000000000000000000000000000000000000000000000000dead" as Hex;
    const tagged = withBuilderCodes(call);
    expect(tagged).toBe(`${call}${OURS.slice(2)}`);
    expect(tagged.endsWith(MARKER)).toBe(true);
    expect(readBuilderCodes(tagged)).toEqual([DAC_CLOUD_BUILDER_CODE]);
    expect(readBuilderCodes(call)).toEqual([]);
  });

  it("is not put on twice", () => {
    const call = "0x12345678" as Hex;
    const once = withBuilderCodes(call);
    expect(withBuilderCodes(once)).toBe(once);
    // Other codes at the end are somebody else's: ours still goes on, after them.
    const theirs = withBuilderCodes(call, ["someapp"]);
    expect(readBuilderCodes(withBuilderCodes(theirs))).toEqual([DAC_CLOUD_BUILDER_CODE]);
    expect(withBuilderCodes(theirs).startsWith(theirs)).toBe(true);
  });

  it("can name an app beside DAC.cloud, or nobody", () => {
    const call = "0x12345678" as Hex;
    expect(readBuilderCodes(withBuilderCodes(call, ["myapp", DAC_CLOUD_BUILDER_CODE]))).toEqual(["myapp", DAC_CLOUD_BUILDER_CODE]);
    expect(withBuilderCodes(call, false)).toBe(call);
    expect(withBuilderCodes(call, [])).toBe(call);
    expect(builderCodeDataSuffix(false)).toBeUndefined();
  });

  it("refuses what is not a builder code", () => {
    expect(() => builderCodeDataSuffix(["two words"])).toThrow(/not a builder code/);
    expect(() => builderCodeDataSuffix(["a,b"])).toThrow(/not a builder code/);
    expect(() => builderCodeDataSuffix([""])).toThrow(/not a builder code/);
    expect(() => builderCodeDataSuffix(["x".repeat(200), "y".repeat(60)])).toThrow(/255 bytes/);
  });

  it("ends every claim transaction prepared for somebody else to send", () => {
    const { transaction, transactions, claims } = claimTransaction(REWARDS, 8453, ALICE, [entry(1n), entry(2n), entry(3n)], {
      perTransaction: 2,
    });
    expect(transactions).toHaveLength(2);
    for (const tx of transactions) expect(readBuilderCodes(tx.data)).toEqual([DAC_CLOUD_BUILDER_CODE]);

    // The claims in front of it are untouched: they decode as before, and the
    // calldata is the plain encoding followed by the code and nothing else.
    const decoded = decodeFunctionData({ abi: rewardsAbi, data: transaction!.data });
    expect(decoded.functionName).toBe("claim");
    expect((decoded.args![0] as unknown[]).length).toBe(2);
    expect(transaction!.data).toBe(`${encodeClaim(claims.slice(0, 2))}${OURS.slice(2)}`);
  });

  it("leaves a claim transaction bare, or names another app, when asked to", () => {
    const bare = claimTransaction(REWARDS, 8453, ALICE, [entry(1n)], { builderCodes: false });
    expect(readBuilderCodes(bare.transaction!.data)).toEqual([]);
    expect(bare.transaction!.data).toBe(encodeClaim(bare.claims));

    const both = claimTransaction(REWARDS, 8453, ALICE, [entry(1n)], { builderCodes: ["wallet-x", DAC_CLOUD_BUILDER_CODE] });
    expect(readBuilderCodes(both.transaction!.data)).toEqual(["wallet-x", DAC_CLOUD_BUILDER_CODE]);
  });
});
