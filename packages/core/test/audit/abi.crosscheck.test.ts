// AUDIT: every function, event and error packages/core declares (abi.ts, errors.ts) against the
// ABI the Solidity compiler produced for the contract it stands for (Forge's out/ directory), and
// every struct deals.ts encodes against the struct text in src/BnkrIndexTypes.sol.
//
// An artifact is used only if it was compiled from the source file as it is now (the keccak256 in
// its metadata is compared with the file on disk). Without a fresh build the tests say so and skip.
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
  decodeAbiParameters,
  getAddress,
  keccak256,
  parseAbiParameters,
  toEventSelector,
  toFunctionSelector,
  type Abi,
  type AbiParameter,
  type Address,
  type Hex,
} from "viem";
import {
  DAC_MESSAGE,
  DEAL_KIND,
  EVALUATOR_KIND,
  PROPOSAL,
  assetControllerAbi,
  dacAbi,
  dealAbi,
  dealCellAbi,
  dealCellOfAbi,
  dealManagerAbi,
  dealProposalAbi,
  dealStakeAbi,
  timeUnlockAbi,
  dopplerFeesAbi,
  dopplerTokenAbi,
  encodeAttachConfig,
  encodeCreateConfig,
  encodeIndexPerformanceConfig,
  encodeTimeUnlockConfig,
  encodeTokenDealConfig,
  feeProxyAbi,
  feeSplitterAbi,
  fillerAbi,
  hookAbi,
  indexEvaluatorAbi,
  knownErrorsAbi,
  lensAbi,
  moduleAbi,
  POOL_PROBE_CODE,
  poolProbeAbi,
  proposalAbi,
  rebalancerAbi,
  rewardsAbi,
  tokenDealAbi,
  vaultAbi,
} from "../../src/index.ts";

const ROOT = fileURLToPath(new URL("../../../../", import.meta.url));

/** The compiled ABI of `contract`, or a reason why it cannot be trusted. */
function artifact(file: string, contract: string): { abi: Abi } | { stale: string } {
  const path = `${ROOT}out/${file}/${contract}.json`;
  if (!existsSync(path)) return { stale: `no artifact ${file}/${contract}.json: run forge build` };
  const json = JSON.parse(readFileSync(path, "utf8")) as { abi: Abi; metadata?: { sources?: Record<string, { keccak256: string }> } };
  for (const [source, { keccak256: hash }] of Object.entries(json.metadata?.sources ?? {})) {
    if (!source.endsWith(`/${file}`) && source !== file) continue;
    const onDisk = `${ROOT}${source}`;
    if (!existsSync(onDisk)) return { stale: `${source} is gone` };
    if (keccak256(readFileSync(onDisk)) !== hash) return { stale: `${source} changed since out/${file} was built` };
    return { abi: json.abi };
  }
  return { stale: `out/${file}/${contract}.json does not say what it was built from` };
}

const canon = (p: AbiParameter): string => {
  const components = (p as { components?: readonly AbiParameter[] }).components;
  if (!components) return p.type;
  return `(${components.map(canon).join(",")})${p.type.slice("tuple".length)}`;
};
const outputs = (item: { outputs?: readonly AbiParameter[] }) => (item.outputs ?? []).map(canon).join(",");
const reads = (m: string) => m === "view" || m === "pure";

/** Every item of `ours` must be in `theirs` with the same signature, return types and kind of call. */
function compare(ours: Abi, theirs: Abi): { compared: number; problems: string[] } {
  const problems: string[] = [];
  let compared = 0;
  for (const item of ours) {
    if (item.type === "function") {
      const match = theirs.find((t) => t.type === "function" && toFunctionSelector(t) === toFunctionSelector(item));
      if (!match || match.type !== "function") {
        problems.push(`function ${item.name}(${item.inputs.map(canon).join(",")}) is not in the contract`);
        continue;
      }
      if (outputs(match) !== outputs(item)) problems.push(`${item.name} returns (${outputs(match)}), declared as (${outputs(item)})`);
      if (reads(match.stateMutability) !== reads(item.stateMutability)) {
        problems.push(`${item.name} is ${match.stateMutability}, declared as ${item.stateMutability}`);
      }
      compared++;
    } else if (item.type === "event") {
      const match = theirs.find((t) => t.type === "event" && toEventSelector(t) === toEventSelector(item));
      if (!match || match.type !== "event") {
        problems.push(`event ${item.name} is not in the contract with these types`);
        continue;
      }
      const flags = (e: typeof item) => e.inputs.map((i) => (i.indexed ? "i" : "-")).join("");
      if (flags(match) !== flags(item)) problems.push(`event ${item.name} is indexed ${flags(match)}, declared ${flags(item)}`);
      compared++;
    } else if (item.type === "error") {
      const sig = (e: { name: string; inputs: readonly AbiParameter[] }) => `${e.name}(${e.inputs.map(canon).join(",")})`;
      if (!theirs.some((t) => t.type === "error" && sig(t) === sig(item))) problems.push(`error ${sig(item)} is not in the contract`);
      compared++;
    }
  }
  return { compared, problems };
}

