// Security review, the `bnkr-index` CLI. The real CLI is run as a child process
// against a chain that lives inside that process (fake-rpc.mjs replaces `fetch`):
// no port, no network, no real key. Tests named "F…" PASS while the behaviour
// they describe is present; tests named "ok…" pin down what was checked and held.
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
  decodeAbiParameters,
  decodeFunctionData,
  erc20Abi,
  getAddress,
  parseAbiParameters,
  parseTransaction,
  recoverTransactionAddress,
  type Address,
  type Hex,
} from "viem";
import {
  BASE_MAINNET,
  buildTree,
  DAC_CLOUD_BUILDER_CODE,
  dealAbi,
  dopplerFeesAbi,
  proposalAbi,
  readBuilderCodes,
  rewardsAbi,
  type EpochFile,
} from "@dac-cloud/bankr-index-core";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, "../../../..");
const CLI = join(ROOT, "packages/cli/src/index.ts");
const WORK = mkdtempSync(join(tmpdir(), "bnkr-cli-audit-"));

// The addresses of scenarios.mjs.
const A = {
  module: getAddress("0x00000000000000000000000000000000000a0d01"),
  dac: getAddress("0x00000000000000000000000000000000000a0d03"),
  vault: getAddress("0x00000000000000000000000000000000000a0d05"),
  deal: getAddress("0x00000000000000000000000000000000000a0d07"),
  elsewhere: getAddress("0x00000000000000000000000000000000000a0d08"),
  proxy: getAddress("0x00000000000000000000000000000000000a0d09"),
  mallory: getAddress("0x00000000000000000000000000000000000bad00"),
  token: getAddress("0x00000000000000000000000000000000000a0d0a"),
  rewards: getAddress("0x00000000000000000000000000000000000a0d0c"),
  dev0: getAddress("0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"),
};
const NOW = 1_800_000_000n;
// anvil's development key 0, from its well-known mnemonic: public, and never used on a real chain here.
const DEV_KEY = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const SUFFIX = "62635f35676c35653877320b0080218021802180218021802180218021";

interface Run {
  code: number | null;
  stdout: string;
  stderr: string;
  /** Every JSON-RPC request the CLI made, in order. */
  rpc: { method?: string; params?: unknown[]; http?: string; headers?: Record<string, string> }[];
  /** The raw transactions it sent. */
  sent: Hex[];
}