const PAIRS: [name: string, ours: Abi, file: string, contract: string, skip?: string[]][] = [
  ["rewardsAbi", rewardsAbi, "IndexHolderRewards.sol", "IndexHolderRewards"],
  // The kernel emits DealManagementProposalCreated from a linked library, so it is in that library's ABI, not the deal's.
  ["dealAbi (manager deal)", dealAbi, "BnkrIndexManagerDeal.sol", "BnkrIndexManagerDeal", ["DealManagementProposalCreated"]],
  // Only a manager deal takes an index with a fee recipient of somebody else's, and so only it notes one.
  [
    "dealAbi (index deal)",
    dealAbi,
    "BnkrIndexDeal.sol",
    "BnkrIndexDeal",
    // What a manager deal asks of the index it takes over is the manager deal's alone.
    ["DealManagementProposalCreated", "noteFeeRecipient", "requireFeeRecipient", "expectedFeeBps", "expectedCreatorShareBps"],
  ],
  [
    "dealAbi's kernel event",
    dealAbi.filter((item) => item.type === "event" && item.name === "DealManagementProposalCreated"),
    "DACEventsLib.sol",
    "DACEventsLib",
  ],
  // Each token deal kind names what its token is paired with its own way: an index, or a quote.
  ["tokenDealAbi", tokenDealAbi, "BnkrTokenDeal.sol", "BnkrTokenDeal", ["quote"]],
  ["tokenDealAbi (Launch v4)", tokenDealAbi, "BnkrTokenV4Deal.sol", "BnkrTokenV4Deal", ["index"]],
  ["feeProxyAbi", feeProxyAbi, "BnkrFeeProxy.sol", "BnkrFeeProxy"],
  ["moduleAbi", moduleAbi, "BnkrIndexModuleFactory.sol", "BnkrIndexModuleFactory"],
  ["indexEvaluatorAbi (price)", indexEvaluatorAbi, "IndexPriceEvaluator.sol", "IndexPriceEvaluator", ["basket", "basketShares"]],
  ["indexEvaluatorAbi (basket)", indexEvaluatorAbi, "IndexBasketEvaluator.sol", "IndexBasketEvaluator", ["startPrice"]],
  ["proposalAbi", proposalAbi, "DealManagementProposal.sol", "DealManagementProposal"],
  ["poolProbeAbi", poolProbeAbi, "PoolProbe.sol", "PoolProbe"],
  ["dacAbi", dacAbi, "DACCell.sol", "DACCell"],
  ["dealManagerAbi", dealManagerAbi, "DealManager.sol", "DealManager"],
  ["dealCellAbi", dealCellAbi, "DealCell.sol", "DealCell"],
  ["dealStakeAbi", dealStakeAbi, "DealCell.sol", "DealCell"],
  ["dealCellOfAbi", dealCellOfAbi, "BnkrIndexManagerDeal.sol", "BnkrIndexManagerDeal"],
  ["dealProposalAbi", dealProposalAbi, "DealManagementProposal.sol", "DealManagementProposal"],
  ["assetControllerAbi", assetControllerAbi, "ExistingTokenAssetController.sol", "ExistingTokenAssetController"],
  ["timeUnlockAbi", timeUnlockAbi, "TimeUnlockEvaluator.sol", "TimeUnlockEvaluator"],
  // Bankr's and Doppler's contracts: against the interfaces the module itself compiles its calls from.
  ["rebalancerAbi", rebalancerAbi, "IBankr.sol", "IRebalancer"],
  ["feeSplitterAbi", feeSplitterAbi, "IBankr.sol", "IFeeSplitter"],
  ["hookAbi", hookAbi, "IBankr.sol", "IIndexHook"],
  ["lensAbi", lensAbi, "IBankr.sol", "IIndexLens"],
  ["vaultAbi", vaultAbi, "IBankr.sol", "IIndexVault", ["name", "symbol", "Transfer"]],
  ["dopplerFeesAbi", dopplerFeesAbi, "IDoppler.sol", "IDopplerFees"],
  ["dopplerTokenAbi", dopplerTokenAbi, "IDoppler.sol", "IDopplerToken", ["vestingStart", "vestingSchedules"]],
  ["fillerAbi", fillerAbi, "BnkrFlashFiller.sol", "BnkrFlashFiller"],
];

describe("AUDIT abi.ts against the compiled contracts", () => {
  for (const [name, ours, file, contract, skip = []] of PAIRS) {
    it(`${name} = ${contract}`, (ctx) => {
      const built = artifact(file, contract);
      if ("stale" in built) {
        console.log(`  SKIPPED ${name}: ${built.stale}`);
        return ctx.skip();
      }
      const declared = ours.filter((item) => !("name" in item) || !skip.includes(item.name));
      const { compared, problems } = compare(declared, built.abi);
      expect(problems, name).toEqual([]);
      expect(compared).toBeGreaterThan(0);
      console.log(`  ${name}: ${compared} items match ${contract}${skip.length ? ` (not declared there, not compared: ${skip.join(", ")})` : ""}`);
    });
  }

  it("errors.ts: every error it names exists somewhere in the build with the same arguments, and which module errors it lacks", (ctx) => {
    const sources: [string, string][] = [
      ["IndexHolderRewards.sol", "IndexHolderRewards"],
      ["BnkrIndexManagerDeal.sol", "BnkrIndexManagerDeal"],
      ["BnkrIndexDeal.sol", "BnkrIndexDeal"],
      ["BnkrTokenDeal.sol", "BnkrTokenDeal"],
      ["BnkrTokenV4Deal.sol", "BnkrTokenV4Deal"],
      ["BnkrFeeProxy.sol", "BnkrFeeProxy"],
      ["BnkrIndexModuleFactory.sol", "BnkrIndexModuleFactory"],
      ["BnkrIndexProposalFactory.sol", "BnkrIndexProposalFactory"],
      ["BnkrIndexEvaluatorFactory.sol", "BnkrIndexEvaluatorFactory"],
      ["IndexPriceEvaluator.sol", "IndexPriceEvaluator"],
      ["IndexBasketEvaluator.sol", "IndexBasketEvaluator"],
      ["TimeUnlockEvaluator.sol", "TimeUnlockEvaluator"],
      ["BnkrIndexLib.sol", "BnkrIndexLib"],
      ["BnkrFlashFiller.sol", "BnkrFlashFiller"],
    ];
    const sig = (e: { name: string; inputs: readonly AbiParameter[] }) => `${e.name}(${e.inputs.map(canon).join(",")})`;
    const module = new Set<string>();
    for (const [file, contract] of sources) {
      const built = artifact(file, contract);
      if ("stale" in built) {
        console.log(`  SKIPPED errors: ${built.stale}`);
        return ctx.skip();
      }
      for (const item of built.abi) if (item.type === "error") module.add(sig(item));
    }
    const ours = new Set(knownErrorsAbi.filter((e) => e.type === "error").map(sig));
    const missing = [...module].filter((e) => !ours.has(e)).sort();
    console.log(`  the module's contracts declare ${module.size} errors; errors.ts names ${ours.size}; of the module's, it lacks: ${missing.join(", ") || "none"}`);
    // Two different errors with one name would be decoded as the wrong one.
    const names = knownErrorsAbi.map((e) => e.name);
    expect(new Set(names).size).toBe(names.length);
    // Every error the module's contracts can fail with has a name here.
    expect(missing).toEqual([]);
  });
});