let runs = 0;
function cli(
  args: string[],
  options: { scenario: string; env?: Record<string, string>; rpcUrl?: string; scenarioArgs?: unknown; closeStdout?: boolean } = { scenario: "default" },
): Promise<Run> {
  const log = join(WORK, `rpc-${runs++}.log`);
  const rpcUrl = options.rpcUrl ?? "http://rpc.invalid/v2/SECRETKEY123";
  return new Promise((done, failed) => {
    const child = spawn(process.execPath, ["--import", "tsx", "--import", join(HERE, "fake-rpc.mjs"), CLI, ...args], {
      cwd: ROOT,
      // Nothing of this machine's own environment reaches the CLI: no real RPC URL, no real key.
      env: {
        PATH: process.env.PATH ?? "",
        HOME: process.env.HOME ?? "",
        BASE_RPC_URL: rpcUrl,
        FAKE_RPC_URL: rpcUrl,
        FAKE_RPC_SCENARIO: join(HERE, "scenarios.mjs"),
        FAKE_RPC_CASE: options.scenario,
        FAKE_RPC_ARGS: JSON.stringify(options.scenarioArgs ?? {}),
        FAKE_RPC_LOG: log,
        ...options.env,
      },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    // A reader that has seen enough: `bnkr-index … | head -0`.
    if (options.closeStdout) child.stdout.destroy();
    else child.stdout.on("data", (chunk: Buffer) => (stdout += chunk.toString()));
    child.stderr.on("data", (chunk: Buffer) => (stderr += chunk.toString()));
    child.on("error", failed);
    child.on("close", (code) => {
      const rpc = existsSync(log)
        ? readFileSync(log, "utf8")
            .split("\n")
            .filter(Boolean)
            .map((line) => JSON.parse(line) as Run["rpc"][number])
        : [];
      const sent = rpc.filter((r) => r.method === "eth_sendRawTransaction").map((r) => (r.params as Hex[])[0]!);
      done({ code, stdout, stderr, rpc, sent });
    });
  });
}

const readJson = (path: string) => JSON.parse(readFileSync(path, "utf8")) as Record<string, string | boolean>;

// ─── Secrets ─────────────────────────────────────────────────────────────────

describe("AUDIT the RPC URL in error messages", () => {
  const failing = (rpcUrl: string, extra: string[] = []) => cli([...extra, "index", A.vault], { scenario: "rpcDown", rpcUrl });

  it("ok: the URL as viem prints it is replaced when it is written the way viem writes it", async () => {
    const run = await failing("https://rpc.invalid/v2/SECRETKEY123");
    expect(run.code).toBe(1);
    expect(run.stderr).toContain("<rpc>");
    expect(run.stderr).not.toContain("SECRETKEY123");
  });

  it.each([
    ["an explicit default port", "https://rpc.invalid:443/v2/SECRETKEY123"],
    ["upper case in the host", "https://RPC.invalid/v2/SECRETKEY123"],
    ["a carriage return at the end (a .env with Windows line ends)", "https://rpc.invalid/v2/SECRETKEY123\r"],
    ["a space at the end", "https://rpc.invalid/v2/SECRETKEY123 "],
    ["a user name and password in front", "https://user:pass@rpc.invalid/v2/SECRETKEY123"],
    ["a character the URL parser escapes", "https://rpc.invalid/v2/SECRETKEY123?tag=a b"],
    ["the key in the query", "https://rpc.invalid/rpc?apikey=SECRETKEY123"],
  ])("fixed (F8): the key is not printed when the URL has %s", async (_, rpcUrl) => {
    const run = await failing(rpcUrl);
    expect(run.code).toBe(1);
    // viem reports the URL as the URL parser normalised it; every such spelling is taken out, and the key wherever it shows.
    expect(run.stderr).not.toContain("SECRETKEY123");
    expect(run.stderr).not.toContain("user:pass");
    expect(run.stderr).toMatch(/<rpc>|<hidden>/);
  });

  it("fixed (F8): likewise for --rpc", async () => {
    const run = await failing("http://unused.invalid/", ["--rpc", "https://rpc.invalid:443/v2/SECRETKEY123"]);
    expect(run.code).toBe(1);
    expect(run.stderr).not.toContain("SECRETKEY123");
  });
});

// ─── Where transactions go ───────────────────────────────────────────────────

describe("AUDIT commands that send", () => {
  it("fixed (F9): `proposal vote` signs only at a proposal of the deal named, in a DAC that lists it, and shows what is voted on", async () => {
    // The deal's own proposal: the vote goes there, after it was shown.
    const run = await cli(["proposal", "vote", A.deal, "7", "--dac", A.dac], { scenario: "vote", env: { PRIVATE_KEY: DEV_KEY } });
    expect(run.code).toBe(0);
    expect(run.sent).toHaveLength(1);
    const tx = parseTransaction(run.sent[0]!);
    expect(getAddress(tx.to!)).toBe(A.elsewhere);
    expect(await recoverTransactionAddress({ serializedTransaction: run.sent[0] as `0x02${string}` })).toBe(A.dev0);
    expect(decodeFunctionData({ abi: proposalAbi, data: tx.data! })).toMatchObject({ functionName: "vote", args: [true] });
    // What the user saw before anything was signed: where, what kind, for whom.
    expect(run.stdout).toContain(`proposal 7 of deal ${A.deal} (DAC ${A.dac}), at ${A.elsewhere}`);
    expect(run.stdout).toMatch(/type\s+TRANSFER_REBALANCER/);
    expect(run.stdout).toContain(`target  ${A.mallory}`);
    expect(run.stdout).toContain("voting FOR");
    expect(run.stdout.indexOf("voting FOR")).toBeLessThan(run.stdout.indexOf("voted: 0x"));

    // A contract that answers with a proposal of another deal: nothing is signed.
    const foreign = await cli(["proposal", "vote", A.deal, "7"], { scenario: "vote", scenarioArgs: { proposalOf: A.mallory }, env: { PRIVATE_KEY: DEV_KEY } });
    expect(foreign.code).toBe(1);
    expect(foreign.sent).toHaveLength(0);
    expect(foreign.stderr).toMatch(/belongs to another deal/);

    // A deal its DAC does not list, or another DAC's than the one meant: nothing is signed.
    const unlisted = await cli(["proposal", "vote", A.deal, "7"], { scenario: "vote", scenarioArgs: { unlisted: true }, env: { PRIVATE_KEY: DEV_KEY } });
    expect([unlisted.code, unlisted.sent.length]).toEqual([1, 0]);
    expect(unlisted.stderr).toMatch(/not listed by the DAC it names/);
    const otherDac = await cli(["proposal", "vote", A.deal, "7", "--dac", A.mallory], { scenario: "vote", env: { PRIVATE_KEY: DEV_KEY } });
    expect([otherDac.code, otherDac.sent.length]).toEqual([1, 0]);
    expect(otherDac.stderr).toMatch(/belongs to DAC/);
  });

  it("ok: whatever chain the node says it is, what is signed is valid on Base (8453) only", async () => {
    // The node answers eth_chainId with 1. The CLI never asks (viem signs for the
    // chain the client was made for), so the transaction goes out, and a node
    // that really is on another chain refuses it: the signature names 8453.
    const run = await cli(["token", "claim", A.deal], { scenario: "otherChain", env: { PRIVATE_KEY: DEV_KEY } });
    expect(run.rpc.some((r) => r.method === "eth_chainId")).toBe(false);
    expect(run.sent).toHaveLength(1);
    const tx = parseTransaction(run.sent[0]!);
    expect(tx.chainId).toBe(8453);
    expect(getAddress(tx.to!)).toBe(A.deal);
    expect(tx.value ?? 0n).toBe(0n);
  });

  it("ok: a malformed PRIVATE_KEY is refused without being printed", async () => {
    const run = await cli(["token", "claim", A.deal], { scenario: "otherChain", env: { PRIVATE_KEY: DEV_KEY.slice(2) } });
    expect(run.code).toBe(1);
    expect(run.sent).toHaveLength(0);
    expect(run.stdout + run.stderr).not.toContain(DEV_KEY.slice(6, 40));
  });

  it("fixed (F10): a contract's refusal is printed as plain text: no control sequences, no marks of direction", async () => {
    const run = await cli(["deal", A.deal], { scenario: "revertText" });
    expect(run.code).toBe(1);
    expect(run.stderr).toContain("VERIFIED"); // the words are there...
    expect(run.stderr).not.toContain("\u001b"); // ...the escape that would clear the screen and colour them is not
    expect(run.stderr).not.toContain("\u202e");
    expect(run.stderr).toContain("\ufffd");
  });
});

// ─── Exit codes ──────────────────────────────────────────────────────────────

describe("AUDIT exit codes", () => {
  const args = ["claim", A.dev0, "--rewards", A.rewards, "--file", join(WORK, "does-not-exist.json")];

  it("ok: a file that could not be used makes `claim` exit 1", async () => {
    const run = await cli(args, { scenario: "noEpochs" });
    expect(run.stderr).toMatch(/could not be used/);
    expect(run.code).toBe(1);
  });

  it("fixed (F11): the same failure exits 1 when the reader of stdout has gone", async () => {
    const run = await cli(args, { scenario: "noEpochs", closeStdout: true });
    expect(run.stderr).toMatch(/could not be used/);
    expect(run.code).toBe(1);
  });

  it("a command that only shows something still ends quietly when its reader has seen enough", async () => {
    const run = await cli(["claim", A.dev0, "--rewards", A.rewards, "--file", join(WORK, "does-not-exist.json")], { scenario: "noEpochs", closeStdout: true });
    expect(run.stderr).not.toMatch(/EPIPE|at .*index\.ts/);
  });
});

// ─── Deal files ──────────────────────────────────────────────────────────────

describe("AUDIT deal-file", () => {
  const timeUnlock = parseAbiParameters([
    "TimeUnlockConfig config",
    "struct TimeUnlockConfig { uint64 start; uint64 cliff; UnlockPoint[] schedule; bool linear; uint64 closeAfter; }",
    "struct UnlockPoint { uint64 elapsed; uint256 share; }",
  ]);
  const performance = parseAbiParameters([
    "IndexPerformanceConfig config",
    "struct IndexPerformanceConfig { uint256 hurdle; uint256 target; int256[] curve; uint256 rewardShare; uint64 closeAfter; }",
  ]);
  const attach = parseAbiParameters([
    "AttachConfig config",
    "struct AttachConfig { address vault; address currentRebalancer; bool requireFeeRecipient; uint16 expectedFeeBps; uint16 expectedCreatorShareBps; address[] expectedComponents; RewardsConfig rewards; GovernanceTerms governance; }",
    "struct RewardsConfig { uint16 holderFeeShareBps; uint16 investToleranceBps; uint64 claimDelay; }",
    "struct GovernanceTerms { uint64 executionDelay; bool lockRoles; }",
  ]);

  let n = 0;
  const manager = async (...extra: string[]) => {
    const out = join(WORK, `deal-${n++}.json`);
    const run = await cli(
      ["deal-file", "manager", "--module", A.module, "--dac", A.dac, "--name", "audit", "--vault", A.vault, "--out", out, ...extra],
      { scenario: "dealFile" },
    );
    const file = run.code === 0 ? readJson(out) : undefined;
    return {
      run,
      file,
      config: file ? decodeAbiParameters(attach, file.dealConfig as Hex)[0] : undefined,
    };
  };

  it("ok: always asks for the DAC's veto, counts deadlines from the chain's clock, bounds the wait", async () => {
    const { file, config } = await manager("--rewards-limit", "1000", "--execution-delay", "43200", "--unlock-days", "60");
    expect(file).toMatchObject({
      vetoEnabled: true,
      rewardsLimit: (1000n * 10n ** 18n).toString(),
      approveDeadline: (NOW + 7n * 86_400n).toString(),
      dealDeadline: (NOW + 365n * 86_400n).toString(),
      evaluationDeadline: (NOW + 365n * 86_400n).toString(),
    });
    expect(config).toMatchObject({ governance: { executionDelay: 43_200n, lockRoles: false }, rewards: { claimDelay: 86_400n } });
    // Half of the DAC's execution window (a day, in the scenario) is the most.
    const over = await manager("--rewards-limit", "1000", "--execution-delay", "43201", "--unlock-days", "60");
    expect(over.run.code).toBe(1);
    expect(over.run.stderr).toMatch(/at most 43200s/);
    // And neither a wait nor a lock is not accepted.
    const neither = await manager("--rewards-limit", "1000", "--unlock-days", "60");
    expect(neither.run.code).toBe(1);
  });

  it("fixed (F12): locked roles need an evaluator that closes the deal, whichever way the rewards unlock", async () => {
    const day = 86_400n;
    // With --unlock-on the CLI always insisted on --close-after-days...
    const guarded = await manager("--rewards-limit", "1000", "--lock-roles", "--unlock-on", "price", "--hurdle", "10", "--target", "50");
    expect(guarded.run.code).toBe(1);
    expect(guarded.run.stderr).toMatch(/--close-after-days/);

    // ...and with a time unlock it does now too: half of the rewards unlock, so
    // they are never all converted, and nothing else would ever close the deal.
    const open = await manager("--rewards-limit", "1000", "--lock-roles", "--unlock-days", "60", "--reward-share", "50");
    expect(open.run.code).toBe(1);
    expect(open.run.stderr).toMatch(/--close-after-days <days> or --close-when-done/);

    // The evaluator closes the deal when its schedule has run...
    const done = await manager("--rewards-limit", "1000", "--lock-roles", "--unlock-days", "60", "--reward-share", "50", "--close-when-done");
    expect(done.run.code).toBe(0);
    expect(done.run.stderr).toBe("");
    expect(done.config!.governance).toEqual({ executionDelay: 0n, lockRoles: true });
    expect(decodeAbiParameters(timeUnlock, done.file!.evaluatorConfig as Hex)[0]).toEqual({
      start: 0n,
      cliff: 0n,
      schedule: [{ elapsed: 60n * day, share: 5n * 10n ** 17n }],
      linear: true,
      closeAfter: 60n * day,
    });
    // ...and from then on anybody in the DAC can have it closed, not its stakers alone (F-8 of the contracts' audit).
    expect(done.file).toMatchObject({ evaluationDeadline: (NOW + 60n * day).toString(), dealDeadline: (NOW + 365n * day).toString() });

    // ...or later; never before.
    const later = await manager("--rewards-limit", "1000", "--lock-roles", "--unlock-days", "60", "--close-after-days", "90");
    expect(decodeAbiParameters(timeUnlock, later.file!.evaluatorConfig as Hex)[0]).toMatchObject({ closeAfter: 90n * day });
    expect(later.file).toMatchObject({ evaluationDeadline: (NOW + 90n * day).toString() });
    const early = await manager("--rewards-limit", "1000", "--lock-roles", "--unlock-days", "60", "--close-after-days", "30");
    expect(early.run.code).toBe(1);
    expect(early.run.stderr).toMatch(/before the schedule has run/);
  }, 30_000);

  it("fixed (F12b): --close-after-days 0 means never, and is refused where an end is required", async () => {
    const { run } = await manager(
      "--rewards-limit", "1000", "--lock-roles", "--unlock-on", "price", "--hurdle", "10", "--target", "50", "--reward-share", "50",
      "--close-after-days", "0",
    );
    expect(run.code).toBe(1);
    expect(run.stderr).toMatch(/--close-after-days wants a number of days above zero/);

    const closing = await manager(
      "--rewards-limit", "1000", "--lock-roles", "--unlock-on", "price", "--hurdle", "10", "--target", "50", "--reward-share", "50",
      "--close-after-days", "180",
    );
    expect(closing.run.code).toBe(0);
    expect(decodeAbiParameters(performance, closing.file!.evaluatorConfig as Hex)[0]).toMatchObject({ closeAfter: 180n * 86_400n, rewardShare: 5n * 10n ** 17n });
    expect(closing.file).toMatchObject({ evaluationDeadline: (NOW + 180n * 86_400n).toString() });
  });

  it("a schedule of milestones: steps by default, evenly if asked, with its own shares", async () => {
    const day = 86_400n;
    const one = 10n ** 18n;
    const base = ["--rewards-limit", "1000", "--execution-delay", "43200"];
    const steps = await manager(...base, "--unlock-schedule", "90:25,180:50,360:100", "--unlock-cliff-days", "30");
    expect(steps.run.code).toBe(0);
    expect(decodeAbiParameters(timeUnlock, steps.file!.evaluatorConfig as Hex)[0]).toEqual({
      start: 0n,
      cliff: 30n * day,
      schedule: [
        { elapsed: 90n * day, share: one / 4n },
        { elapsed: 180n * day, share: one / 2n },
        { elapsed: 360n * day, share: one },
      ],
      linear: false,
      closeAfter: 0n,
    });
    // It never closes the deal, so the evaluation deadline stays at the deal's length.
    expect(steps.file).toMatchObject({ evaluationDeadline: (NOW + 365n * day).toString() });

    const evenly = await manager(...base, "--unlock-schedule", "90:25,360:100", "--unlock-evenly", "--close-when-done");
    expect(decodeAbiParameters(timeUnlock, evenly.file!.evaluatorConfig as Hex)[0]).toMatchObject({ linear: true, closeAfter: 360n * day });

    for (const [bad, message] of [
      [["--unlock-schedule", "90:25", "--unlock-days", "60"], /choose one/],
      [["--unlock-schedule", "90:25", "--reward-share", "50"], /leave --reward-share out/],
      [["--unlock-schedule", "180:50,90:25"], /later than the one before/],
      [["--unlock-schedule", "90:50,180:25"], /never falls/],
      [["--unlock-schedule", "90:150"], /percentage from 0 to 100/],
      [["--unlock-schedule", "90"], /days:percent pairs/],
      [["--unlock-days", "60", "--unlock-evenly"], /--unlock-evenly is for --unlock-schedule/],
      [["--unlock-days", "60", "--close-when-done", "--close-after-days", "90"], /choose one/],
      [["--unlock-days", "0"], /above zero/],
      [["--unlock-days", "-5"], /above zero/],
    ] as const) {
      const refused = await manager(...base, ...bad);
      expect(refused.run.code, bad.join(" ")).toBe(1);
      expect(refused.run.stderr).toMatch(message);
    }
  }, 60_000);

  it("fixed (F13): a number is a plain number, in range: no sign, no exponent, no hex", async () => {
    const base = ["--rewards-limit", "1000", "--execution-delay", "43200", "--unlock-days", "60"];
    const with_ = (flag: string, value: string) => {
      const rest = [...base];
      const at = rest.indexOf(flag);
      if (at >= 0) rest.splice(at, 2);
      return manager(...rest, `${flag}=${value}`);
    };
    for (const [flag, value, message] of [
      ["--rewards-limit", "-5", /plain number/],
      ["--approve-within", "-3", /number of days above zero/],
      ["--approve-within", "0", /number of days above zero/],
      ["--deal-length", "1e3", /number of days above zero/],
      ["--reward-pool", "250", /percentage from 0 to 100/],
      ["--execution-delay", "0x10", /whole number/],
      ["--unlock-days", "0x10", /number of days above zero/],
      ["--holder-fee-share", "65535", /at most 5000/],
      ["--invest-tolerance", "1001", /at most 1000/],
      ["--claim-delay", "-1", /whole number/],
      ["--agents-limit", "-1", /whole number/],
      ["--minimal-stake", "1.5", /whole number/],
      ["--funding", "-1", /plain number/],
      ["--funding", "1e3", /plain number/],
      ["--evaluate-after", "0", /number of days above zero/],
    ] as const) {
      const refused = await with_(flag, value);
      expect(refused.run.code, `${flag}=${value}`).toBe(1);
      expect(refused.run.stderr, `${flag}=${value}`).toMatch(message);
    }

    // No challenge window at all is a term a deal can have, and is said aloud.
    const none = await with_("--claim-delay", "0");
    expect(none.run.code).toBe(0);
    expect(none.run.stderr).toMatch(/leaves no challenge window/);
    expect(none.config).toMatchObject({ rewards: { claimDelay: 0n } });
  }, 60_000);
});

// ─── token commit ────────────────────────────────────────────────────────────

describe("AUDIT token commit", () => {
  const LOCKED = 1_500_000_000n * 10n ** 18n;

  it("ok: the two transactions are the right ones, with the allowance at exactly what is still locked", async () => {
    const run = await cli(["token", "commit", A.token, "--proxy", A.proxy, "--recipient", A.dev0, "--module", A.module], {
      scenario: "commit",
      scenarioArgs: { factory: A.module, owner: A.dev0 },
    });
    expect(run.code).toBe(0);
    const { transactions } = JSON.parse(run.stdout) as { transactions: { to: Address; data: Hex; value: string; chainId: number }[] };
    expect(transactions).toHaveLength(2);
    expect(transactions.map((t) => [t.to, t.value, t.chainId])).toEqual([
      [BASE_MAINNET.dopplerFees, "0", 8453],
      [A.token, "0", 8453],
    ]);
    const rights = decodeFunctionData({ abi: dopplerFeesAbi, data: transactions[0]!.data });
    expect(rights.functionName).toBe("updateBeneficiary");
    expect(rights.args![1]).toBe(A.proxy);
    expect(decodeFunctionData({ abi: erc20Abi, data: transactions[1]!.data })).toMatchObject({ functionName: "approve", args: [A.proxy, LOCKED] });
    // The builder code is behind the call, once, and the call reads the same without it.
    for (const t of transactions) {
      expect(readBuilderCodes(t.data)).toEqual([DAC_CLOUD_BUILDER_CODE]);
      expect(t.data.endsWith(SUFFIX)).toBe(true);
      expect(t.data.slice(0, -SUFFIX.length).endsWith(SUFFIX)).toBe(false);
    }
    expect(decodeFunctionData({ abi: erc20Abi, data: transactions[1]!.data.slice(0, -SUFFIX.length) as Hex }).args).toEqual([A.proxy, LOCKED]);
  });

  it("fixed (F14): the module has to be named, and the proxy has to be its own, before anything is printed", async () => {
    const unnamed = await cli(["token", "commit", A.token, "--proxy", A.proxy, "--recipient", A.dev0], { scenario: "commit" });
    expect(unnamed.code).toBe(1);
    expect(unnamed.stdout).toBe("");
    expect(unnamed.stderr).toMatch(/required option '--module/);

    // A proxy that only a made-up factory vouches for.
    const madeUp = await cli(["token", "commit", A.token, "--proxy", A.proxy, "--recipient", A.dev0, "--module", A.module], {
      scenario: "commit",
      scenarioArgs: { owner: A.dev0 },
    });
    expect(madeUp.code).toBe(1);
    expect(madeUp.stdout).toBe("");
    expect(madeUp.stderr).toMatch(/was made by .*, not by/);
  });

  it("fixed (F14b): the fee rights do not move to a proxy somebody else owns, unless that is said to be meant", async () => {
    const args = ["token", "commit", A.token, "--proxy", A.proxy, "--recipient", A.dev0, "--module", A.module];
    // A genuine proxy of the real module, owned by somebody else.
    const run = await cli([...args, "--send"], { scenario: "commit", scenarioArgs: { factory: A.module }, env: { PRIVATE_KEY: DEV_KEY } });
    expect(run.code).toBe(1);
    expect(run.sent).toHaveLength(0);
    expect(run.stderr).toMatch(new RegExp(`is owned by ${A.mallory}, not by ${A.dev0}`));
    expect(run.stderr).toMatch(/--owner/);
    // Printed for somebody else to send, it is refused the same.
    expect((await cli(args, { scenario: "commit", scenarioArgs: { factory: A.module } })).stdout).toBe("");

    // Meant: the owner is named.
    const meant = await cli([...args, "--owner", A.mallory, "--send"], { scenario: "commit", scenarioArgs: { factory: A.module }, env: { PRIVATE_KEY: DEV_KEY } });
    expect(meant.code).toBe(0);
    expect(meant.sent).toHaveLength(2);
    expect(getAddress(parseTransaction(meant.sent[0]!).to!)).toBe(BASE_MAINNET.dopplerFees);
  });
});

// ─── claim ───────────────────────────────────────────────────────────────────

describe("AUDIT claim --send and prepared claims", () => {
  // Seven epochs of sixteen tokens each: 112 claims for one holder.
  const tokens = Array.from({ length: 16 }, (_, n) => getAddress(`0x${(0xc0de00 + n).toString(16).padStart(40, "0")}`));
  const files: EpochFile[] = Array.from({ length: 7 }, (_, k) => {
    const allocations = tokens.map((token) => ({ account: A.dev0, token, amount: BigInt(k + 1) }));
    return {
      version: 1,
      chainId: 8453,
      rewards: A.rewards,
      index: A.vault,
      fromBlock: String(100 + k * 100),
      toBlock: String(199 + k * 100),
      windowStart: 1,
      windowEnd: 2,
      excluded: [],
      totals: tokens.map((token) => ({ token, total: String(k + 1) })),
      holders: 1,
      totalWeight: "1",
      root: buildTree(allocations).root as Hex,
      allocations: allocations.map((a) => ({ ...a, amount: a.amount.toString() })),
      uri: "",
    };
  });
  const paths = files.map((file, k) => {
    const path = join(WORK, `epoch-${k}.json`);
    writeFileSync(path, JSON.stringify(file));
    return path;
  });
  const epochs = files.map((f) => ({ root: f.root, fromBlock: f.fromBlock, toBlock: f.toBlock, tokens }));
  const claimsOf = (raw: Hex) => {
    const tx = parseTransaction(raw);
    expect(getAddress(tx.to!)).toBe(A.rewards);
    expect(tx.value ?? 0n).toBe(0n);
    expect(tx.chainId).toBe(8453);
    expect(readBuilderCodes(tx.data!)).toEqual([DAC_CLOUD_BUILDER_CODE]);
    return decodeFunctionData({ abi: rewardsAbi, data: tx.data! }).args[0] as readonly { epochId: bigint; account: Address; token: Address }[];
  };

  it("ok: a hundred claims a transaction, to the contract the user named, each for the holder", async () => {
    const run = await cli(["claim", A.dev0, "--rewards", A.rewards, "--send", "--file", ...paths], {
      scenario: "claims",
      scenarioArgs: { epochs },
      env: { PRIVATE_KEY: DEV_KEY },
    });
    expect(run.code).toBe(0);
    expect(run.sent.map((raw) => claimsOf(raw).length)).toEqual([100, 12]);
    expect(run.sent.flatMap((raw) => claimsOf(raw)).every((c) => c.account === A.dev0)).toBe(true);
  });

  it("ok: a token that refuses is left out one claim at a time, the rest is sent, and the exit code says so", async () => {
    const refuses = tokens[3]!;
    const run = await cli(["claim", A.dev0, "--rewards", A.rewards, "--send", "--file", ...paths], {
      scenario: "claims",
      scenarioArgs: { epochs, refuses },
      env: { PRIVATE_KEY: DEV_KEY },
    });
    expect(run.code).toBe(1);
    const sent = run.sent.flatMap((raw) => claimsOf(raw));
    expect(sent).toHaveLength(112 - 7);
    expect(sent.some((c) => c.token === refuses)).toBe(false);
    expect(run.stderr.match(/left out: epoch/g)).toHaveLength(7);
  });

  it("ok: without --send the same claims are printed, a hundred to a transaction, for the contract named", async () => {
    const run = await cli(["claim", A.dev0, "--rewards", A.rewards, "--file", ...paths], { scenario: "claims", scenarioArgs: { epochs } });
    expect(run.code).toBe(0);
    const printed = JSON.parse(run.stdout.slice(run.stdout.indexOf("{\n"))) as {
      transaction: { to: Address; data: Hex };
      transactions: { to: Address; data: Hex; value: string; chainId: number; claims: number }[];
    };
    expect(printed.transactions.map((t) => [t.to, t.value, t.chainId, t.claims])).toEqual([
      [A.rewards, "0", 8453, 100],
      [A.rewards, "0", 8453, 12],
    ]);
    expect(printed.transaction).toEqual(printed.transactions[0]);
    expect(run.sent).toHaveLength(0);
  });

  it("ok: --dry prints the proposal for the deal named; the suffix changes nothing a contract reads", async () => {
    const run = await cli(["propose", "transfer-proxy", A.elsewhere, "--deal", A.deal, "--dry"], { scenario: "vote" });
    expect(run.code).toBe(0);
    const printed = JSON.parse(run.stdout) as { to: Address; data: Hex; params: { typ: Hex; target: Address } };
    expect(printed.to).toBe(A.deal);
    const withSuffix = decodeFunctionData({ abi: dealAbi, data: printed.data });
    const without = decodeFunctionData({ abi: dealAbi, data: printed.data.slice(0, -SUFFIX.length) as Hex });
    expect(withSuffix).toEqual(without);
    expect(withSuffix.functionName).toBe("createStakedAgentProposal");
    expect((withSuffix.args![0] as { target: Address }).target).toBe(A.elsewhere);
    expect(run.sent).toHaveLength(0);
  });
});

// ─── epoch upload ────────────────────────────────────────────────────────────

describe("AUDIT epoch upload", () => {
  const allocations = [{ account: A.dev0, token: A.token, amount: 5n }];
  const file: EpochFile = {
    version: 1,
    chainId: 8453,
    rewards: A.rewards,
    index: A.vault,
    fromBlock: "1",
    toBlock: "2",
    windowStart: 1,
    windowEnd: 2,
    excluded: [],
    totals: [{ token: A.token, total: "5" }],
    holders: 1,
    totalWeight: "1",
    root: buildTree(allocations).root as Hex,
    allocations: [{ account: A.dev0, token: A.token, amount: "5" }],
    uri: "",
  };
  const path = join(WORK, "upload.json");
  writeFileSync(path, JSON.stringify(file));

  it.each(["http://api.example.com", "http://localhost.evil.example", "http://127.0.0.1.evil.example:8080", "ftp://api.example.com"])(
    "ok: the upload secret is not sent to %s",
    async (api) => {
      const run = await cli(["epoch", "upload", path, "--api", api], { scenario: "noEpochs", env: { UPLOAD_TOKEN: "an-upload-secret-of-the-operator" } });
      expect(run.code).toBe(1);
      expect(run.stderr).toMatch(/refusing to send UPLOAD_TOKEN/);
      expect(run.rpc.filter((r) => r.http || (r as { refused?: string }).refused)).toHaveLength(0);
      expect(run.stdout + run.stderr).not.toContain("an-upload-secret-of-the-operator");
    },
  );
});

// ─── epoch verify ────────────────────────────────────────────────────────────

describe("AUDIT epoch verify", async () => {
  // Epoch files built by the library from the same fake chain the CLI will be shown (scenarios.mjs, `verify`).
  const { buildEpoch } = await import("@dac-cloud/bankr-index-core");
  const scenarios = (await import("./scenarios.mjs" as string)) as {
    VERIFY: Record<"index" | "alice" | "bob" | "carol" | "proposal" | "otherRewards" | "rewards" | "deal", Address>;
    verifyChain: () => { client: () => never; loadTransfers: never };
  };
  const V = scenarios.VERIFY;
  const USDC = BASE_MAINNET.usdc;
  const build = (over: { rewards?: Address; exclude?: Address[] } = {}) => {
    const chain = scenarios.verifyChain();
    return buildEpoch({
      client: chain.client(),
      rewards: over.rewards ?? V.rewards,
      loadTransfers: chain.loadTransfers,
      totals: [{ token: USDC, total: 1_000n }],
      toBlock: 10_199n,
      exclude: over.exclude,
      uri: "https://api.example/epochs/{root}",
    });
  };
  const write = (name: string, file: EpochFile) => {
    const path = join(WORK, name);
    writeFileSync(path, JSON.stringify(file));
    return path;
  };
  const honest = await build();
  const withoutBob = await build({ exclude: [V.bob] }); // consistent with itself, and pays BOB nothing
  const forOther = await build({ rewards: V.otherRewards });
  const honestPath = write("verify-honest.json", honest);
  const withoutBobPath = write("verify-without-bob.json", withoutBob);
  const forOtherPath = write("verify-other.json", forOther);
  // The fake chain's epochs are a hundred seconds long: an epoch that short is accepted here by saying so.
  const run = (args: string[], scenarioArgs: unknown = {}, closeStdout = false) =>
    cli(["--from-block", "0", "epoch", "verify", "--min-length", "60", ...args], { scenario: "verify", scenarioArgs, closeStdout });

  it("ok: VERIFIED and 0 for the right file; NOT VERIFIED and 1 for one that leaves a holder out; 1 without a deal", async () => {
    const good = await run([honestPath, "--deal", V.deal]);
    expect(good.stdout).toMatch(/\nVERIFIED\n$/);
    expect(good.code).toBe(0);

    const bad = await run([withoutBobPath, "--deal", V.deal]);
    expect(bad.stdout).toContain(`left out beyond the deal's rules: ${V.bob}`);
    expect(bad.stdout).toMatch(/\nNOT VERIFIED\n$/);
    expect(bad.code).toBe(1);

    const unnamed = await run([honestPath]);
    expect(unnamed.code).toBe(1);
    expect(unnamed.stderr).toMatch(/say which deal/);

    // What the verdict does not judge is shown beside it: the epoch's length, the budget it carries, who it pays most.
    expect(good.stdout).toMatch(/covers 1m 40s|covers 100s|covers 1 min/);
    expect(good.stdout).toMatch(/sets aside .* 0\.1% of the budget there is now|sets aside/);
    expect(good.stdout).toContain(`to ${V.alice}`);
  });

  it("an epoch of a hundred seconds is not taken for one, unless whoever verifies says so", async () => {
    const short = await cli(["--from-block", "0", "epoch", "verify", honestPath, "--deal", V.deal], { scenario: "verify" });
    expect(short.stdout).toMatch(/PROBLEM: the epoch covers 100 s, less than the 3600 s/);
    expect(short.stdout).toMatch(/\nNOT VERIFIED\n$/);
    expect(short.code).toBe(1);
  });

  it("ok: a published epoch is held to the contract's record, a proposal to its own terms", async () => {
    const published = { root: honest.root, fromBlock: honest.fromBlock, toBlock: honest.toBlock, tokens: [USDC] };
    expect((await run([honestPath, "--deal", V.deal], { published: { ...published, totals: ["1000"] } })).code).toBe(0);
    const otherTotals = await run([honestPath, "--deal", V.deal], { published: { ...published, totals: ["999"] } });
    expect(otherTotals.stdout).toMatch(/set other totals aside/);
    expect(otherTotals.code).toBe(1);

    const proposal = { ...published, totals: ["1000"], uri: honest.uri };
    expect((await run([honestPath, "--deal", V.deal, "--proposal", "5"], { proposal })).code).toBe(0);
    const otherRange = await run([honestPath, "--deal", V.deal, "--proposal", "5"], { proposal: { ...proposal, toBlock: "10198" } });
    expect(otherRange.stdout).toMatch(/proposal 5 is for blocks/);
    expect(otherRange.code).toBe(1);
  });

  it("fixed (F11): NOT VERIFIED exits 1 whether or not anybody still reads (`… epoch verify … | head -1` under pipefail)", async () => {
    const bad = await run([withoutBobPath, "--deal", V.deal], {}, true);
    expect(bad.code).toBe(1);
  });

  it("fixed (F16): --deal with --rewards have to belong together", async () => {
    // The deal's own rewards contract is V.rewards. The file, and the --rewards beside the deal, name another.
    const result = await run([forOtherPath, "--deal", V.deal, "--rewards", V.otherRewards]);
    expect(result.code).toBe(1);
    expect(result.stdout).not.toMatch(/VERIFIED/);
    expect(result.stderr).toContain(`${V.otherRewards} is not the rewards contract of deal ${V.deal}: that is ${V.rewards}`);
    // Named together and belonging together, as before.
    expect((await run([honestPath, "--deal", V.deal, "--rewards", V.rewards])).code).toBe(0);
  });

  it("fixed (F17): a proposal that would publish another link than the file's does not verify", async () => {
    const proposal = { root: honest.root, fromBlock: honest.fromBlock, toBlock: honest.toBlock, tokens: [USDC], totals: ["1000"], uri: "https://evil.example/claim-your-rewards" };
    const result = await run([honestPath, "--deal", V.deal, "--proposal", "5"], { proposal });
    expect(result.stdout).toMatch(/PROBLEM: proposal 5 would publish the link "https:\/\/evil\.example\/claim-your-rewards", the file states/);
    expect(result.stdout).toMatch(/\nNOT VERIFIED\n$/);
    expect(result.code).toBe(1);
  });
});