/** The text of a struct or interface in a Solidity file, comments removed. */
function solidityBlock(source: string, kind: "struct" | "interface", name: string): string {
  const clean = source.replace(/\/\/.*$/gm, "").replace(/\/\*[\s\S]*?\*\//g, "");
  const match = new RegExp(`${kind}\\s+${name}\\s*\\{([^}]*)\\}`).exec(clean);
  if (!match) throw new Error(`no ${kind} ${name}`);
  return match[1]!.replace(/\s+/g, " ").trim();
}

describe("AUDIT probe.ts: the code the tooling runs in a call is the compiler's, of the source in this repository", () => {
  // The last two bytes of a contract's code say how long the compiler's own note at its end is.
  const withoutNote = (code: string) => code.slice(0, code.length - 2 * (parseInt(code.slice(-4), 16) + 2));

  it("POOL_PROBE_CODE is what src/tooling/PoolProbe.sol compiles to", (ctx) => {
    const built = artifact("PoolProbe.sol", "PoolProbe");
    if ("stale" in built) {
      console.log(`  SKIPPED POOL_PROBE_CODE: ${built.stale}`);
      return ctx.skip();
    }
    const json = JSON.parse(readFileSync(`${ROOT}out/PoolProbe.sol/PoolProbe.json`, "utf8")) as { bytecode: { object: Hex } };
    // The code itself, byte for byte. The note after it names the build, not what the code does.
    expect(withoutNote(POOL_PROBE_CODE)).toBe(withoutNote(json.bytecode.object));
    expect(POOL_PROBE_CODE.length).toBe(json.bytecode.object.length);
    // Nothing to link, nothing to fill in: the bytes are all hex.
    expect(POOL_PROBE_CODE).toMatch(/^0x[0-9a-f]+$/);
  });
});

describe("AUDIT deals.ts and governance.ts against the text of src/BnkrIndexTypes.sol", () => {
  const types = readFileSync(`${ROOT}src/BnkrIndexTypes.sol`, "utf8");
  const struct = (name: string) => `struct ${name} { ${solidityBlock(types, "struct", name)} }`;
  const address = (n: number) => getAddress(`0x${n.toString(16).padStart(40, "0")}`) as Address;
  const selectorsOf = (iface: string) =>
    [...solidityBlock(types, "interface", iface).matchAll(/function\s+(\w+)\s*\(\s*\)/g)].map((m) => toFunctionSelector(`${m[1]}()`));

  it("proposal types, DAC messages, deal kinds and evaluator kinds are the selectors of the Solidity interfaces, in order", () => {
    expect(Object.values(PROPOSAL)).toEqual(selectorsOf("IBnkrIndexProposals"));
    expect(Object.values(DAC_MESSAGE)).toEqual(selectorsOf("IBnkrIndexMessages"));
    expect([DEAL_KIND.index, DEAL_KIND.manager, DEAL_KIND.token, DEAL_KIND.tokenV4]).toEqual(selectorsOf("IBnkrIndexDeals"));
    expect(Object.values(EVALUATOR_KIND)).toEqual(selectorsOf("IBnkrIndexEvaluators"));
    // No two of them collide.
    const all = [...Object.values(PROPOSAL), ...Object.values(DAC_MESSAGE), ...Object.values(DEAL_KIND), ...Object.values(EVALUATOR_KIND)];
    expect(new Set(all).size).toBe(all.length);
  });

  it("every struct decodes, with the Solidity file's own field order and types, to what was encoded", () => {
    const governance = { executionDelay: 21_600n, lockRoles: true };
    const rewards = { holderFeeShareBps: 2_500, investToleranceBps: 300, claimDelay: 86_400n };

    const token = {
      token: address(0xa1), proxy: address(0xa2), index: address(0xa3), feeShare: 95n * 10n ** 16n, vestingRecipient: address(0xa4),
      vestingLocked: 15n * 10n ** 27n, holderFeeShareBps: 2_000, claimDelay: 3_600n, governance,
    };
    expect(
      decodeAbiParameters(parseAbiParameters(["TokenDealConfig c", struct("TokenDealConfig"), struct("GovernanceTerms")]), encodeTokenDealConfig(token))[0],
    ).toEqual(token);

    const attach = {
      vault: address(0xb1), currentRebalancer: address(0xb2), requireFeeRecipient: true, expectedFeeBps: 50, expectedCreatorShareBps: 6_000,
      expectedComponents: [address(0xc1), address(0xc2)], rewards, governance,
    };
    expect(
      decodeAbiParameters(
        parseAbiParameters(["AttachConfig c", struct("AttachConfig"), struct("RewardsConfig"), struct("GovernanceTerms")]),
        encodeAttachConfig(attach),
      )[0],
    ).toEqual(attach);

    const create = {
      name: "DAC Stocks Index", symbol: "DACX", components: [address(0xd1), address(0xd2)], weightsBps: [6_000, 4_000], feeBps: 50, holderShareBps: 7,
      deadMintAmount: 1_000_000n, creatorBuyAmount: 150_000_000n, creatorBuyMinShares: 148n * 10n ** 18n, salt: `0x${"5a".repeat(32)}` as Hex,
      sponsor: address(0xd3), rewards, governance,
    };
    expect(
      decodeAbiParameters(
        parseAbiParameters(["CreateConfig c", struct("CreateConfig"), struct("RewardsConfig"), struct("GovernanceTerms")]),
        encodeCreateConfig(create),
      )[0],
    ).toEqual(create);

    const unlock = {
      start: 1_800_000_000n,
      cliff: 2_592_000n,
      schedule: [
        { elapsed: 7_776_000n, share: 3n * 10n ** 17n },
        { elapsed: 31_536_000n, share: 9n * 10n ** 17n },
      ],
      linear: false,
      closeAfter: 34_560_000n,
    };
    expect(
      decodeAbiParameters(
        parseAbiParameters(["TimeUnlockConfig c", struct("TimeUnlockConfig"), struct("UnlockPoint")]),
        encodeTimeUnlockConfig(unlock),
      )[0],
    ).toEqual(unlock);

    const performance = { hurdle: 11n * 10n ** 17n, target: 16n * 10n ** 17n, curve: [5n * 10n ** 16n, -15n * 10n ** 16n, 11n * 10n ** 17n], rewardShare: 8n * 10n ** 17n, closeAfter: 15_552_000n };
    expect(
      decodeAbiParameters(parseAbiParameters(["IndexPerformanceConfig c", struct("IndexPerformanceConfig")]), encodeIndexPerformanceConfig(performance))[0],
    ).toEqual(performance);
  });
});
