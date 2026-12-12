#!/usr/bin/env -S npx tsx
import { readFileSync, writeFileSync } from "node:fs";
import { Command } from "commander";
import {
  createPublicClient,
  createWalletClient,
  encodeFunctionData,
  erc20Abi,
  formatUnits,
  getAddress,
  http,
  keccak256,
  parseEventLogs,
  parseUnits,
  toHex,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { base } from "viem/chains";
import {
  accountEntries,
  auctionAbi,
  auctionRefusal,
  BASE_MAINNET,
  buildEpoch,
  chainNow,
  checkEpochFile,
  claimTransaction,
  commitTransactions,
  curveBps,
  curveReaches,
  CURVES,
  dacAbi,
  dealAbi,
  dealFile,
  dacMessages,
  dacVoteTimes,
  dealListing,
  decodeEpochProposal,
  DELAYED_PROPOSALS,
  describeProposal,
  dopplerTokenAbi,
  encodeAttachConfig,
  encodeCreateConfig,
  encodeCreateProposal,
  encodeClaim,
  encodeIndexPerformanceConfig,
  encodeTimeUnlockConfig,
  encodeTokenDealConfig,
  encodeTokenV4DealConfig,
  EVALUATOR_KIND,
  agentStake,
  dealProposalAbi,
  explainRevert,
  feeProxyAbi,
  feeSplitterAbi,
  fillerAbi,
  fetchTransfersAlchemy,
  fetchTransfersLogs,
  findBlockByTimestamp,
  hideUrl,
  isThisModule,
  hookAbi,
  indexEvaluatorAbi,
  largestPayees,
  payeesFrom,
  lensAbi,
  moduleAbi,
  MAX_UNPAID_SHARE,
  MIN_EPOCH_SECONDS,
  payableBatches,
  plainText,
  KERNEL_PROPOSAL,
  PROPOSAL,
  proposalAbi,
  proposals,
  quoteListed,
  readEpochs,
  readFeeShare,
  readProxy,
  readTokenPool,
  readVesting,
  releaseTransaction,
  rawProposalFile,
  rebalancerAbi,
  rebuildEpoch,
  recomputeEpoch,
  REF_TIERS,
  rewardsAbi,
  settled,
  signUpload,
  statusOf,
  timeUnlockAbi,
  tokenDealAbi,
  TRANCHE_ENDS,
  vaultAbi,
  vaultBookAbi,
  withBuilderCodes,
  type ClaimInput,
  type DealKind,
  type EpochFile,
  type GovernanceTerms,
  type UnlockPoint,
  type ProposalParams,
} from "@dac-cloud/bankr-index-core";

// A word too many is an error, never something to pass over: `proposal vote
// <deal> <id> false` would otherwise drop the `false` and vote for. Set before
// any command is defined, so that every one of them inherits it.
const program = new Command()
  .allowExcessArguments(false)
  .name("bnkr-index")
  .description("Tooling for DAC-governed Bankr indexes and the tokens paired with them: inspect, hand over, build reward epochs, propose, claim.")
  .option("--rpc <url>", "Base RPC URL (default: $BASE_RPC_URL)")
  .option("--source <kind>", "where transfer history comes from: alchemy | logs (default: by RPC host)")
  .option("--from-block <n>", "with --source logs: first block to scan (default: the token's creation block)");

/*//////////////////////////////////////////////////////////////
                              PLUMBING
//////////////////////////////////////////////////////////////*/

// `bnkr-index ... | head` closes the pipe before everything is written. That is
// the reader having seen enough, not an error to print a stack trace for. It
// is no verdict either: a command that decides or sends something is a
// failure until it has finished (see `deciding`), whoever is still reading.
let flagged = false;
process.stdout.on("error", (error: NodeJS.ErrnoException) => {
  if (error.code === "EPIPE") process.exit(typeof process.exitCode === "number" ? process.exitCode : 0);
  throw error;
});

/**
 * Called by a command whose exit code is its answer (a verdict, a transaction
 * sent): from here it has failed unless it runs to its end without a word of
 * failure. Without this, `epoch verify ... | head -1` reported success for a
 * file that did not verify, because the reader had gone.
 */
function deciding(): void {
  process.exitCode = 1;
}
/** The command ran to its end, and the answer is no. */
function failed(): void {
  flagged = true;
  process.exitCode = 1;
}

function rpcUrl(): string {
  // Trimmed: a variable from a file with Windows line ends carries a carriage return.
  const url = (program.opts().rpc ?? process.env.BASE_RPC_URL ?? process.env.RPC_URL)?.trim();
  if (!url) throw new Error("no RPC: pass --rpc or set BASE_RPC_URL");
  return url;
}

// Reads of old blocks can take a while on an archive node, and longer through a local fork of one.
const transport = () => http(rpcUrl(), { timeout: 60_000 });

function publicClient(): PublicClient {
  return createPublicClient({ chain: base, transport: transport() }) as PublicClient;
}

function wallet() {
  // Trimmed, as the RPC URL is: a key pasted with a line end is the same key.
  const key = process.env.PRIVATE_KEY?.trim();
  if (!key) throw new Error("set PRIVATE_KEY to send transactions");
  const account = privateKeyToAccount(key as Hex);
  return { account, client: createWalletClient({ account, chain: base, transport: transport() }) };
}

/**
 * `headroom`: gas to carry beyond the node's estimate, in percent. For calls
 * whose cost moves from block to block with what they read (Bankr's
 * rebalancer walks price samples and pools): an estimate taken a block
 * earlier is then a limit a little too low, and the transaction runs out.
 */
async function send(to: Address, call: Hex, what: string, headroom = 0): Promise<Hex> {
  deciding();
  const { account, client } = wallet();
  const reader = publicClient();
  // A call to an address without code succeeds and does nothing: a mistyped
  // address would otherwise be reported as a success.
  if (!(await reader.getCode({ address: to }))) throw new Error(`${to} is not a contract`);
  // Every transaction this CLI sends ends in DAC.cloud's Base Builder Code.
  // It is put on here, in the one place they all pass, and the dry run and
  // the gas estimate see the transaction as it will be sent.
  const data = withBuilderCodes(call);
  // A dry run first: a revert shows its reason before any gas is spent.
  await reader.call({ account: account.address, to, data });
  const gas = headroom === 0 ? undefined : ((await reader.estimateGas({ account: account.address, to, data })) * BigInt(100 + headroom)) / 100n;
  const hash = await client.sendTransaction({ to, data, gas });
  const receipt = await reader.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`${what} reverted in ${hash}`);
  console.log(`${what}: ${hash} (block ${receipt.blockNumber}, gas ${receipt.gasUsed})`);
  return hash;
}

/** When a token came to exist: an index states it, a Doppler token's vesting starts at its launch. */
async function createdAt(client: PublicClient, token: Address): Promise<bigint | undefined> {
  try {
    return BigInt(await client.readContract({ address: token, abi: vaultAbi, functionName: "createdAt" }));
  } catch {}
  try {
    return await client.readContract({ address: token, abi: dopplerTokenAbi, functionName: "vestingStart" });
  } catch {}
  return undefined;
}

/**
 * The first block at which `account` has code, found by bisection over
 * historical state (an archive node, as the logs need anyway). Undefined if it
 * has none at `atBlock`.
 */
async function deployedIn(client: PublicClient, account: Address, atBlock: bigint): Promise<bigint | undefined> {
  const hasCode = async (blockNumber: bigint) => ((await client.getCode({ address: account, blockNumber })) ?? "0x") !== "0x";
  if (!(await hasCode(atBlock))) return undefined;
  let lo = 0n;
  let hi = atBlock;
  while (lo < hi) {
    const mid = (lo + hi) / 2n;
    if (await hasCode(mid)) hi = mid;
    else lo = mid + 1n;
  }
  return lo;
}

/** A token's transfer history up to a block, from Alchemy or from plain logs. */
function transferLoader(client: PublicClient) {
  const opts = program.opts();
  const kind: string = opts.source ?? (rpcUrl().includes("alchemy.com") ? "alchemy" : "logs");
  if (kind !== "alchemy" && kind !== "logs") throw new Error(`unknown --source ${kind}`);

  // A wrapped token says nothing about its age; it is never older than the
  // token it wraps, which is always loaded first.
  let lastStart: bigint | undefined;

  return async (token: Address, toBlock: bigint) => {
    if (kind === "alchemy") return fetchTransfersAlchemy(rpcUrl(), token, toBlock);
    let fromBlock: bigint | undefined = opts.fromBlock ? wholeNumber(opts.fromBlock, "--from-block") : undefined;
    if (fromBlock === undefined) {
      const created = await createdAt(client, token);
      fromBlock = created !== undefined ? await findBlockByTimestamp(client, created) : lastStart;
    }
    // Neither (a Launch v4 token, say): the block its contract was deployed in, where a launch also mints.
    if (fromBlock === undefined) fromBlock = await deployedIn(client, token, toBlock);
    if (fromBlock === undefined) throw new Error(`cannot tell when ${token} was created: pass --from-block`);
    lastStart = fromBlock;
    return fetchTransfersLogs(client, token, fromBlock, toBlock);
  };
}

/** Reads an epoch file and checks it against itself; throws with the reason if it is malformed or inconsistent. */
const readEpochFile = (path: string): EpochFile => checkEpochFile(JSON.parse(readFileSync(path, "utf8")));

/** Text a contract chose, made safe to print: control characters could rewrite what the terminal shows, and marks of direction what it seems to say. */
const printable = (text: string) => plainText(text).replace(/[\n\t\u2028\u2029]/g, " ").slice(0, 64);

async function tokenLabel(client: PublicClient, token: Address): Promise<{ symbol: string; decimals: number }> {
  const [symbol, decimals] = await Promise.all([
    client.readContract({ address: token, abi: erc20Abi, functionName: "symbol" }),
    client.readContract({ address: token, abi: erc20Abi, functionName: "decimals" }),
  ]);
  return { symbol: printable(symbol), decimals };
}

const MODES = ["Off", "Manual", "Auto"];
/** Bankr's PlanStatus. */
const PLAN_STATUSES = ["none", "NOTICE", "ACTIVE", "FROZEN", "completed", "expired", "cancelled", "loss-stopped"];

/**
 * A plan still running on the index (in its notice period, active or frozen),
 * whoever proposed it. A deal that takes the index over inherits it: it goes on
 * in the deal's name until the deal's agents or the DAC cancel it.
 */
async function printPlan(client: PublicClient, vault: Address): Promise<void> {
  const plan = await client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "planOf", args: [vault] });
  if (plan.status < 1 || plan.status > 3) return;
  const at = (s: bigint) => new Date(Number(s) * 1000).toISOString().slice(0, 16) + "Z";
  console.log(
    `  plan              #${plan.id} ${PLAN_STATUSES[plan.status]}${plan.isAuto ? " (automatic)" : ""}, from ${at(plan.startAt)} until ${at(plan.expiresAt)}, ` +
      `loss budget ${plan.lossBudgetBps} bps: it runs under whoever holds the index until cancelled`,
  );
}
const STATUSES = ["PENDING", "ACTIVE", "RECLAIMED", "ENDED"];
const ZERO = "0x0000000000000000000000000000000000000000";

const percent = (wad: bigint) => `${formatUnits(wad * 100n, 18)}%`;
const date = (unix: number) => new Date(unix * 1000).toISOString().slice(0, 16).replace("T", " ") + "Z";

/** A token deal has a `token`; an index deal does not. */
async function isTokenDeal(client: PublicClient, deal: Address): Promise<boolean> {
  try {
    await client.readContract({ address: deal, abi: tokenDealAbi, functionName: "token" });
    return true;
  } catch {
    return false;
  }
}

/**
 * Says which DAC the deal belongs to and whether that DAC lists it. Anybody can
 * have a deal contract of this module made that names any DAC, so this is the
 * line to read before handing an index or a proxy to a deal.
 */
/**
 * Which module's factory made a deal, by its DAC's own record, in words: this
 * module as deployed on Base, or another address. Another address is another
 * deployment of this module (a fork, a test) or another module altogether,
 * and what the deal then does is that code's to say, not this tool's.
 */
function madeBy(module: Address | undefined): string {
  if (module === undefined) return "its DAC's record does not say which module made it";
  return isThisModule(module)
    ? `${module}, the Bankr index module deployed on Base`
    : `${module}, which is NOT the Bankr index module deployed on Base (${BASE_MAINNET.module})`;
}

async function printListing(client: PublicClient, deal: Address, expectedDac?: string): Promise<void> {
  const { dac, dealId, listed, module } = await dealListing(client, deal);
  console.log(
    listed
      ? `  DAC               ${dac}  (lists this deal as number ${dealId})`
      : `  DAC               ${dac}  DOES NOT LIST THIS DEAL: hand nothing to it`,
  );
  if (listed) console.log(`  made by           ${madeBy(module)}`);
  if (expectedDac && getAddress(expectedDac) !== getAddress(dac)) {
    throw new Error(`this deal belongs to DAC ${dac}, not to ${getAddress(expectedDac)}`);
  }
  if (!listed) failed();
}

/** How the deal holds its agents in check: the wait before execution, and whether its roles can move. */
async function printGovernance(client: PublicClient, deal: Address, what: "index roles" | "fee proxy"): Promise<void> {
  const read = { address: deal, abi: dealAbi } as const;
  const [delay, locked] = await Promise.all([
    client.readContract({ ...read, functionName: "executionDelay" }),
    client.readContract({ ...read, functionName: "rolesLocked" }),
  ]);
  const proxy = what === "fee proxy";
  console.log(
    locked
      ? `  ${what.padEnd(17)} LOCKED: nobody can hand ${proxy ? "it" : "them"} on; ${proxy ? "it goes" : "they go"} back where ${proxy ? "it" : "they"} came from once the deal is closed`
      : `  ${what.padEnd(17)} can be handed on by the DAC, or by the agents, whose proposal waits ${duration(Number(delay))} after the vote`,
  );
}

const duration = (seconds: number): string =>
  seconds >= 86_400 && seconds % 86_400 === 0
    ? `${seconds / 86_400}d`
    : seconds >= 3_600 && seconds % 3_600 === 0
      ? `${seconds / 3_600}h`
      : `${seconds}s`;

async function printRewards(client: PublicClient, rewards: Address, tokens: Address[]): Promise<void> {
  const rewardsRead = { address: rewards, abi: rewardsAbi } as const;
  const [claimDelay, nextFromBlock] = await Promise.all([
    client.readContract({ ...rewardsRead, functionName: "claimDelay" }),
    client.readContract({ ...rewardsRead, functionName: "nextFromBlock" }),
  ]);
  console.log(`rewards ${rewards}`);
  console.log(`  challenge window  ${claimDelay}s; next epoch starts at block ${nextFromBlock}`);
  console.log("  budget (not yet in any epoch)");
  for (const token of tokens) {
    const [budget, label] = await Promise.all([
      client.readContract({ ...rewardsRead, functionName: "budget", args: [token] }),
      tokenLabel(client, token),
    ]);
    console.log(`    ${label.symbol.padEnd(8)} ${formatUnits(budget, label.decimals)}`);
  }

  const now = await chainNow(client);
  for (const e of await readEpochs(client, rewards)) {
    console.log(`  epoch ${e.epochId}  blocks ${e.fromBlock}..${e.toBlock}  ${statusOf(e, now)}  ${e.root}`);
  }
}

/** Whether a Launch v4 token's quote is one Bankr lists. Another one is a contract of the launcher's choosing. */
async function printQuoteListing(client: PublicClient, quote: Address): Promise<void> {
  const listed = await quoteListed(client, quote);
  if (listed === false) {
    console.log("                    NOT on Bankr's list of quotes: a contract the launcher chose. Fees paid in it are worth what it is worth,");
    console.log("                    and it decides itself whether it can be moved: look at it before voting for a deal on this token");
  } else if (listed === undefined) {
    console.log("                    (Bankr's settings could not say whether it lists this quote)");
  }
}

async function printTokenDeal(client: PublicClient, deal: Address, extraTokens: Address[], expectedDac?: string): Promise<void> {
  const read = { address: deal, abi: tokenDealAbi } as const;
  const [status, token, proxy, feeShare, recipient, wrapped, dac, rewards, holderShare, pendingPool, promised] = await Promise.all([
    client.readContract({ ...read, functionName: "status" }),
    client.readContract({ ...read, functionName: "token" }),
    client.readContract({ ...read, functionName: "proxy" }),
    client.readContract({ ...read, functionName: "feeShare" }),
    client.readContract({ ...read, functionName: "vestingRecipient" }),
    client.readContract({ ...read, functionName: "wrappedToken" }),
    client.readContract({ ...read, functionName: "dac" }),
    client.readContract({ ...read, functionName: "rewards" }),
    client.readContract({ ...read, functionName: "holderFeeShareBps" }),
    client.readContract({ ...read, functionName: "pendingPool" }),
    client.readContract({ ...read, functionName: "vestingLocked" }),
  ]);
  const [owner, label, pool] = await Promise.all([
    client.readContract({ address: proxy, abi: feeProxyAbi, functionName: "owner" }),
    tokenLabel(client, token),
    readTokenPool(client, token),
  ]);
  const v4 = pool.kind === "bankr";
  // A Doppler deal names the index its token is paired with; a Launch v4 deal the quote it asked for, or zero for any.
  const [held, paired] = await Promise.all([
    readFeeShare(client, pool, proxy),
    client.readContract({ ...read, functionName: v4 ? "quote" : "index" }),
  ]);

  console.log(`token deal ${deal}  ${STATUSES[status] ?? status}`);
  await printListing(client, deal, expectedDac);
  console.log(`  token             ${label.symbol}  ${token}  (${v4 ? "launched through Bankr's own contracts, Launch v4" : "launched through Doppler"})`);
  if (v4) {
    console.log(`  quoted in         ${pool.quote}${paired === ZERO ? "  (the deal takes any quote)" : ""}`);
    await printQuoteListing(client, pool.quote);
    if (pool.takeover) console.log("  TAKEOVER          the launch allows a community takeover of its fees: the deal cannot be approved");
  } else {
    console.log(`  paired index      ${paired}`);
  }
  console.log(`  fee proxy         ${proxy}  (${owner === deal ? "owned by this deal" : `owned by ${owner}`})`);
  console.log(`  fee share         ${percent(held)} ${v4 ? "of the creators' fees" : ""} at the proxy, ${percent(feeShare)} promised`);
  if (recipient === ZERO) {
    const v = await readVesting(client, pool, proxy);
    console.log(`  vesting           ${formatUnits(v.locked, label.decimals)} locked at the proxy, ${formatUnits(v.available, label.decimals)} claimable now`);
  } else {
    const [locked, allowance, pullable] = await client.readContract({
      address: proxy,
      abi: feeProxyAbi,
      functionName: "vestingCover",
      args: [token, recipient],
    });
    const gap = locked > allowance ? `  NOT COVERED: ${formatUnits(locked - allowance, label.decimals)} of it has no allowance` : "";
    console.log(`  vesting           by allowance from ${recipient}${v4 ? ", once it has released its vest from Bankr's escrow" : ""}`);
    console.log(`                    ${formatUnits(locked, label.decimals)} locked, ${formatUnits(pullable, label.decimals)} ready to pull${gap}`);
  }
  console.log(`  vesting promised  ${formatUnits(promised, label.decimals)} still locked, at the least, when the DAC approves`);
  console.log(`  holder fee share  ${holderShare} bps`);
  console.log(`  treasury gets     ${wrapped === ZERO ? "the token as it is" : `the token wrapped as the DAC's main token ${wrapped}`}`);
  console.log(`  reward pool       ${formatUnits(pendingPool, 18)} MAIN unlocked, not yet moved to the budget`);
  await printGovernance(client, deal, "fee proxy");

  await printRewards(client, rewards, [...new Set([token, pool.quote, ...(wrapped === ZERO ? [] : [wrapped]), ...extraTokens])]);
}

/*//////////////////////////////////////////////////////////////
                               INSPECT
//////////////////////////////////////////////////////////////*/

program
  .command("index <vault>")
  .description("show a Bankr index: who controls it, its mode, fee terms, NAV and basket")
  .action(async (vaultArg: string) => {
    const client = publicClient();
    const vault = getAddress(vaultArg);
    const read = { address: vault, abi: vaultAbi } as const;
    const [name, symbol, components, rebalancer, pending, mode, feeBps, recipient, creatorShare, nav] = await Promise.all([
      client.readContract({ ...read, functionName: "name" }),
      client.readContract({ ...read, functionName: "symbol" }),
      client.readContract({ ...read, functionName: "components" }),
      client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "rebalancerOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "pendingRebalancerOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "modeOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.hook, abi: hookAbi, functionName: "feeBpsOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.feeSplitter, abi: feeSplitterAbi, functionName: "creatorRecipientOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.feeSplitter, abi: feeSplitterAbi, functionName: "creatorShareBpsOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.lens, abi: lensAbi, functionName: "navUsdE18", args: [vault] }),
    ]);

    console.log(`${printable(name)} (${printable(symbol)})  ${vault}`);
    console.log(`  rebalancer        ${rebalancer}${pending !== "0x0000000000000000000000000000000000000000" ? `  (offered to ${pending})` : ""}`);
    console.log(`  fee recipient     ${recipient}`);
    console.log(`  mode              ${MODES[mode.current.mode] ?? mode.current.mode}${mode.pendingEffectiveAt ? `  (-> ${MODES[mode.pending.mode]} at ${new Date(Number(mode.pendingEffectiveAt) * 1000).toISOString()})` : ""}`);
    console.log(`  index fee         ${feeBps} bps, creator share ${creatorShare} bps`);
    console.log(`  NAV               $${formatUnits(nav[0], 18)}  ($${formatUnits(nav[2], 18)} per share, ${formatUnits(nav[1], 18)} shares)`);
    // Bankr's lens leaves out an asset it has no fresh price for, and says that it did.
    if (!nav[3]) console.log("                    INCOMPLETE: at least one asset has no price just now and is not counted; the index is worth more than this");
    await printPlan(client, vault);
    console.log("  basket");
    for (const token of components) {
      const [weight, label] = await Promise.all([
        client.readContract({ ...read, functionName: "targetWeightBps", args: [token] }),
        tokenLabel(client, token),
      ]);
      console.log(`    ${label.symbol.padEnd(8)} ${String(weight).padStart(5)} bps  ${token}`);
    }
  });

program
  .command("deal <deal>")
  .description("show a deal: status, its index, the holders' budget and reward epochs")
  .option("--token <address...>", "extra reward tokens to show budgets for")
  .option("--dac <address>", "the DAC this deal should belong to; fails if it belongs to another")
  .action(async (dealArg: string, opts: { token?: string[]; dac?: string }) => {
    const client = publicClient();
    const deal = getAddress(dealArg);
    const extra = (opts.token ?? []).map((t) => getAddress(t));
    if (await isTokenDeal(client, deal)) return printTokenDeal(client, deal, extra, opts.dac);

    const read = { address: deal, abi: dealAbi } as const;
    const [status, vault, rewards, handoverFrom, feeShare, invested, pendingInvestment, pendingPool] = await Promise.all([
      client.readContract({ ...read, functionName: "status" }),
      client.readContract({ ...read, functionName: "vault" }),
      client.readContract({ ...read, functionName: "rewards" }),
      client.readContract({ ...read, functionName: "handoverFrom" }),
      client.readContract({ ...read, functionName: "holderFeeShareBps" }),
      client.readContract({ ...read, functionName: "investedShares" }),
      client.readContract({ ...read, functionName: "pendingInvestment" }),
      client.readContract({ ...read, functionName: "pendingPool" }),
    ]);

    console.log(`deal ${deal}  ${STATUSES[status] ?? status}`);
    await printListing(client, deal, opts.dac);
    console.log(`  index             ${vault}`);
    await printPlan(client, vault);
    console.log(`  handed over by    ${handoverFrom}`);
    // Bankr keeps the fee role apart from the index: it goes back to whoever held it, if that is somebody else.
    const feeFrom = await client.readContract({ ...read, functionName: "feeFrom" }).catch(() => ZERO as Address);
    if (feeFrom !== ZERO && getAddress(feeFrom) !== getAddress(handoverFrom)) console.log(`  fee role from     ${feeFrom}`);
    console.log(`  holder fee share  ${feeShare} bps`);
    // Where the roles are now: a deal that is not approved yet has only been offered them, and one that ended has given them back.
    const [rebalancerNow, offeredTo, recipientNow, tolerance] = await Promise.all([
      client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "rebalancerOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "pendingRebalancerOf", args: [vault] }),
      client.readContract({ address: BASE_MAINNET.feeSplitter, abi: feeSplitterAbi, functionName: "creatorRecipientOf", args: [vault] }),
      client.readContract({ ...read, functionName: "investToleranceBps" }),
    ]);
    const whose = (holder: Address) => (getAddress(holder) === deal ? "this deal" : holder);
    console.log(`  rebalancer now    ${whose(rebalancerNow)}${offeredTo !== ZERO ? `  (offered to ${whose(offeredTo)})` : ""}`);
    console.log(`  fee recipient now ${whose(recipientNow)}`);
    // What a manager deal asks of the index it takes over, when the DAC approves it.
    const asked = await Promise.all([
      client.readContract({ ...read, functionName: "requireFeeRecipient" }),
      client.readContract({ ...read, functionName: "expectedFeeBps" }),
      client.readContract({ ...read, functionName: "expectedCreatorShareBps" }),
    ]).catch(() => undefined);
    if (asked) {
      console.log(`  takes over        an index with a fee of ${asked[1]} bps and a creator share of ${asked[2]} bps, its basket as it was when the deal was written`);
      console.log(`                    ${asked[0] ? "and its creator fees: the deal has to be the fee recipient" : "WITHOUT its creator fees: they stay with whoever receives them"}`);
    }
    console.log(`  invests           the DAC's USDC at up to ${tolerance / 100}% from the index's value`);
    console.log(`  DAC shares held   ${formatUnits(invested, 18)}  (USDC still to invest: ${formatUnits(pendingInvestment, 6)})`);
    // The seed of an index the deal created is its sponsor's, and stays with the deal until somebody sends it on.
    const [seed, seedUnlockAt] = await Promise.all([
      client.readContract({ ...read, functionName: "seedShares" }),
      client.readContract({ ...read, functionName: "seedUnlockAt" }),
    ]);
    if (seed > 0n) {
      const locked = BigInt(await chainNow(client)) <= seedUnlockAt;
      console.log(
        `  sponsor's seed    ${formatUnits(seed, 18)} shares, held for ${handoverFrom}: ` +
          (locked ? `locked by Bankr until ${date(Number(seedUnlockAt))}` : `anyone can send them on (bnkr-index claim-seed ${deal})`),
      );
    }
    console.log(`  reward pool       ${formatUnits(pendingPool, 18)} MAIN unlocked, not yet moved to the budget`);
    await printGovernance(client, deal, "index roles");

    await printRewards(client, rewards, [BASE_MAINNET.usdc, BASE_MAINNET.weth, ...extra]);
  });

/*//////////////////////////////////////////////////////////////
                       TOKENS PAIRED WITH AN INDEX
//////////////////////////////////////////////////////////////*/

/*//////////////////////////////////////////////////////////////
                  DEAL FILES FOR THE DAC CORE CLI
//////////////////////////////////////////////////////////////*/

/** A time unlock: when how much unlocks, when it closes the deal, and where it stands now. */
async function printTimeUnlock(client: PublicClient, address: Address, schedule: readonly { elapsed: bigint; share: bigint }[]): Promise<void> {
  const read = { address, abi: timeUnlockAbi } as const;
  const [linear, cliff, closeAfter, start, closesAt, vested, unlocked] = await Promise.all([
    client.readContract({ ...read, functionName: "linear" }),
    client.readContract({ ...read, functionName: "cliff" }),
    client.readContract({ ...read, functionName: "closeAfter" }),
    client.readContract({ ...read, functionName: "start" }),
    client.readContract({ ...read, functionName: "closesAt" }),
    client.readContract({ ...read, functionName: "vested" }),
    client.readContract({ ...read, functionName: "unlocked" }),
  ]);
  const days = (seconds: bigint) => `${Number(seconds) / 86_400} days`;
  const when = (elapsed: bigint) => (start === 0n ? `${days(elapsed)} after the DAC's approval` : date(Number(start + elapsed)));
  console.log(`time unlock ${address}`);
  if (schedule.length === 0) console.log("  unlocks           nothing: it only closes the deal");
  else {
    console.log(`  unlocks           ${linear ? "evenly, from point to point" : "in steps, at each point"}${cliff > 0n ? `; nothing before ${when(cliff)}` : ""}`);
    for (const point of schedule) console.log(`                    ${percent(point.share).padStart(8)} of the deal's rewards by ${when(point.elapsed)}`);
  }
  console.log(
    `  closes the deal   ${closeAfter === 0n ? "never by itself: another evaluator has to, or every reward be converted" : closesAt !== 0n ? `from ${date(Number(closesAt))}` : when(closeAfter)}`,
  );
  if (start === 0n) {
    console.log("  clock             not started: the DAC has not approved the deal");
    return;
  }
  console.log(`  clock             started ${date(Number(start))}`);
  console.log(`  due by now        ${percent(vested)}, of which ${percent(unlocked)} has been handed to the kernel`);
  console.log(`  an evaluation now would unlock ${percent(vested - unlocked)} more`);
}

program
  .command("evaluator <evaluator>")
  .description("show one of the module's evaluators: its terms, where it stands, and what an evaluation would unlock at this moment")
  .option("--start", "take the start, where the DAC's approval could not (anyone can, once the deal is approved)")
  .action(async (arg: string, opts: { start?: boolean }) => {
    const client = publicClient();
    const address = getAddress(arg);
    const read = { address, abi: indexEvaluatorAbi } as const;
    // A time unlock states a schedule; the index evaluators do not.
    const schedule = await client.readContract({ address, abi: timeUnlockAbi, functionName: "schedule" }).catch(() => undefined);
    if (schedule) {
      if (opts.start) throw new Error("a time unlock takes no start: its clock is the DAC's approval of the deal");
      return printTimeUnlock(client, address, schedule);
    }
    if (opts.start) {
      await send(address, encodeFunctionData({ abi: indexEvaluatorAbi, functionName: "start" }), "start taken");
    }

    const [vault, hurdle, target, rewardShare, curve, startedAt, unlocked, closesAt, [measured, level]] = await Promise.all([
      client.readContract({ ...read, functionName: "vault" }),
      client.readContract({ ...read, functionName: "hurdle" }),
      client.readContract({ ...read, functionName: "target" }),
      client.readContract({ ...read, functionName: "rewardShare" }),
      client.readContract({ ...read, functionName: "curve" }),
      client.readContract({ ...read, functionName: "startedAt" }),
      client.readContract({ ...read, functionName: "unlocked" }),
      client.readContract({ ...read, functionName: "closesAt" }),
      client.readContract({ ...read, functionName: "level" }),
    ]);
    // The two kinds differ in what they wrote down at the start.
    const startPrice = await client.readContract({ ...read, functionName: "startPrice" }).catch(() => undefined);
    const basket = startPrice === undefined ? await client.readContract({ ...read, functionName: "basket" }) : undefined;
    const basketShares = basket ? await client.readContract({ ...read, functionName: "basketShares" }) : 0n;

    const one = 10n ** 18n;
    // To a hundredth of a percent: finer than that is rounding, not a gain.
    const gain = (value: bigint) => `${value >= one ? "+" : ""}${Number(formatUnits(value - one, 16)).toFixed(2)}%`;
    const closeAfter = await client.readContract({ ...read, functionName: "closeAfter" });
    const end =
      closesAt !== 0n
        ? `from ${date(Number(closesAt))}`
        : closeAfter === 0n
          ? "never by itself"
          : `${Number(closeAfter) / 86_400} days after the DAC's approval`;
    console.log(`${basket ? "starting-basket" : "index price"} evaluator ${address}`);
    console.log(`  unlocks           ${percent(rewardShare)} of the deal's rewards, from ${gain(hurdle)} to ${gain(target)}`);
    console.log(`  curve             ${curve.map((c) => formatUnits(c, 18)).join(", ")}  (coefficients, lowest power first)`);
    console.log(`  closes the deal   ${end}`);
    if (startedAt === 0n) {
      console.log("  start             not taken: the DAC has not approved the deal, or the index had no complete price when it did");
      console.log("                    (a starting basket also needs a share that somebody could redeem)");
      console.log("                    once it has, anyone can take it: bnkr-index evaluator <evaluator> --start");
      return;
    }
    console.log(`  index             ${vault}`);
    if (startPrice !== undefined) {
      console.log(`  start             ${date(Number(startedAt))}, at $${formatUnits(startPrice, 18)} a share`);
    } else {
      console.log(
        `  start             ${date(Number(startedAt))}, with the ${basket!.length} assets that ${formatUnits(basketShares, 18)} shares stood for`,
      );
    }
    if (!measured) {
      console.log("  level now         cannot be read: an asset it needs has no fresh price. An evaluation now would unlock nothing");
    } else {
      const due = await client.readContract({ ...read, functionName: "unlockedAt", args: [level] });
      console.log(`  level now         ${gain(level)} ${basket ? "against the starting basket" : "on the starting price"}`);
      console.log(
        due > unlocked
          ? `  evaluated now     ${percent(due - unlocked)} more of the deal's rewards would unlock`
          : "  evaluated now     nothing more would unlock",
      );
    }
    console.log(`  unlocked so far   ${percent(unlocked)}`);
  });

// A deal is created by the DAC.cloud tooling (`dac deal create <file>`), which
// knows the kernel's own deal kinds. For a module's kind it takes the terms
// already encoded. These commands write that file.

interface DealTermOptions {
  module: string;
  dac: string;
  name: string;
  description: string;
  executionDelay?: string;
  lockRoles?: boolean;
  rewardsLimit: string;
  rewardPool: string;
  approveWithin?: string;
  dealLength: string;
  evaluateAfter?: string;
  unlockDays?: string;
  unlockSchedule?: string;
  unlockEvenly?: boolean;
  unlockCliffDays: string;
  rewardShare?: string;
  closeWhenDone?: boolean;
  unlockOn?: string;
  hurdle?: string;
  target?: string;
  curve: string;
  curveCoefficients?: string;
  closeAfterDays?: string;
  evaluator?: string;
  evaluatorConfig?: string;
  evaluatorModule?: string;
  agentsLimit: string;
  minimalStake: string;
  out: string;
}

const dealFileCommand = program
  .command("deal-file")
  .description("write the file `dac deal create` takes, for a deal of this module");

const withDealTerms = (c: Command) =>
  c
    .option("--module <address>", "the Bankr index module's factory, if not the one deployed on Base", BASE_MAINNET.module)
    .requiredOption("--dac <address>", "the DAC the deal is for")
    .requiredOption("--name <text>", "the deal's name")
    .option("--description <text>", "what the deal is about", "")
    .option("--execution-delay <seconds>", "how long a proposal that hands a role or the proxy on waits after it passed: the DAC's time to veto it")
    .option("--lock-roles", "instead: the deal never hands its roles or its proxy to anybody, and gives them back when it ends")
    .requiredOption("--rewards-limit <amount>", "most of the DAC's main token the deal's agents can earn, in whole tokens")
    .option("--reward-pool <percent>", "share of the unlocked rewards that goes to the holders' budget", "0")
    .option("--approve-within <days>", "how long the DAC has to approve the deal, from now (default: its longest vote and three days more)")
    .option("--deal-length <days>", "after which the DAC's capital can be withdrawn", "365")
    .option("--evaluate-after <days>", "after which anybody in the DAC may have the deal evaluated (default: when the evaluator closes the deal, or else the deal's length)")
    .option("--unlock-days <days>", "the agents' rewards unlock with time alone, evenly over this long from the DAC's approval")
    .option("--unlock-schedule <days:percent,...>", "or by the calendar: how much of the deal's rewards is unlocked in total from which day on (90:25,180:50,360:100)")
    .option("--unlock-evenly", "with --unlock-schedule: the share grows evenly from each point to the next, instead of stepping up at each")
    .option("--unlock-cliff-days <days>", "with --unlock-days or --unlock-schedule: nothing unlocks before this", "0")
    .option("--close-when-done", "with --unlock-days or --unlock-schedule: an evaluation closes the deal once the schedule has run")
    .option("--unlock-on <price|basket>", "index deals: the rewards unlock with the index's price since the DAC's approval, or with how much the index beats the basket it held then")
    .option("--hurdle <percent>", "with --unlock-on: the gain at which unlocking begins (10 = from 10% up)")
    .option("--target <percent>", "with --unlock-on: the gain at which everything is unlocked")
    .option("--curve <linear|square|cube>", "with --unlock-on: the shape in between; a steeper one keeps the rewards for a gain near the target", "linear")
    .option("--curve-coefficients <a,b,...>", "with --unlock-on: a curve of your own, as polynomial coefficients, lowest power first (1 = 100%)")
    .option("--close-after-days <days>", "an evaluation this long after the DAC's approval closes the deal, whatever has unlocked; with a schedule: not before it has run")
    .option("--reward-share <percent>", "share of the deal's rewards the evaluator unlocks in total (default: 100; --unlock-schedule names its own)")
    .option("--evaluator <selector>", "another evaluator instead of the time unlock: its kind...")
    .option("--evaluator-config <hex>", "...its encoded config...")
    .option("--evaluator-module <address>", "...and the module that makes it")
    .option("--agents-limit <n>", "most agents that may stake (0 = no limit)", "0")
    .option("--minimal-stake <units>", "least stake of an agent, in the agent token's smallest units", "0")
    .requiredOption("--out <file>", "where to write the deal file");

const days = (text: string) => BigInt(Math.round(nonNegative(text, "a number of days") * 86_400));
/** A count, a block, a raw amount: digits and nothing else. */
function wholeNumber(text: string, what: string): bigint {
  if (!/^[0-9]+$/.test(text.trim())) throw new Error(`${what} wants a whole number, zero or more, in plain digits, not "${text}"`);
  return BigInt(text.trim());
}
/** An amount in whole tokens, as people write one. */
function amountOf(text: string, decimals: number, what: string): bigint {
  nonNegative(text, what);
  return parseUnits(text.trim(), decimals);
}
/** Parts in ten thousand, up to `most`. */
function bpsOf(text: string, what: string, most = 10_000): number {
  const value = wholeNumber(text, what);
  if (value > BigInt(most)) throw new Error(`${what} is in parts of ten thousand, at most ${most}, not "${text}"`);
  return Number(value);
}
/** A number as people write one: digits, with a decimal point if it has one. No sign, no exponent, no hex. */
function nonNegative(text: string, what: string): number {
  if (!/^[0-9]+(\.[0-9]+)?$/.test(text.trim())) throw new Error(`${what} wants a plain number, zero or more, not "${text}"`);
  return Number(text.trim());
}
/** What a deal file's terms come to, in words: printed with the file, so that its author reads what was written. */
const written: string[] = [];

/**
 * An epoch's challenge window, in seconds. None at all is a term a deal can
 * have, and is said aloud; so is one shorter than the DAC's own vote, inside
 * which the DAC cannot cancel anything by message.
 */
function claimDelay(text: string, longestVote: bigint): bigint {
  const seconds = wholeNumber(text, "--claim-delay");
  if (seconds === 0n) console.error("note: --claim-delay 0 leaves no challenge window: a published epoch is final at once, and nobody can cancel a wrong one");
  written.push(
    `  reward epochs     can be cancelled for ${duration(Number(seconds))} after they are published` +
      (seconds > 0n && seconds < longestVote
        ? `: less than this DAC's vote takes (up to ${Number(longestVote) / 86_400} days), so only the deal's own agents can cancel one in time`
        : ""),
  );
  return seconds;
}
/** A length of time that has to be there: more than nothing, and a number. */
function daysAhead(text: string, flag: string): bigint {
  if (!/^[0-9]+(\.[0-9]+)?$/.test(text.trim()) || Number(text) <= 0) throw new Error(`${flag} wants a number of days above zero, not "${text}"`);
  const seconds = BigInt(Math.round(Number(text) * 86_400));
  // A length that rounds to no time at all would be written as "never", or as "now".
  if (seconds === 0n) throw new Error(`${flag} wants a length of a second at the least, not "${text}" days`);
  return seconds;
}
/** A share of the rewards as written: 0 to 100, in percent. */
function shareOf(text: string, flag: string): bigint {
  // Sixteen decimals is all a share has (1e18 is the whole); more would be rounded, and could round above it.
  if (!/^[0-9]+(\.[0-9]{1,16})?$/.test(text.trim())) throw new Error(`${flag} wants a percentage from 0 to 100, with sixteen decimals at the most, not "${text}"`);
  const share = scaled(text.trim());
  if (share > 10n ** 18n) throw new Error(`${flag} wants a percentage from 0 to 100, not "${text}"`);
  return share;
}

/** `--unlock-schedule 90:25,180:50,360:100`: from day 90 a quarter of the deal's rewards is unlocked, and so on. */
function unlockSchedule(text: string): UnlockPoint[] {
  return text.split(",").map((entry) => {
    const [day, share, ...rest] = entry.split(":");
    if (day === undefined || share === undefined || rest.length > 0) {
      throw new Error(`--unlock-schedule wants days:percent pairs, like 90:25,180:50,360:100, not "${entry}"`);
    }
    // Days as people write them: digits and a decimal point. Not 1e2, not 0x100.
    if (!/^[0-9]+(\.[0-9]+)?$/.test(day.trim())) throw new Error(`--unlock-schedule: "${day}" is not a number of days`);
    return { elapsed: BigInt(Math.round(Number(day.trim()) * 86_400)), share: shareOf(share, "--unlock-schedule") };
  });
}
/** A percentage as the kernel scales it: 1e18 is all. */
const scaled = (percent: string) => {
  nonNegative(percent, "a percentage");
  return parseUnits(percent.trim(), 16);
};

function governanceTerms(opts: DealTermOptions, window: bigint): GovernanceTerms {
  if (opts.lockRoles) {
    if (opts.executionDelay) throw new Error("--lock-roles rules handovers out; --execution-delay has nothing to delay then");
    return { executionDelay: 0n, lockRoles: true };
  }
  const delay = wholeNumber(opts.executionDelay ?? "0", "--execution-delay");
  if (delay === 0n) {
    throw new Error("say how long a handover waits for the DAC's veto: --execution-delay <seconds>. Or rule handovers out: --lock-roles");
  }
  // A proposal that has waited must still be executable: the module refuses a
  // wait longer than half of the time the kernel leaves for execution.
  if (delay * 2n > window) {
    throw new Error(`--execution-delay can be at most ${window / 2n}s: half of the ${window}s this DAC's deals have to execute a passed proposal`);
  }
  return { executionDelay: delay, lockRoles: false };
}

const DAY = 86_400n;

/**
 * How long the DAC has to approve the deal, counted from now. The DAC's vote
 * on the deal starts only when the deal is created, and runs its full length
 * unless it is decided early; the approval is refused once the deadline has
 * passed. So a deadline no later than the vote's end cannot be met by a DAC
 * that votes as its rules have it: the deal would be voted on for a week and
 * then fail to activate, and an index created for it would stay outside.
 */
function approvalWindow(opts: DealTermOptions, longestVote: bigint): bigint {
  const needs = longestVote + DAY;
  const say = (window: bigint) =>
    written.push(
      `  approval          the DAC has ${Number(window) / 86_400} days from now: its vote takes up to ${Number(longestVote) / 86_400}, counted from the day the deal is created`,
    );
  if (opts.approveWithin === undefined) {
    say(longestVote + 3n * DAY);
    return longestVote + 3n * DAY;
  }
  const window = daysAhead(opts.approveWithin, "--approve-within");
  if (window < needs) {
    throw new Error(
      `--approve-within ${opts.approveWithin} leaves this DAC no time to approve the deal: its vote alone takes up to ${Number(longestVote) / 86_400} days, counted from the day the deal is created. Give it ${Number(needs) / 86_400} days at the least`,
    );
  }
  say(window);
  return window;
}

/** What every deal file needs from the chain: the proposal factory, how the DAC's votes are timed, its main token, the time. */
async function dealContext(client: PublicClient, opts: DealTermOptions) {
  const module = getAddress(opts.module);
  const dac = getAddress(opts.dac);
  const [governanceFactory, times, mainToken, now] = await Promise.all([
    client.readContract({ address: module, abi: moduleAbi, functionName: "dealGovernanceFactory" }),
    dacVoteTimes(client, dac),
    client.readContract({ address: dac, abi: dacAbi, functionName: "getMainToken" }),
    chainNow(client),
  ]);
  const decimals = await client.readContract({ address: mainToken, abi: erc20Abi, functionName: "decimals" });
  return {
    module,
    dac,
    governanceFactory,
    governance: governanceTerms(opts, times.executionWindow),
    approveWithin: approvalWindow(opts, times.longestVote),
    longestVote: times.longestVote,
    decimals,
    now: BigInt(now),
  };
}

function writeDealFile(
  kind: DealKind,
  dealConfig: Hex,
  funding: bigint,
  opts: DealTermOptions,
  context: Awaited<ReturnType<typeof dealContext>>,
): void {
  let evaluator: { selector: Hex; config: Hex; module: Address };
  // Seconds after the DAC's approval from which the evaluator closes the deal. Zero: it never does.
  let closeAfter = 0n;
  // A flag that belongs to another way of unlocking is refused, not passed
  // over: the file would be written without it, and nobody would be told.
  const given = (names: [string, unknown][]) => names.filter(([, value]) => value !== undefined && value !== false).map(([name]) => name);
  const cliff = opts.unlockCliffDays !== "0" ? opts.unlockCliffDays : undefined;
  const curve = opts.curve !== "linear" ? opts.curve : undefined;
  if (opts.evaluator) {
    if (!opts.evaluatorConfig || !opts.evaluatorModule) throw new Error("--evaluator needs --evaluator-config and --evaluator-module");
    const stray = given([
      ["--unlock-days", opts.unlockDays],
      ["--unlock-schedule", opts.unlockSchedule],
      ["--unlock-on", opts.unlockOn],
      ["--unlock-cliff-days", cliff],
      ["--unlock-evenly", opts.unlockEvenly],
      ["--close-when-done", opts.closeWhenDone],
      ["--close-after-days", opts.closeAfterDays],
      ["--hurdle", opts.hurdle],
      ["--target", opts.target],
      ["--curve", curve],
      ["--curve-coefficients", opts.curveCoefficients],
      ["--reward-share", opts.rewardShare],
    ]);
    if (stray.length) throw new Error(`--evaluator brings its own terms, in --evaluator-config: ${stray.join(", ")} would not be in the file`);
    evaluator = { selector: opts.evaluator as Hex, config: opts.evaluatorConfig as Hex, module: getAddress(opts.evaluatorModule) };
  } else if (opts.unlockOn) {
    if (opts.unlockDays || opts.unlockSchedule) throw new Error("--unlock-days, --unlock-schedule and --unlock-on are three ways to unlock the rewards: choose one");
    const stray = given([
      ["--unlock-cliff-days", cliff],
      ["--unlock-evenly", opts.unlockEvenly],
    ]);
    if (stray.length) throw new Error(`${stray.join(" and ")} belong${stray.length === 1 ? "s" : ""} to a schedule; a deal that unlocks on the index has none`);
    if (kind === "token" || kind === "tokenV4") throw new Error("--unlock-on reads an index's price: it is for the two index deal kinds, not for a token deal");
    if (opts.unlockOn !== "price" && opts.unlockOn !== "basket") throw new Error("--unlock-on wants price or basket");
    if (!opts.hurdle || !opts.target) throw new Error("say between which gains the rewards unlock: --hurdle <percent> --target <percent>");
    if (opts.closeWhenDone) throw new Error("--close-when-done is for a schedule; a deal that unlocks on the index ends with --close-after-days <days>");
    const named = CURVES[opts.curve as keyof typeof CURVES];
    if (!opts.curveCoefficients && !named) throw new Error(`no curve called ${opts.curve}: linear, square or cube, or --curve-coefficients`);
    if (opts.closeAfterDays) closeAfter = daysAhead(opts.closeAfterDays, "--close-after-days");
    const one = 10n ** 18n;
    evaluator = {
      selector: opts.unlockOn === "price" ? EVALUATOR_KIND.indexPrice : EVALUATOR_KIND.indexBasket,
      config: encodeIndexPerformanceConfig({
        hurdle: one + scaled(opts.hurdle),
        target: one + scaled(opts.target),
        curve: opts.curveCoefficients ? opts.curveCoefficients.split(",").map((c) => parseUnits(c.trim(), 18)) : [...named],
        rewardShare: shareOf(opts.rewardShare ?? "100", "--reward-share"),
        closeAfter,
      }),
      module: context.module,
    };
  } else {
    if (!opts.unlockDays && !opts.unlockSchedule) {
      throw new Error(
        "say how the agents' rewards unlock: --unlock-days <days>, --unlock-schedule <days:percent,...>, --unlock-on price|basket for an index deal, or another evaluator with --evaluator",
      );
    }
    if (opts.unlockDays && opts.unlockSchedule) throw new Error("--unlock-days and --unlock-schedule are two ways to say when the rewards unlock: choose one");
    const stray = given([
      ["--hurdle", opts.hurdle],
      ["--target", opts.target],
      ["--curve", curve],
      ["--curve-coefficients", opts.curveCoefficients],
    ]);
    if (stray.length) throw new Error(`${stray.join(", ")} belong${stray.length === 1 ? "s" : ""} to --unlock-on: a schedule unlocks with time alone`);
    if (opts.unlockSchedule && opts.rewardShare) throw new Error("--unlock-schedule says itself how much unlocks: leave --reward-share out");
    if (opts.unlockEvenly && !opts.unlockSchedule) throw new Error("--unlock-evenly is for --unlock-schedule; --unlock-days unlocks evenly as it is");
    if (opts.closeWhenDone && opts.closeAfterDays) throw new Error("--close-when-done and --close-after-days both say when the deal is closed: choose one");
    const schedule = opts.unlockSchedule
      ? unlockSchedule(opts.unlockSchedule)
      : [{ elapsed: daysAhead(opts.unlockDays!, "--unlock-days"), share: shareOf(opts.rewardShare ?? "100", "--reward-share") }];
    const end = schedule.at(-1)!.elapsed;
    // The evaluator closes the deal when it is told to, and only then. It is
    // not left to the kernel, which closes a deal once every reward has been
    // converted: a later tranche with rewards keeps that from ever happening.
    closeAfter = opts.closeWhenDone ? end : opts.closeAfterDays ? daysAhead(opts.closeAfterDays, "--close-after-days") : 0n;
    evaluator = {
      selector: EVALUATOR_KIND.timeUnlock,
      config: encodeTimeUnlockConfig({
        start: 0n,
        cliff: days(opts.unlockCliffDays),
        schedule,
        linear: opts.unlockSchedule ? Boolean(opts.unlockEvenly) : true,
        closeAfter,
      }),
      module: context.module,
    };
  }

  // A deal with locked roles gives the index or the proxy back only once it is
  // closed, and nothing but an evaluator's word, or every reward being
  // converted, closes a deal.
  if (context.governance.lockRoles && closeAfter === 0n) {
    if (!opts.evaluator) {
      throw new Error(
        `with --lock-roles the ${kind === "token" || kind === "tokenV4" ? "proxy" : "index"} goes back only once the deal is closed: say when, with --close-after-days <days>` +
          (opts.unlockOn ? "" : " or --close-when-done"),
      );
    }
    console.error(
      `note: with --lock-roles the ${kind === "token" || kind === "tokenV4" ? "proxy" : "index"} goes back only once the deal is closed. Make sure this evaluator closes it: nothing here can check that.`,
    );
  }

  // Deadlines count from the chain's clock, not from this machine's.
  const dealDeadline = context.now + daysAhead(opts.dealLength, "--deal-length");
  // Until the evaluation deadline only the deal's own stakers can have it
  // evaluated, so an end the evaluator names would wait for one of them. By
  // default the deadline is therefore no later than that end, counted from now:
  // the approval comes after, so whenever the deal can be closed, anybody in the
  // DAC can have it closed. An evaluation before that unlocks what is due.
  const closing = closeAfter > 0n ? context.now + closeAfter : dealDeadline;
  const evaluationDeadline = opts.evaluateAfter
    ? context.now + daysAhead(opts.evaluateAfter, "--evaluate-after")
    : closing < dealDeadline
      ? closing
      : dealDeadline;
  if (closeAfter > 0n && evaluationDeadline > closing) {
    console.error(
      `note: until ${new Date(Number(evaluationDeadline) * 1000).toISOString().slice(0, 10)} only the deal's stakers can have it evaluated: before that the deal is closed when one of them asks, not ${Number(closeAfter) / 86_400} days after the approval.`,
    );
  }
  const file = dealFile(kind, dealConfig, {
    name: opts.name,
    description: opts.description,
    module: context.module,
    governanceFactory: context.governanceFactory,
    fundingToken: BASE_MAINNET.usdc,
    fundingAmount: funding,
    rewardsLimit: amountOf(opts.rewardsLimit, context.decimals, "--rewards-limit"),
    dealRewardPoolPercent: shareOf(opts.rewardPool, "--reward-pool"),
    approveDeadline: context.now + context.approveWithin,
    evaluationDeadline,
    dealDeadline,
    evaluator,
    agentsLimit: wholeNumber(opts.agentsLimit, "--agents-limit"),
    minimalStake: wholeNumber(opts.minimalStake, "--minimal-stake"),
  });
  writeFileSync(opts.out, JSON.stringify(file, null, 2) + "\n");
  console.log(`written to ${opts.out}`);
  // The terms as they were written, for whoever wrote the flags to read back.
  const day = (at: bigint) => new Date(Number(at) * 1000).toISOString().slice(0, 10);
  for (const line of written) console.log(line);
  console.log(
    context.governance.lockRoles
      ? "  handovers         ruled out: the roles are locked, and go back where they came from when the deal ends"
      : `  handovers         wait ${duration(Number(context.governance.executionDelay))} after the agents' vote, for the DAC's veto`,
  );
  console.log(`  agents' rewards   up to ${opts.rewardsLimit} of the DAC's main token; ${opts.rewardPool}% of what unlocks goes to the holders' budget`);
  console.log(
    `  the deal closes   ${closeAfter > 0n ? `on an evaluation from ${duration(Number(closeAfter))} after the DAC's approval` : opts.evaluator ? "when its evaluator says so" : "never by its evaluator's word"}`,
  );
  console.log(`  dates             approve by ${day(context.now + context.approveWithin)}; anybody in the DAC can have it evaluated from ${day(evaluationDeadline)}; capital can be withdrawn from ${day(dealDeadline)}`);
  console.log(`create the deal with the DAC core CLI:  dac deal create ${opts.out} --dac ${context.dac}`);
}

withDealTerms(dealFileCommand.command("token").description("a token deal: a Bankr token's creator income, through its fee proxy"))
  .requiredOption("--token <address>", "the token, launched through Bankr")
  .requiredOption("--proxy <address>", "the fee proxy that holds, or will hold, the token's income")
  .requiredOption("--vesting-locked <amount>", "least amount of the token still unvested when the DAC approves, in whole tokens (0 if none is promised)")
  .option("--vesting-recipient <address>", "the launch's vesting recipient, if it is not the proxy itself")
  .option("--fee-share <percent>", "least share of the creator fees the proxy must hold (default: what it holds now)")
  .option("--any-quote", "a Launch v4 token: take its pool whatever it is quoted in (default: the quote it has now)")
  .option("--holder-fee-share <bps>", "share of the trading fees that goes to the token's holders", "0")
  .option("--claim-delay <seconds>", "challenge window of a holder-rewards epoch", "86400")
  .action(
    async (
      opts: DealTermOptions & {
        token: string;
        proxy: string;
        vestingLocked: string;
        vestingRecipient?: string;
        feeShare?: string;
        anyQuote?: boolean;
        holderFeeShare: string;
        claimDelay: string;
      },
    ) => {
      // Said before anything is read: a token deal manages no index.
      if (opts.unlockOn) throw new Error("--unlock-on reads an index's price: it is for the two index deal kinds, not for a token deal");
      const client = publicClient();
      const context = await dealContext(client, opts);
      const tokenAddress = getAddress(opts.token);
      const proxy = getAddress(opts.proxy);

      const [pool, state, label] = await Promise.all([readTokenPool(client, tokenAddress), readProxy(client, proxy), tokenLabel(client, tokenAddress)]);
      if (!state.genuine || getAddress(state.module) !== context.module) {
        throw new Error(`${proxy} is not a fee proxy of the module ${context.module}`);
      }
      const held = await readFeeShare(client, pool, proxy);
      const feeShare = opts.feeShare ? shareOf(opts.feeShare, "--fee-share") : held;
      if (feeShare === 0n) throw new Error("the proxy holds no share of the pool fee yet: commit the token's income to it first, or name the share with --fee-share");

      // The deal activates only if the proxy's owner has named this DAC. Not needed yet, but worth knowing now.
      if (getAddress(state.allowedDac) !== context.dac) {
        console.error(`note: the proxy's owner has not named this DAC yet (bnkr-index token proxy allow ${proxy} ${context.dac}); the DAC cannot approve the deal before`);
      }

      const terms = {
        token: tokenAddress,
        proxy,
        feeShare,
        vestingRecipient: opts.vestingRecipient ? getAddress(opts.vestingRecipient) : ZERO,
        vestingLocked: amountOf(opts.vestingLocked, label.decimals, "--vesting-locked"),
        holderFeeShareBps: bpsOf(opts.holderFeeShare, "--holder-fee-share", 5_000),
        claimDelay: claimDelay(opts.claimDelay, context.longestVote),
        governance: context.governance,
      };
      // Which deal kind is the launch's: Doppler's paired launches, or Bankr's own contracts (Launch v4).
      if (pool.kind === "bankr") {
        if (pool.takeover) {
          throw new Error(
            `${tokenAddress}'s launch allows a community takeover: Bankr can move its creators' fees to somebody else, so no token deal takes it. ` +
              "The DAC can still hold the token itself, as its wrapped main token",
          );
        }
        const quote = opts.anyQuote ? ZERO : pool.quote;
        console.log(`token deal (Launch v4) for ${label.symbol}: ${percent(feeShare)} of the creators' fees, quoted in ${opts.anyQuote ? "any token (now " + pool.quote + ")" : pool.quote}`);
        writeDealFile("tokenV4", encodeTokenV4DealConfig({ ...terms, quote }), 0n, opts, context);
        return;
      }
      if (opts.anyQuote) throw new Error("--any-quote is for a Launch v4 token; a Doppler token's deal is always for the index it is paired with");
      console.log(`token deal for ${label.symbol}: ${percent(feeShare)} of the pool fee, quoted in the index ${pool.quote}`);
      writeDealFile("token", encodeTokenDealConfig({ ...terms, index: pool.quote }), 0n, opts, context);
    },
  );

withDealTerms(dealFileCommand.command("manager").description("an index deal for an index that exists: the DAC takes over its management"))
  .requiredOption("--vault <address>", "the index")
  .option("--funding <usdc>", "USDC the DAC puts into the index through the deal", "0")
  .option("--no-require-fee-recipient", "do not require the deal to be the index's fee recipient at activation")
  .option("--holder-fee-share <bps>", "share of the claimed index fees that goes to the index's holders", "0")
  .option("--invest-tolerance <bps>", "most a buy of the index may fall short of its NAV, the index fee included", "200")
  .option("--claim-delay <seconds>", "challenge window of a holder-rewards epoch", "86400")
  .action(
    async (
      opts: DealTermOptions & {
        vault: string;
        funding: string;
        requireFeeRecipient: boolean;
        holderFeeShare: string;
        investTolerance: string;
        claimDelay: string;
      },
    ) => {
      const client = publicClient();
      const context = await dealContext(client, opts);
      const vault = getAddress(opts.vault);

      // The terms the DAC votes on are the index as it is now. The deal
      // activates only if the index still matches them then.
      const [rebalancer, feeBps, creatorShare, components] = await Promise.all([
        client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "rebalancerOf", args: [vault] }),
        client.readContract({ address: BASE_MAINNET.hook, abi: hookAbi, functionName: "feeBpsOf", args: [vault] }),
        client.readContract({ address: BASE_MAINNET.feeSplitter, abi: feeSplitterAbi, functionName: "creatorShareBpsOf", args: [vault] }),
        client.readContract({ address: vault, abi: vaultAbi, functionName: "components" }),
      ]);

      const config = encodeAttachConfig({
        vault,
        currentRebalancer: getAddress(rebalancer),
        requireFeeRecipient: opts.requireFeeRecipient,
        expectedFeeBps: feeBps,
        expectedCreatorShareBps: creatorShare,
        expectedComponents: components.map((c) => getAddress(c)),
        rewards: {
          holderFeeShareBps: bpsOf(opts.holderFeeShare, "--holder-fee-share", 5_000),
          investToleranceBps: bpsOf(opts.investTolerance, "--invest-tolerance", 1_000),
          claimDelay: claimDelay(opts.claimDelay, context.longestVote),
        },
        governance: context.governance,
      });
      console.log(`index deal for ${vault}: handed over by ${getAddress(rebalancer)}, ${feeBps} bps fee, ${components.length} components`);
      writeDealFile("manager", config, amountOf(opts.funding, 6, "--funding"), opts, context);
    },
  );

withDealTerms(dealFileCommand.command("index").description("an index deal that creates its index: paid by a sponsor, managed by the DAC from the start"))
  .requiredOption("--index-name <text>", "the index's name")
  .requiredOption("--symbol <ticker>", "the index's ticker")
  .requiredOption("--component <address=bps...>", "every token of the basket with its weight; weights add up to 10000")
  .requiredOption("--sponsor <address>", "who pays for the creation and owns the seed shares; has to authorize it on the module first")
  .requiredOption("--seed <usdc>", "USDC of the sponsor's seed buy")
  .requiredOption("--min-seed-shares <amount>", "least shares the seed buy must give, in whole shares")
  .option("--dead-mint <usdc>", "USDC that buys the one burned share, which sets the starting share price", "1")
  .option("--fee-bps <bps>", "the index's fee, fixed for its life", "50")
  .option("--holder-share-bps <bps>", "Bankr's own holder share of that fee, fixed for its life", "0")
  .option("--salt <text>", "decides the index's address (default: from its ticker)")
  .option("--funding <usdc>", "USDC the DAC puts into the index through the deal", "0")
  .option("--holder-fee-share <bps>", "share of the claimed index fees that goes to the index's holders", "0")
  .option("--invest-tolerance <bps>", "most a buy of the index may fall short of its NAV, the index fee included", "200")
  .option("--claim-delay <seconds>", "challenge window of a holder-rewards epoch", "86400")
  .action(
    async (
      opts: DealTermOptions & {
        indexName: string;
        symbol: string;
        component: string[];
        sponsor: string;
        seed: string;
        minSeedShares: string;
        deadMint: string;
        feeBps: string;
        holderShareBps: string;
        salt?: string;
        funding: string;
        holderFeeShare: string;
        investTolerance: string;
        claimDelay: string;
      },
    ) => {
      const client = publicClient();
      const context = await dealContext(client, opts);

      const basket = opts.component.map((spec) => {
        const [tokenAddress, bps] = spec.split("=");
        if (!tokenAddress || !bps) throw new Error(`--component wants address=bps, got ${spec}`);
        return { token: getAddress(tokenAddress), weightBps: Number(bps) };
      });
      const sum = basket.reduce((total, c) => total + c.weightBps, 0);
      if (sum !== 10_000) throw new Error(`the weights add up to ${sum}, not 10000`);

      const config = encodeCreateConfig({
        name: opts.indexName,
        symbol: opts.symbol,
        components: basket.map((c) => c.token),
        weightsBps: basket.map((c) => c.weightBps),
        feeBps: bpsOf(opts.feeBps, "--fee-bps"),
        holderShareBps: bpsOf(opts.holderShareBps, "--holder-share-bps"),
        deadMintAmount: amountOf(opts.deadMint, 6, "--dead-mint"),
        creatorBuyAmount: amountOf(opts.seed, 6, "--seed"),
        creatorBuyMinShares: amountOf(opts.minSeedShares, 18, "--min-seed-shares"),
        salt: keccak256(toHex(opts.salt ?? opts.symbol)),
        sponsor: getAddress(opts.sponsor),
        rewards: {
          holderFeeShareBps: bpsOf(opts.holderFeeShare, "--holder-fee-share", 5_000),
          investToleranceBps: bpsOf(opts.investTolerance, "--invest-tolerance", 1_000),
          claimDelay: claimDelay(opts.claimDelay, context.longestVote),
        },
        governance: context.governance,
      });
      console.log(`index deal creating ${opts.symbol}: ${basket.length} components, sponsored by ${getAddress(opts.sponsor)}`);
      writeDealFile("index", config, amountOf(opts.funding, 6, "--funding"), opts, context);
    },
  );

const token = program
  .command("token")
  .description("a Bankr token's creator income: fee proxies, and handing the income to a DAC");

token
  .command("show <token>")
  .description("show a Bankr token's pool, and what an account earns from it")
  .option("--account <address>", "whose fee share and vesting to show (a creator, or a fee proxy)")
  .action(async (tokenArg: string, opts: { account?: string }) => {
    const client = publicClient();
    const address = getAddress(tokenArg);
    const [pool, label] = await Promise.all([readTokenPool(client, address), tokenLabel(client, address)]);
    const quote = await tokenLabel(client, pool.quote);

    const v4 = pool.kind === "bankr";
    console.log(`${label.symbol}  ${address}`);
    console.log(`  launched through  ${v4 ? "Bankr's own contracts (Launch v4): a token-v4 deal" : "Doppler: a token deal"}`);
    console.log(`  quoted in         ${quote.symbol}  ${pool.quote}`);
    if (v4) await printQuoteListing(client, pool.quote);
    console.log(`  liquidity         ${pool.locked ? "locked for good" : "NOT locked"}`);
    console.log(`  pool id           ${pool.poolId}`);
    if (v4) {
      console.log(`  vesting escrow    ${pool.escrow === ZERO ? "none" : pool.escrow}`);
      console.log(`  takeover          ${pool.takeover ? "ALLOWED: Bankr can move the creators' fees to somebody else; no token deal takes this token" : "not allowed"}`);
    }
    if (!opts.account) return;

    const account = getAddress(opts.account);
    const [share, v] = await Promise.all([readFeeShare(client, pool, account), readVesting(client, pool, account)]);
    console.log(`account ${account}`);
    console.log(`  fee share         ${percent(share)} of ${v4 ? "the creators' fees" : "the pool fee"}`);
    console.log(`  vesting           ${formatUnits(v.total, label.decimals)} in all, ${formatUnits(v.released, label.decimals)} released, ${formatUnits(v.available, label.decimals)} claimable now`);
    console.log(`                    cliff ${date(v.cliffAt)}, fully vested ${date(v.endsAt)}`);
  });

const proxyCommand = token.command("proxy").description("fee proxies: the launch recipient that stands in for a DAC");

proxyCommand
  .command("create")
  .description("create a fee proxy owned by you; name its address as the fee recipient when you launch on Bankr")
  .option("--module <address>", "the Bankr index module's factory, if not the one deployed on Base", BASE_MAINNET.module)
  .action(async (opts: { module: string }) => {
    const module = getAddress(opts.module);
    const hash = await send(module, encodeFunctionData({ abi: moduleAbi, functionName: "createFeeProxy" }), "fee proxy created");
    const receipt = await publicClient().getTransactionReceipt({ hash });
    // The module's own word, and no other contract's that happens to say the same in this transaction.
    const [created] = parseEventLogs({ abi: moduleAbi, logs: receipt.logs, eventName: "FeeProxyCreated" }).filter((log) => getAddress(log.address) === module);
    if (!created) throw new Error("no FeeProxyCreated event: is --module the module factory?");
    console.log(`proxy ${created.args.proxy}`);
    console.log("launch the token on Bankr with this address as the fee recipient");
  });

proxyCommand
  .command("show <proxy>")
  .description("show who owns a fee proxy and, for a token, what it holds")
  .option("--token <address>", "a token the proxy earns from")
  .option("--recipient <address>", "with --token: an account that passes its vested tokens on by allowance")
  .action(async (proxyArg: string, opts: { token?: string; recipient?: string }) => {
    const client = publicClient();
    const proxy = getAddress(proxyArg);
    const state = await readProxy(client, proxy);

    console.log(`fee proxy ${proxy}`);
    // A contract can name any factory, and a made-up one vouches for anything: the factory has to be the module's.
    console.log(
      `  made by           ${state.genuine ? madeBy(getAddress(state.module)) : `NOT by the factory it names (${state.module}): no deal of this module takes it`}`,
    );
    console.log(`  owner             ${state.owner}`);
    if (state.previousOwner !== ZERO) console.log(`  held before by    ${state.previousOwner}`);
    if (state.attached) {
      console.log("  payouts           only when the owner asks: a DAC's deal has taken this proxy over at some point");
    } else {
      console.log("  payouts           anyone can trigger them; no DAC has attached");
      console.log(`  allowed DAC       ${state.allowedDac === ZERO ? "none" : state.allowedDac}`);
    }
    if (!opts.token) return;

    const address = getAddress(opts.token);
    const [pool, label] = await Promise.all([readTokenPool(client, address), tokenLabel(client, address)]);
    const [share, v] = await Promise.all([readFeeShare(client, pool, proxy), readVesting(client, pool, proxy)]);
    console.log(`${label.symbol}  ${address}`);
    console.log(`  fee share         ${percent(share)} of ${pool.kind === "bankr" ? "the creators' fees" : "the pool fee"}`);
    console.log(`  vesting           ${formatUnits(v.locked, label.decimals)} locked, ${formatUnits(v.available, label.decimals)} claimable now (cliff ${date(v.cliffAt)})`);
    if (opts.recipient) {
      const recipient = getAddress(opts.recipient);
      const [locked, allowance, pullable] = await client.readContract({
        address: proxy,
        abi: feeProxyAbi,
        functionName: "vestingCover",
        args: [address, recipient],
      });
      console.log(`  by allowance from ${recipient}`);
      console.log(`                    ${formatUnits(locked, label.decimals)} locked there, allowance ${formatUnits(allowance, label.decimals)}, ${formatUnits(pullable, label.decimals)} ready to pull`);
      if (allowance < locked) console.log(`                    NOT COVERED: ${formatUnits(locked - allowance, label.decimals)} has no allowance`);
    }
  });

proxyCommand
  .command("allow <proxy> <dac>")
  .description("name the DAC that may take the proxy over (the zero address withdraws the offer)")
  .action(async (proxyArg: string, dacArg: string) => {
    await send(
      getAddress(proxyArg),
      encodeFunctionData({ abi: feeProxyAbi, functionName: "allow", args: [getAddress(dacArg)] }),
      "DAC allowed",
    );
  });

proxyCommand
  .command("collect <proxy> <token>")
  .description("claim the proxy's trading fees and vested tokens to its owner (anyone can, until a DAC attaches)")
  .action(async (proxyArg: string, tokenArg: string) => {
    const hash = await send(
      getAddress(proxyArg),
      encodeFunctionData({ abi: feeProxyAbi, functionName: "collect", args: [getAddress(tokenArg)] }),
      "collected",
    );
    const receipt = await publicClient().getTransactionReceipt({ hash });
    const [collected] = parseEventLogs({ abi: feeProxyAbi, logs: receipt.logs, eventName: "Collected" });
    if (collected) {
      const { quoteFees, tokenFees, vested } = collected.args;
      console.log(`  fees: ${quoteFees} of the quote token, ${tokenFees} of the token; vested: ${vested} (raw amounts)`);
    }
  });

token
  .command("commit <token>")
  .description("for a token launched to your own account: the two transactions that commit its income to a fee proxy")
  .requiredOption("--proxy <address>", "the fee proxy")
  .requiredOption("--recipient <address>", "the account the token was launched to")
  .option("--module <address>", "the module factory the proxy must come from, if not the one deployed on Base", BASE_MAINNET.module)
  .option("--owner <address>", "the proxy's owner, if that is not the recipient: the income goes to whoever owns the proxy")
  .option("--send", "send them now with PRIVATE_KEY, which must be the recipient's")
  .action(async (tokenArg: string, opts: { proxy: string; recipient: string; module: string; owner?: string; send?: boolean }) => {
    const client = publicClient();
    const proxy = getAddress(opts.proxy);
    const recipient = getAddress(opts.recipient);

    // The fee rights move for good, so the destination is checked first: it has
    // to answer as a fee proxy, and the factory it names has to confirm it.
    const state = await readProxy(client, proxy).catch(() => {
      throw new Error(`${proxy} is not a fee proxy`);
    });
    if (!state.genuine) throw new Error(`${proxy} was not made by the module factory it names (${state.module})`);
    // A contract can name any factory, and a made-up factory vouches for
    // anything. Moving the fee rights cannot be undone, so the factory has to
    // be the one whoever commits names, before the transactions are so much
    // as printed.
    if (getAddress(opts.module) !== getAddress(state.module)) {
      throw new Error(`${proxy} was made by ${state.module}, not by ${getAddress(opts.module)}`);
    }
    console.error(`proxy made by module ${state.module}; owner ${state.owner}${state.attached ? ", attached to a deal" : ""}`);
    // And the income goes to whoever owns the proxy: a genuine proxy of somebody else's is the wrong one.
    const owner = getAddress(opts.owner ?? recipient);
    if (getAddress(state.owner) !== owner) {
      throw new Error(
        `${proxy} is owned by ${state.owner}, not by ${owner}: its income would be that owner's, for good. ` +
          "If that is meant (a proxy a deal has taken over, somebody else's on purpose), say so with --owner <address>",
      );
    }
    // A proxy that a deal owns collects for that deal's token and no other: a
    // second token's income would wait there with nobody to claim it, and
    // the commitment cannot be undone.
    const dealsToken = await client.readContract({ address: owner, abi: tokenDealAbi, functionName: "token" }).catch(() => undefined);
    if (dealsToken !== undefined && getAddress(dealsToken) !== getAddress(tokenArg)) {
      throw new Error(`${proxy} is owned by a deal on another token (${dealsToken}): the income of ${getAddress(tokenArg)} would wait there unclaimed, for good`);
    }

    const { transactions, feeShare, locked, kind } = await commitTransactions(client, { token: getAddress(tokenArg), proxy, recipient });
    console.error(`fee share at the recipient: ${percent(feeShare)}; vested tokens still locked: ${locked}`);
    if (kind === "bankr" && locked > 0n) {
      console.error(
        "note: Bankr's escrow lets only this account release its vest. The proxy passes on what was released: " +
          `release it as it unlocks, with bnkr-index token release ${getAddress(tokenArg)} --recipient ${recipient}`,
      );
    }
    if (transactions.length === 0) {
      console.error("nothing to commit: this account has no fee share and no locked vesting in the token");
      return;
    }
    if (!opts.send) {
      console.log(JSON.stringify({ transactions }, null, 2));
      return;
    }
    // Sent from any other account they would move nothing, or the wrong account's rights.
    const signer = wallet().account.address;
    if (signer !== recipient) throw new Error(`PRIVATE_KEY is for ${signer}; these transactions must come from ${recipient}`);
    for (const t of transactions) await send(t.to, t.data, t.description);
  });

token
  .command("release <token>")
  .description("for a Launch v4 token committed by allowance: release what has vested from Bankr's escrow, for the proxy to pass on")
  .requiredOption("--recipient <address>", "the account the token was launched to")
  .option("--send", "send it now with PRIVATE_KEY, which must be the recipient's")
  .action(async (tokenArg: string, opts: { recipient: string; send?: boolean }) => {
    const recipient = getAddress(opts.recipient);
    const { transaction, available } = await releaseTransaction(publicClient(), { token: getAddress(tokenArg), recipient });
    if (!transaction) {
      console.error("nothing to release: no Launch v4 vest of this account has unlocked since it last released");
      return;
    }
    console.error(`releasable now: ${available}`);
    if (!opts.send) {
      console.log(JSON.stringify({ transactions: [transaction] }, null, 2));
      return;
    }
    const signer = wallet().account.address;
    if (signer !== recipient) throw new Error(`PRIVATE_KEY is for ${signer}; only ${recipient} can release its vest`);
    await send(transaction.to, transaction.data, transaction.description);
  });

token
  .command("claim <deal>")
  .description("have a token deal collect its fees and vested tokens and pass them on; anyone can send it")
  .option("--fees", "the trading fees alone, in the currency the token's pool is quoted in")
  .option("--token", "the token alone: what has vested, and the token's side of the fees")
  .action(async (dealArg: string, opts: { fees?: boolean; token?: boolean }) => {
    if (opts.fees && opts.token) throw new Error("--fees and --token are each one part of a claim: leave both out to claim everything");
    const functionName = opts.fees ? "claimFees" : opts.token ? "claimToken" : "claim";
    let hash: Hex;
    try {
      hash = await send(getAddress(dealArg), encodeFunctionData({ abi: tokenDealAbi, functionName }), "claimed");
    } catch (error) {
      // A claim of everything passes all of it on or nothing. One currency that
      // cannot move just now (its issuer may stop it) has no hold on the other.
      if (functionName === "claim") {
        console.error("note: where one currency cannot be passed on, the other still can: try the claim with --token, and with --fees");
      }
      throw error;
    }
    const receipt = await publicClient().getTransactionReceipt({ hash });
    for (const log of parseEventLogs({ abi: tokenDealAbi, logs: receipt.logs, eventName: "FeesClaimed" })) {
      const { token: currency, amount, toHolders, toTreasury } = log.args;
      console.log(`  fees in ${currency}: ${amount} (${toHolders} to the holders, ${toTreasury} to the treasury; raw amounts)`);
    }
    for (const log of parseEventLogs({ abi: tokenDealAbi, logs: receipt.logs, eventName: "VestedClaimed" })) {
      console.log(`  vested tokens to the treasury: ${log.args.amount} (raw amount)`);
    }
    for (const log of parseEventLogs({ abi: tokenDealAbi, logs: receipt.logs, eventName: "VestedPullFailed" })) {
      console.log(`  note: the vested tokens of ${log.args.vestingRecipient} could not be moved (its allowance, or its balance)`);
    }
  });

/*//////////////////////////////////////////////////////////////
                             REWARD EPOCHS
//////////////////////////////////////////////////////////////*/

const epoch = program.command("epoch").description("build, check and publish holder-reward epochs");

epoch
  .command("build")
  .description("work out who held the index (or token) since the last epoch and what each is owed")
  .requiredOption("--rewards <address>", "the deal's IndexHolderRewards contract")
  .requiredOption("--token <address=amount...>", "token and raw amount to distribute; `all` for the whole budget")
  .option("--to-block <n>", "last block of the epoch (default: the newest final block, about twenty minutes behind the head)")
  .option("--exclude <address...>", "more addresses that are not holders: a contract that holds the token for others and is not found by rule")
  .option("--pay <address...>", "a contract among the largest payees that is a holder in its own right (a wallet), and is to be paid")
  .option("--min-payout <address=amount...>", "smallest raw amount of a token paid to one holder; shares below it stay in the budget")
  .option("--uri <uri>", "where the file will be published; goes on-chain with the root. {root} stands for the root", "")
  .requiredOption("--out <file>", "where to write the epoch file")
  .action(async (opts: { rewards: string; token: string[]; toBlock?: string; exclude?: string[]; pay?: string[]; minPayout?: string[]; uri: string; out: string }) => {
    const client = publicClient();
    const rewards = getAddress(opts.rewards);
    const floors = (opts.minPayout ?? []).map((spec) => {
      const [tokenArg, least] = spec.split("=");
      if (!tokenArg || !least) throw new Error(`--min-payout wants address=amount, got ${spec}`);
      return { token: getAddress(tokenArg), least: wholeNumber(least, "--min-payout") };
    });

    const totals = await Promise.all(
      opts.token.map(async (spec) => {
        const [tokenArg, amount] = spec.split("=");
        if (!tokenArg || !amount) throw new Error(`--token wants address=amount, got ${spec}`);
        const token = getAddress(tokenArg);
        const total =
          amount === "all"
            ? await client.readContract({ address: rewards, abi: rewardsAbi, functionName: "budget", args: [token] })
            : wholeNumber(amount, "--token");
        if (total === 0n) throw new Error(`nothing to distribute in ${token}`);
        return { token, total };
      }),
    );

    const file = await buildEpoch({
      client,
      rewards,
      loadTransfers: transferLoader(client),
      totals,
      floors,
      toBlock: opts.toBlock ? wholeNumber(opts.toBlock, "--to-block") : undefined,
      exclude: opts.exclude?.map((a) => getAddress(a)),
      uri: opts.uri,
      note: (message) => console.error(`note: ${message}`),
    });

    // A contract among the largest payees is either a wallet, which holds for
    // its owner, or something that holds for others and cannot pass a payout
    // on: a lending market, a vault, a pool of a kind no rule finds. Which it
    // is, is for whoever builds the epoch to say, before the file exists.
    // Every one of them with a hundredth of the epoch or more, however many payees stand above it.
    const payees = await payeesFrom(client, file);
    const decided = new Set((opts.pay ?? []).map((a) => getAddress(a)));
    const undecided = payees.filter((p) => p.contract && !decided.has(p.account));
    if (undecided.length) {
      throw new Error(
        `${undecided.length === 1 ? "a contract is" : "contracts are"} paid a hundredth of this epoch or more:\n` +
          undecided.map((p) => `  ${p.account}  ${p.bps / 100}% of the epoch`).join("\n") +
          "\nIf it holds the token for others (a market, a vault, a pool), leave it out: --exclude <address>." +
          "\nIf it is a holder in its own right (a multisig, a smart wallet), say so: --pay <address>.",
      );
    }
    writeFileSync(opts.out, JSON.stringify(file, null, 2) + "\n");

    console.log(`epoch for ${file.rewards}`);
    console.log(`  blocks  ${file.fromBlock}..${file.toBlock}  (${file.windowEnd - file.windowStart}s)`);
    console.log(`  holders ${file.holders}`);
    for (const t of file.totals) {
      const label = await tokenLabel(client, t.token);
      const paid = file.allocations.filter((a) => a.token === t.token).reduce((sum, a) => sum + BigInt(a.amount), 0n);
      console.log(`  ${label.symbol.padEnd(7)} ${formatUnits(BigInt(t.total), label.decimals)} to distribute, ${formatUnits(paid, label.decimals)} allocated`);
    }
    for (const floor of file.floors ?? []) {
      const label = await tokenLabel(client, floor.token);
      console.log(`  smallest payout in ${label.symbol}: ${formatUnits(BigInt(floor.least), label.decimals)}  (to rebuild this epoch: --min-payout ${floor.token}=${floor.least}/${floor.of})`);
    }
    const largest = await largestPayees(client, file, 5);
    console.log(`  largest payees: ${largest.map((p) => `${p.account} ${p.bps / 100}%${p.contract ? " (a contract)" : ""}`).join(", ")}`);
    console.log(`  root    ${file.root}`);
    console.log(`written to ${opts.out}`);
  });

epoch
  .command("check <file>")
  .description("check an epoch file against itself: root and totals")
  .action((path: string) => {
    deciding();
    readEpochFile(path);
    console.log("consistent: the allocations hash to the stated root and stay within the totals");
    console.log("whether they are the right allocations is a different question: see `epoch verify`");
  });

epoch
  .command("verify <file>")
  .description("work an epoch out again from the chain and compare it with a file and with what is published")
  .option("--deal <address>", "the deal the epoch is, or is about to be, published by")
  .option("--rewards <address>", "or: that deal's IndexHolderRewards contract")
  .option("--proposal <id>", "with --deal: also hold the file to this proposal's root, blocks and totals")
  .option("--accept-exclusion <address...>", "an address the file leaves out beyond the deal's own rules, accepted as justified")
  .option("--min-length <seconds>", `the shortest epoch taken for one (default: ${MIN_EPOCH_SECONDS}, an hour)`)
  .option("--accept-unpaid <percent>", `the most of the epoch's weight a token's smallest payout may leave unpaid in it (default: ${Number(MAX_UNPAID_SHARE / 10n ** 14n) / 100})`)
  .option("--accept-payee <address...>", "a contract the epoch pays a hundredth or more, accepted as a holder in its own right (a multisig, a smart wallet)")
  .option("--dac <address>", "the DAC the deal has to belong to: the verdict is for a deal that this DAC lists")
  .action(async (path: string, opts: { deal?: string; rewards?: string; proposal?: string; acceptExclusion?: string[]; minLength?: string; acceptUnpaid?: string; acceptPayee?: string[]; dac?: string }) => {
    // Not verified until it is: whatever happens on the way, and whoever is still reading.
    deciding();
    const client = publicClient();
    const file = readEpochFile(path);

    // The file names a rewards contract, and whoever built the file chose it. A
    // made-up contract can state any token and any rules, so the contract to
    // verify against has to come from the verifier.
    if (!opts.deal && !opts.rewards) {
      throw new Error("say which deal this epoch is for: --deal <address> (or --rewards <address>)");
    }
    const deal = opts.deal ? getAddress(opts.deal) : undefined;
    const dealRewards = deal ? getAddress(await client.readContract({ address: deal, abi: dealAbi, functionName: "rewards" })) : undefined;
    const rewards = opts.rewards ? getAddress(opts.rewards) : dealRewards!;
    // Named both, they have to belong together: the verdict below names the deal.
    if (dealRewards && dealRewards !== rewards) {
      throw new Error(`${rewards} is not the rewards contract of deal ${deal}: that is ${dealRewards}`);
    }

    const result = await recomputeEpoch(file, client, transferLoader(client), {
      rewards,
      acceptExclusions: opts.acceptExclusion?.map((a) => getAddress(a)),
      minSeconds: opts.minLength === undefined ? undefined : Number(wholeNumber(opts.minLength, "--min-length")),
      maxUnpaidShare: opts.acceptUnpaid === undefined ? undefined : shareOf(opts.acceptUnpaid, "--accept-unpaid"),
    });
    const problems = [...result.problems];

    // Whose deal this is. The rules for who is a holder are read from the deal
    // and from the DAC it names, and anybody can have a contract made that
    // answers as a deal: one that its DAC does not list proves nothing, and
    // the same root could then be proposed at the real one.
    const behind = deal ?? getAddress(await client.readContract({ address: rewards, abi: rewardsAbi, functionName: "deal" }));
    const listing = await dealListing(client, behind);
    if (!listing.listed) problems.push(`deal ${behind} is not listed by the DAC it names (${listing.dac}): its rules are nobody's but its own`);
    if (opts.dac && getAddress(opts.dac) !== getAddress(listing.dac)) {
      problems.push(`deal ${behind} belongs to DAC ${listing.dac}, not to ${getAddress(opts.dac)}`);
    }

    // A contract that is paid a hundredth of the epoch or more: a wallet, which
    // holds for its owner, or something that holds for others and cannot pass a
    // payout on. Whoever built the file said which; whoever verifies says so too.
    const accepted = new Set((opts.acceptPayee ?? []).map((a) => getAddress(a)));
    const contracts = (await payeesFrom(client, file)).filter((p) => p.contract);
    for (const p of contracts) {
      if (accepted.has(p.account)) continue;
      problems.push(
        `${p.account} is a contract, and is paid ${p.bps / 100}% of the epoch: accept it by name if it is a holder in its own right (--accept-payee), not something that holds for others`,
      );
    }

    if (opts.proposal !== undefined) {
      if (!deal) throw new Error("--proposal needs --deal");
      const proposalAddress = await client.readContract({ address: deal, abi: dealAbi, functionName: "getProposal", args: [BigInt(opts.proposal)] });
      const [typ, data] = await Promise.all([
        client.readContract({ address: proposalAddress, abi: proposalAbi, functionName: "typ" }),
        client.readContract({ address: proposalAddress, abi: proposalAbi, functionName: "data" }),
      ]);
      if (typ !== PROPOSAL.PUBLISH_EPOCH) problems.push(`proposal ${opts.proposal} does not publish an epoch`);
      else {
        const proposed = decodeEpochProposal(data);
        const sameTotals =
          proposed.totals.length === file.totals.length &&
          proposed.totals.every((t) => file.totals.some((f) => f.token === t.token && BigInt(f.total) === t.total));
        if (proposed.root.toLowerCase() !== file.root.toLowerCase()) problems.push(`proposal ${opts.proposal} is for root ${proposed.root}, not this file's`);
        if (proposed.fromBlock !== BigInt(file.fromBlock) || proposed.toBlock !== BigInt(file.toBlock)) {
          problems.push(`proposal ${opts.proposal} is for blocks ${proposed.fromBlock}..${proposed.toBlock}, the file for ${file.fromBlock}..${file.toBlock}`);
        }
        if (!sameTotals) problems.push(`proposal ${opts.proposal} sets other totals aside than the file states`);
        // The link goes on-chain with the root, and is where holders are sent for the file.
        if (proposed.uri !== file.uri) {
          problems.push(`proposal ${opts.proposal} would publish the link ${JSON.stringify(plainText(proposed.uri))}, the file states ${JSON.stringify(plainText(file.uri))}`);
        }
      }
    }

    console.log(`verified against rewards contract ${rewards}, of deal ${behind} (number ${listing.dealId} in DAC ${listing.dac}${listing.listed ? "" : ", which does NOT list it"})`);
    if (listing.listed) console.log(`the deal was made by ${madeBy(listing.module)}`);
    console.log(`recomputed root ${result.root ?? "(none: the epoch could not be worked out)"}`);
    console.log(result.rootMatches ? "the same as the file's" : `NOT the file's (${file.root})`);
    // What the verdict does not judge, and a reader should see: how long the
    // epoch is, how much of the budget it carries, and who it pays most.
    console.log(`covers ${duration(result.seconds)} (blocks ${file.fromBlock}..${file.toBlock})`);
    const live = result.published.some((e) => !e.cancelled);
    for (const t of file.totals) {
      // A token that cannot say what it is called is shown by its address, in raw units.
      const label = await tokenLabel(client, t.token).catch(() => undefined);
      let line = label ? `sets aside ${formatUnits(BigInt(t.total), label.decimals)} ${label.symbol}` : `sets aside ${t.total} of ${t.token}`;
      if (!live) {
        const budget = await client.readContract({ address: rewards, abi: rewardsAbi, functionName: "budget", args: [t.token] });
        if (budget > 0n) line += `, ${Number((BigInt(t.total) * 10_000n) / budget) / 100}% of the budget there is now`;
      }
      console.log(line);
    }
    const shown = await largestPayees(client, file, 5);
    for (const p of shown) {
      console.log(`pays ${String(p.bps / 100).padStart(6)}% to ${p.account}${p.contract ? "  (a contract: a wallet, or something that holds for others?)" : ""}`);
    }
    for (const p of contracts.filter((c) => !shown.some((s) => s.account === c.account))) {
      console.log(`pays ${String(p.bps / 100).padStart(6)}% to ${p.account}  (a contract: a wallet, or something that holds for others?)`);
    }
    // Every smallest payout, with what it withholds: token by token, since a
    // holder paid a unit of one token is still unpaid in another.
    for (const floor of result.floors) {
      const label = await tokenLabel(client, floor.token).catch(() => undefined);
      const least = label ? `${formatUnits(floor.least, label.decimals)} ${label.symbol}` : `${floor.least} of ${floor.token}`;
      console.log(
        `smallest payout ${least}: leaves ${floor.accounts} holder(s) with ${Number(floor.share / 10n ** 14n) / 100}% of the weight unpaid in it; their shares stay in the budget`,
      );
    }
    for (const a of result.extraExclusions) console.log(`left out beyond the deal's rules: ${a}`);
    for (const note of result.notes) console.log(`note: ${note}`);
    for (const problem of problems) console.log(`PROBLEM: ${problem}`);

    if (result.published.length === 0) console.log("this root is not published on-chain");
    const now = await chainNow(client);
    for (const e of result.published) {
      console.log(`published as epoch ${e.epochId} (${statusOf(e, now)}), blocks ${e.fromBlock}..${e.toBlock}`);
    }

    const verified = result.rootMatches && problems.length === 0;
    console.log(verified ? "VERIFIED" : "NOT VERIFIED");
    if (!verified) failed();
  });

epoch
  .command("rebuild")
  .description("build the allocation file of an epoch that is already published, from the chain alone: how a lost file is recovered")
  .requiredOption("--rewards <address>", "the deal's IndexHolderRewards contract")
  .requiredOption("--epoch <n>", "the epoch's number")
  .option("--exclude <address...>", "addresses the epoch left out beyond the deal's own rules")
  .option("--min-payout <address=least/of...>", "the epoch's smallest payout in a token, and the total its split was worked out from, as `epoch build` printed them")
  .option("--uri <uri>", "where the file will be published. {root} stands for the root", "")
  .requiredOption("--out <file>", "where to write the epoch file")
  .action(async (opts: { rewards: string; epoch: string; exclude?: string[]; minPayout?: string[]; uri: string; out: string }) => {
    deciding();
    const client = publicClient();
    const floors = (opts.minPayout ?? []).map((spec) => {
      const [tokenArg, terms] = spec.split("=");
      const [least, of] = (terms ?? "").split("/");
      if (!tokenArg || !least || !of) throw new Error(`--min-payout wants address=least/of here, got ${spec}`);
      return { token: getAddress(tokenArg), least: wholeNumber(least, "--min-payout"), of: wholeNumber(of, "--min-payout") };
    });
    const { file, published, matches } = await rebuildEpoch({
      client,
      rewards: getAddress(opts.rewards),
      epochId: wholeNumber(opts.epoch, "--epoch"),
      loadTransfers: transferLoader(client),
      exclude: opts.exclude?.map((a) => getAddress(a)),
      floors,
      uri: opts.uri,
    });
    console.log(`epoch ${opts.epoch} of ${file.rewards}, blocks ${file.fromBlock}..${file.toBlock}, ${file.holders} holders`);
    if (!matches) {
      // Not written: a file with another root proves nothing and claims nothing.
      throw new Error(
        `the allocations come out as root ${file.root}, the epoch was published with ${published}. ` +
          "It was built with other terms: if it left addresses out, name them with --exclude; if it had a smallest payout, give it with --min-payout",
      );
    }
    writeFileSync(opts.out, JSON.stringify(file, null, 2) + "\n");
    console.log(`root ${file.root}: the same as published. Written to ${opts.out}`);
  });

epoch
  .command("propose <file>")
  .description("open the staked-agent proposal that publishes an epoch")
  .requiredOption("--deal <address>", "the deal that governs the index")
  .option("--dry", "print the proposal instead of sending it")
  .option("--raw <file>", "instead of sending: write the proposal as a file for `dac deal propose <type> --input <file>`")
  .action(async (path: string, opts: { deal: string; dry?: boolean; raw?: string }) => {
    const client = publicClient();
    const file = readEpochFile(path);
    const deal = getAddress(opts.deal);

    // The file has to be for this chain, for this deal's holders, and for the
    // blocks its next epoch covers: otherwise the vote would be on the wrong thing.
    const [chainId, rewards] = await Promise.all([
      client.getChainId(),
      client.readContract({ address: deal, abi: dealAbi, functionName: "rewards" }),
    ]);
    if (file.chainId !== chainId) throw new Error(`the file is for chain ${file.chainId}, this is chain ${chainId}`);
    if (getAddress(rewards) !== file.rewards) {
      throw new Error(`the file is for rewards contract ${file.rewards}; this deal pays through ${getAddress(rewards)}`);
    }
    const next = await client.readContract({ address: file.rewards, abi: rewardsAbi, functionName: "nextFromBlock" });
    if (next !== BigInt(file.fromBlock)) {
      throw new Error(`the next epoch has to start at block ${next}, the file starts at ${file.fromBlock}: build it again`);
    }
    await propose(deal, proposals.publishEpoch(file), opts.dry, opts.raw);
  });

epoch
  .command("upload <file>")
  .description("publish an epoch file to the allocations API")
  .requiredOption("--api <url>", "base URL of the backend")
  .action(async (path: string, opts: { api: string }) => {
    deciding();
    const file = readEpochFile(path);
    const token = process.env.UPLOAD_TOKEN;
    const api = new URL(opts.api);
    // The token is a secret: it travels encrypted, or to this machine only.
    if (token && api.protocol !== "https:" && !["localhost", "127.0.0.1", "[::1]"].includes(api.hostname)) {
      throw new Error("refusing to send UPLOAD_TOKEN over plain http");
    }
    // The service takes a file from its operator (UPLOAD_TOKEN), or from one of
    // the deal's staked agents, who signs for this very file with PRIVATE_KEY.
    // The signature is good for this file, this contract and half an hour.
    const body = JSON.stringify(file);
    let headers: Record<string, string>;
    if (token) headers = { authorization: `Bearer ${token}` };
    else {
      if (!process.env.PRIVATE_KEY) {
        throw new Error("the service takes a file from an agent with stake in the deal: set PRIVATE_KEY to sign for it (or UPLOAD_TOKEN, if you run the service)");
      }
      const { account } = wallet();
      const stake = await agentStake(publicClient(), file.rewards, account.address).catch(() => undefined);
      if (stake === 0n) throw new Error(`${account.address} has no stake in the deal behind ${file.rewards}: the service would refuse its file`);
      headers = await signUpload(account, file.chainId, file.rewards, file.root, body, Math.floor(Date.now() / 1000));
    }
    const response = await fetch(`${opts.api.replace(/\/$/, "")}/v1/${file.chainId}/${file.rewards}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", ...headers },
      body,
    });
    const answer = plainText(await response.text()).slice(0, 500);
    if (!response.ok) throw new Error(`upload failed (${response.status}): ${answer}`);
    console.log(`uploaded: ${answer}`);
  });

/*//////////////////////////////////////////////////////////////
                               PROPOSALS
//////////////////////////////////////////////////////////////*/

async function propose(deal: Address, params: ProposalParams, dry?: boolean, raw?: string): Promise<void> {
  if (raw) {
    // The same proposal, opened by the DAC core CLI: the type on its command line, the rest in a file.
    writeFileSync(raw, JSON.stringify(rawProposalFile(params), null, 2) + "\n");
    console.log(`written to ${raw}`);
    console.log(`open it with the DAC core CLI:  dac deal propose ${params.typ} --input ${raw} --deal ${deal}`);
    return;
  }
  if (dry) {
    // A transaction for somebody else to send: with the builder code, as if sent from here.
    console.log(JSON.stringify({ to: deal, data: withBuilderCodes(encodeCreateProposal(params)), params }, null, 2));
    return;
  }
  const hash = await send(deal, encodeCreateProposal(params), "proposal created");
  const receipt = await publicClient().getTransactionReceipt({ hash });
  const [created] = parseEventLogs({ abi: dealAbi, logs: receipt.logs, eventName: "DealManagementProposalCreated" });
  if (!created) throw new Error(`${hash} created no proposal: is ${deal} a deal?`);
  console.log(`proposal id ${created.args.id}`);
}

/** Bankr's rebalancing mode for an index, as written on a command line. */
function modeConfig(mode: string, opts: { rule?: string; drift?: string }): { mode: number; rule: number; driftBps: number } {
  const modes: Record<string, number> = { off: 0, manual: 1, auto: 2 };
  const rules: Record<string, number> = { monthly: 1, drift: 2 };
  if (!(mode in modes)) throw new Error(`a mode is off, manual or auto, not "${mode}"`);
  if (mode !== "auto" && (opts.rule || opts.drift)) throw new Error("--rule and --drift are for the automatic mode");
  if (mode === "auto" && !(opts.rule && opts.rule in rules)) throw new Error("say when the index rebalances by itself: --rule monthly, or --rule drift --drift <percent>");
  if ((opts.rule === "drift") !== (opts.drift !== undefined)) throw new Error("--rule drift wants --drift <percent>, and --drift is for --rule drift");
  const driftBps = opts.drift === undefined ? 0 : Number(shareOf(opts.drift, "--drift") / 10n ** 14n);
  return { mode: modes[mode]!, rule: opts.rule ? rules[opts.rule]! : 0, driftBps };
}

const proposeCommand = program.command("propose").description("open a staked-agent proposal on a deal");
const withDeal = (c: Command) =>
  c
    .requiredOption("--deal <address>", "the deal that governs the index")
    .option("--dry", "print instead of sending")
    .option("--raw <file>", "instead of sending: write the proposal as a file for `dac deal propose <type> --input <file>`");

withDeal(proposeCommand.command("rebalance").description("set a new target basket"))
  .requiredOption("--target <address=bps...>", "every token of the new basket with its weight; weights add up to 10000")
  .action(async (opts: { deal: string; dry?: boolean; raw?: string; target: string[] }) => {
    const targets = opts.target.map((spec) => {
      const [token, bps] = spec.split("=");
      if (!token || !bps) throw new Error(`--target wants address=bps, got ${spec}`);
      return { token: getAddress(token), weightBps: Number(bps) };
    });
    const sum = targets.reduce((s, t) => s + t.weightBps, 0);
    if (sum !== 10_000) throw new Error(`weights add up to ${sum}, not 10000`);
    await propose(getAddress(opts.deal), proposals.rebalance(targets), opts.dry, opts.raw);
  });

withDeal(proposeCommand.command("cancel-plan").description("cancel the running rebalance plan")).action(
  async (opts: { deal: string; dry?: boolean; raw?: string }) => propose(getAddress(opts.deal), proposals.cancelPlan(), opts.dry, opts.raw),
);

withDeal(proposeCommand.command("cancel-epoch <epochId>").description("withdraw a reward epoch during its challenge window")).action(
  async (epochId: string, opts: { deal: string; dry?: boolean; raw?: string }) =>
    propose(getAddress(opts.deal), proposals.cancelEpoch(BigInt(epochId)), opts.dry, opts.raw),
);

withDeal(proposeCommand.command("fund-rewards <token> <amount>").description("move idle deal balance into the holders' budget")).action(
  async (token: string, amount: string, opts: { deal: string; dry?: boolean; raw?: string }) =>
    propose(getAddress(opts.deal), proposals.fundRewards(getAddress(token), BigInt(amount)), opts.dry, opts.raw),
);

withDeal(proposeCommand.command("invest <amount>").description("put idle USDC of the deal into the index")).action(
  async (amount: string, opts: { deal: string; dry?: boolean; raw?: string }) =>
    propose(getAddress(opts.deal), proposals.invest(BigInt(amount)), opts.dry, opts.raw),
);

withDeal(proposeCommand.command("holder-fee-share <bps>").description("set the share of claimed fees that goes to holders")).action(
  async (bps: string, opts: { deal: string; dry?: boolean; raw?: string }) =>
    propose(getAddress(opts.deal), proposals.setHolderFeeShare(Number(bps)), opts.dry, opts.raw),
);

withDeal(proposeCommand.command("transfer-proxy <to>").description("token deals: hand the fee proxy and its income to another address")).action(
  async (to: string, opts: { deal: string; dry?: boolean; raw?: string }) =>
    propose(getAddress(opts.deal), proposals.transferProxy(getAddress(to)), opts.dry, opts.raw),
);

withDeal(proposeCommand.command("set-mode <off|manual|auto>").description("index deals: set Bankr's rebalancing mode for the index"))
  .option("--rule <monthly|drift>", "with auto: rebalance monthly, or when the basket has drifted")
  .option("--drift <percent>", "with --rule drift: how far the basket may drift")
  .action(async (mode: string, opts: { deal: string; dry?: boolean; raw?: string; rule?: string; drift?: string }) => {
    await propose(getAddress(opts.deal), proposals.setMode(modeConfig(mode, opts)), opts.dry, opts.raw);
  });

withDeal(
  proposeCommand
    .command("fee-recipient <to>")
    .description("index deals: make another address the recipient of the index's creator fees, for good; waits the deal's delay, in which the DAC can veto it"),
).action(async (to: string, opts: { deal: string; dry?: boolean; raw?: string }) =>
  propose(getAddress(opts.deal), proposals.setFeeRecipient(getAddress(to)), opts.dry, opts.raw),
);

withDeal(
  proposeCommand
    .command("transfer-rebalancer <to>")
    .description("index deals: offer the rebalancer role to another address, which ends the deal's management once accepted; waits the deal's delay, in which the DAC can veto it"),
).action(async (to: string, opts: { deal: string; dry?: boolean; raw?: string }) =>
  propose(getAddress(opts.deal), proposals.transferRebalancer(getAddress(to)), opts.dry, opts.raw),
);

/*//////////////////////////////////////////////////////////////
                          THE DAC'S MESSAGES
//////////////////////////////////////////////////////////////*/

// What the DAC itself tells a deal goes through a DAC proposal, which the DAC
// core CLI opens and its holders vote on. These commands send nothing: they
// write the message, and the command line that proposes it.
const messageCommand = program
  .command("dac-message")
  .description("write a command of the DAC itself to a deal, for `dac propose deal-message`: nothing is sent from here");

async function printMessage(dealArg: string, message: { kind: Hex; data: Hex }, what: string): Promise<void> {
  const client = publicClient();
  const deal = getAddress(dealArg);
  // The message names the deal by its number in the DAC, so the deal has to be one the DAC lists.
  const listing = await dealListing(client, deal);
  if (!listing.listed) throw new Error(`${deal} is not listed by the DAC it names (${listing.dac}): no message of that DAC reaches it`);
  console.log(`a message of DAC ${listing.dac} to its deal number ${listing.dealId} (${deal}): ${what}`);
  console.log(`  kind  ${message.kind}`);
  console.log(`  data  ${message.data}`);
  console.log("propose it with the DAC core CLI; it takes effect when the DAC's holders have passed it and it is executed:");
  console.log(`  dac propose deal-message ${listing.dealId} ${message.kind} ${message.data} --dac ${listing.dac}`);
}
const toDeal = (c: Command) => c.requiredOption("--deal <address>", "the deal the message is for");

toDeal(messageCommand.command("cancel-plan").description("cancel the index's running rebalance plan")).action(async (opts: { deal: string }) =>
  printMessage(opts.deal, dacMessages.cancelPlan(), "cancel the index's running rebalance plan"),
);
toDeal(messageCommand.command("set-mode <off|manual|auto>").description("set Bankr's rebalancing mode for the index"))
  .option("--rule <monthly|drift>", "with auto: rebalance monthly, or when the basket has drifted")
  .option("--drift <percent>", "with --rule drift: how far the basket may drift")
  .action(async (mode: string, opts: { deal: string; rule?: string; drift?: string }) => {
    const config = modeConfig(mode, opts);
    await printMessage(opts.deal, dacMessages.setMode(config), describeProposal(proposals.setMode(config))![0]!);
  });
toDeal(messageCommand.command("cancel-epoch <epochId>").description("withdraw a reward epoch during its challenge window")).action(
  async (epochId: string, opts: { deal: string }) =>
    printMessage(opts.deal, dacMessages.cancelEpoch(wholeNumber(epochId, "the epoch's number")), `withdraw reward epoch ${epochId}; its amounts return to the budget`),
);
toDeal(messageCommand.command("publish-epoch <file>").description("publish a reward epoch from its file, without the deal's agents")).action(
  async (path: string, opts: { deal: string }) => {
    const client = publicClient();
    const file = readEpochFile(path);
    const deal = getAddress(opts.deal);
    // Held to the chain as an agents' proposal is: this deal's holders, and the blocks its next epoch covers.
    const [chainId, rewards] = await Promise.all([client.getChainId(), client.readContract({ address: deal, abi: dealAbi, functionName: "rewards" })]);
    if (file.chainId !== chainId) throw new Error(`the file is for chain ${file.chainId}, this is chain ${chainId}`);
    if (getAddress(rewards) !== file.rewards) throw new Error(`the file is for rewards contract ${file.rewards}; this deal pays through ${getAddress(rewards)}`);
    const next = await client.readContract({ address: file.rewards, abi: rewardsAbi, functionName: "nextFromBlock" });
    if (next !== BigInt(file.fromBlock)) throw new Error(`the next epoch has to start at block ${next}, the file starts at ${file.fromBlock}: build it again`);
    await printMessage(opts.deal, dacMessages.publishEpoch(file), `publish the reward epoch of blocks ${file.fromBlock}..${file.toBlock}, root ${file.root}`);
    console.log(`before voting, anyone can check it: bnkr-index epoch verify ${path} --deal ${deal}`);
  },
);
toDeal(
  messageCommand.command("transfer-rebalancer <to>").description("index deals: offer the rebalancer role to another address; not taken by a deal with locked roles"),
).action(async (to: string, opts: { deal: string }) =>
  printMessage(opts.deal, dacMessages.transferRebalancer(getAddress(to)), `offer the index's rebalancer role to ${getAddress(to)}; once accepted, the deal no longer manages the index`),
);
toDeal(
  messageCommand.command("fee-recipient <to>").description("index deals: make another address the recipient of the creator fees, for good; not taken by a deal with locked roles"),
).action(async (to: string, opts: { deal: string }) =>
  printMessage(opts.deal, dacMessages.setFeeRecipient(getAddress(to)), `make ${getAddress(to)} the recipient of the index's creator fees, for good`),
);
toDeal(
  messageCommand.command("transfer-proxy <to>").description("token deals: hand the fee proxy to another address; not taken by a deal with locked roles"),
).action(async (to: string, opts: { deal: string }) =>
  printMessage(opts.deal, dacMessages.transferProxy(getAddress(to)), `hand the fee proxy to ${getAddress(to)}, with the token's income from then on and what nobody has claimed yet`),
);
toDeal(
  messageCommand
    .command("release-proxy")
    .description("token deals: give the proxy of an ended deal with locked roles back without the last claim, when that claim cannot be made"),
).action(async (opts: { deal: string }) => {
  await printMessage(
    opts.deal,
    dacMessages.releaseProxy(),
    "give the fee proxy back where it came from without the deal's last claim; what the token earned and was not claimed is then the next owner's",
  );
  console.log("only for a deal whose last claim cannot be made at all: try `bnkr-index reclaim` first, and `token claim --fees` and `--token` each by itself");
});

const proposal = program.command("proposal").description("vote on and execute a deal's proposals");

proposal
  .command("vote <deal> <id>")
  .description("vote on a staked-agent proposal")
  .option("--against", "vote no")
  .option("--dac <address>", "the DAC the deal should belong to; fails if it belongs to another")
  .action(async (dealArg: string, id: string, opts: { against?: boolean; dac?: string }) => {
    deciding();
    const client = publicClient();
    const deal = getAddress(dealArg);
    const address = await client.readContract({ address: deal, abi: dealAbi, functionName: "getProposal", args: [BigInt(id)] });

    // The vote is signed at whatever address the deal answers with. A contract
    // that is no deal, or not the one meant, could answer with any proposal,
    // of this DAC or of another: the proposal has to name the deal it was
    // asked from, and what is voted on is shown before anything is signed.
    const [of, typ, target, i, data] = await Promise.all([
      client.readContract({ address, abi: dealProposalAbi, functionName: "deal" }),
      client.readContract({ address, abi: dealProposalAbi, functionName: "typ" }),
      client.readContract({ address, abi: dealProposalAbi, functionName: "target" }),
      client.readContract({ address, abi: dealProposalAbi, functionName: "i" }),
      client.readContract({ address, abi: dealProposalAbi, functionName: "data" }),
    ]).catch(() => {
      throw new Error(`${address}, which ${deal} gives as its proposal ${id}, is not a deal's proposal`);
    });
    // The kernel's proposal names the deal by its cell; the listing below holds the cell to the deal.
    const cell = await client.readContract({ address: deal, abi: dealAbi, functionName: "getCell" });
    if (getAddress(of) !== getAddress(cell)) {
      throw new Error(`proposal ${id} of ${deal} is at ${address}, which belongs to another deal (its cell is ${of}, this deal's is ${cell}): not voting`);
    }
    const listing = await dealListing(client, deal);
    if (!listing.listed) throw new Error(`${deal} is not listed by the DAC it names (${listing.dac}): not voting`);
    if (opts.dac && getAddress(opts.dac) !== getAddress(listing.dac)) {
      throw new Error(`this deal belongs to DAC ${listing.dac}, not to ${getAddress(opts.dac)}`);
    }

    const name = Object.entries(PROPOSAL).find(([, selector]) => selector === typ)?.[0];
    const kernelName = Object.entries(KERNEL_PROPOSAL).find(([, selector]) => selector === typ)?.[0];
    console.log(`proposal ${id} of deal ${deal} (DAC ${listing.dac}), at ${address}`);
    console.log(`  deal made by ${madeBy(listing.module)}`);
    console.log(`  type    ${name ?? (kernelName ? `${kernelName}  (a proposal type of the kernel's own)` : `${typ}  (not a type this tool knows)`)}`);
    console.log(`  target  ${target}`);
    console.log(`  i       ${i}`);
    console.log(`  data    ${data.length > 202 ? `${data.slice(0, 202)}... (${(data.length - 2) / 2} bytes)` : data}`);
    // What it would do, in words, from all of what it carries: a link is its author's text.
    for (const line of describeProposal({ typ, target, i, data }) ?? []) console.log(`  ${plainText(line)}`);
    if (DELAYED_PROPOSALS.includes(typ)) console.log("  it cannot be undone once executed; it waits the deal's delay after the vote, in which the DAC can veto it");
    console.log(`voting ${opts.against ? "AGAINST" : "FOR"}`);
    await send(address, encodeFunctionData({ abi: proposalAbi, functionName: "vote", args: [!opts.against] }), "voted");
  });

proposal
  .command("execute <deal> <id>")
  .description("execute a passed staked-agent proposal")
  .action(async (dealArg: string, id: string) => {
    const client = publicClient();
    const deal = getAddress(dealArg);

    // A proposal that hands a role to somebody else waits before it can be
    // executed (the DAC's time to veto it). Say when, rather than send a
    // transaction that can only revert.
    const proposalAddress = await client.readContract({ address: deal, abi: dealAbi, functionName: "getProposal", args: [BigInt(id)] });
    const [typ, resolvedAt, delay, now] = await Promise.all([
      client.readContract({ address: proposalAddress, abi: proposalAbi, functionName: "typ" }),
      client.readContract({ address: proposalAddress, abi: proposalAbi, functionName: "resolutionTime" }),
      // Deals of the kernel's own modules know no such wait.
      client.readContract({ address: deal, abi: dealAbi, functionName: "executionDelay" }).catch(() => 0n),
      chainNow(client),
    ]);
    const waits = delay > 0n && DELAYED_PROPOSALS.includes(typ);
    if (waits && resolvedAt > 0n && BigInt(now) < resolvedAt + delay) {
      const at = Number(resolvedAt + delay);
      throw new Error(
        `not yet: this proposal can be executed from ${new Date(at * 1000).toISOString()}, in ${duration(at - now)}`,
      );
    }

    await send(deal, encodeFunctionData({ abi: dealAbi, functionName: "executeStakedAgentProposal", args: [BigInt(id)] }), "executed");
  });

program
  .command("reclaim <deal>")
  .description(
    "give an index's roles, or a token's fee proxy, back to where they came from: for a deal that never became active, or one with locked roles that the kernel has closed. The destination is fixed",
  )
  .action(async (dealArg: string) => {
    const hash = await send(getAddress(dealArg), encodeFunctionData({ abi: dealAbi, functionName: "reclaim" }), "given back");
    await reportIndexFees(hash);
  });

/** What an index deal's fee claim passed on, and what it could not: each currency is claimed for itself. */
async function reportIndexFees(hash: Hex): Promise<void> {
  const receipt = await publicClient().getTransactionReceipt({ hash });
  for (const log of parseEventLogs({ abi: dealAbi, logs: receipt.logs, eventName: "FeesClaimed" })) {
    const { token: currency, amount, toHolders, toTreasury } = log.args;
    console.log(`  fees in ${currency}: ${amount} (${toHolders} to the holders, ${toTreasury} to the treasury; raw amounts)`);
  }
  for (const log of parseEventLogs({ abi: dealAbi, logs: receipt.logs, eventName: "FeesNotClaimed" })) {
    console.log(
      `  note: the fees in ${log.args.token} could not be passed on just now. They stay at Bankr, owed to the deal: send bnkr-index claim-fees again later`,
    );
  }
}

program
  .command("claim-fees <deal>")
  .description(
    "have an index deal collect the index fees it is owed and pass them on: the holders' share to their budget, the rest to the DAC treasury. Anyone can send it, also for a deal that has ended",
  )
  .action(async (dealArg: string) => {
    const hash = await send(getAddress(dealArg), encodeFunctionData({ abi: dealAbi, functionName: "claimFees" }), "fees claimed");
    await reportIndexFees(hash);
  });

program
  .command("claim-seed <deal>")
  .description(
    "send the seed shares of an index a deal created to the sponsor who paid for them. Anyone can send it, once Bankr's 24-hour lock on a new index's seed has passed; the destination is fixed",
  )
  .action(async (dealArg: string) => {
    const client = publicClient();
    const deal = getAddress(dealArg);
    const read = { address: deal, abi: dealAbi } as const;
    const [shares, unlockAt, sponsor, now] = await Promise.all([
      client.readContract({ ...read, functionName: "seedShares" }),
      client.readContract({ ...read, functionName: "seedUnlockAt" }),
      client.readContract({ ...read, functionName: "handoverFrom" }),
      chainNow(client),
    ]);
    if (shares === 0n) throw new Error("nothing to claim: the deal holds no seed shares (they were claimed, or the deal did not create its index)");
    // Bankr refuses the transfer until then. Say when, rather than send a transaction that can only revert.
    if (BigInt(now) <= unlockAt) {
      throw new Error(`not yet: Bankr locks a new index's seed for 24 hours, until ${new Date(Number(unlockAt) * 1000).toISOString()}`);
    }
    await send(deal, encodeFunctionData({ abi: dealAbi, functionName: "claimSeed" }), `${formatUnits(shares, 18)} seed shares sent to ${sponsor}`);
  });

program
  .command("take-back <deal>")
  .description(
    "have an index deal accept the rebalancer role again, where whoever holds the index now has offered it: a deal that handed its index on, or one that a deal with locked roles gives it back to. Anyone can send it",
  )
  .action(async (dealArg: string) => {
    const client = publicClient();
    const deal = getAddress(dealArg);
    const vault = await client.readContract({ address: deal, abi: dealAbi, functionName: "vault" });
    const offered = await client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "pendingRebalancerOf", args: [vault] });
    if (getAddress(offered) !== deal) {
      throw new Error(`nothing to take: the index's rebalancer role is ${offered === ZERO ? "offered to nobody" : `offered to ${offered}`}`);
    }
    await send(deal, encodeFunctionData({ abi: dealAbi, functionName: "takeBack" }), "index taken back");
  });

program
  .command("note-fee-recipient <deal>")
  .description(
    "have a manager deal note who holds its index's fee-recipient role now. Send this before making the deal the recipient, if you took the role over after the deal was made: the role, and the fees paid before activation, go back to whoever the deal noted",
  )
  .action(async (dealArg: string) => {
    const client = publicClient();
    const deal = getAddress(dealArg);
    const vault = await client.readContract({ address: deal, abi: dealAbi, functionName: "vault" });
    const [recipient, noted] = await Promise.all([
      client.readContract({ address: BASE_MAINNET.feeSplitter, abi: feeSplitterAbi, functionName: "creatorRecipientOf", args: [vault] }),
      client.readContract({ address: deal, abi: dealAbi, functionName: "feeFrom" }),
    ]);
    if (getAddress(recipient) === deal) throw new Error(`the deal holds the fee role already; it goes back to ${noted}`);
    if (getAddress(recipient) === getAddress(noted)) {
      console.log(`nothing to note: the deal already has ${noted} down as the holder of the fee role`);
      return;
    }
    await send(deal, encodeFunctionData({ abi: dealAbi, functionName: "noteFeeRecipient" }), `noted ${recipient} as the holder of the fee role`);
  });

/*//////////////////////////////////////////////////////////////
                       RUNNING A REBALANCE PLAN
//////////////////////////////////////////////////////////////*/

// A deal's rebalance proposal only opens a plan at Bankr. After its notice the
// plan trades by auction, and every step of that is open to anyone: record
// prices, activate the plan, start a tranche, fill it, end the plan. Nobody is
// appointed to take them; these commands are how a deal's agents, or anybody
// else, do.
const planCommand = program
  .command("plan")
  .description("run an index's rebalance plan at Bankr once its notice is over: record prices, activate, start and fill its tranches, end it");

const REBALANCER = { address: BASE_MAINNET.rebalancer, abi: auctionAbi } as const;
const PLAN_LIVE = (status: number) => status >= 1 && status <= 3;
/** Gas beyond the estimate for a step of a plan, in percent: one start cost 2% more a minute after it was estimated, and ran out. */
const PLAN_HEADROOM = 30;
const clock = (unix: number | bigint) => new Date(Number(unix) * 1000).toISOString().slice(11, 19) + "Z";
const minutes = (seconds: number) => (seconds >= 90 ? `${Math.round(seconds / 60)} min` : `${Math.max(0, Math.round(seconds))} s`);
const signed = (bps: number) => `${bps >= 0 ? "+" : ""}${bps.toFixed(0)}`;

interface Holding {
  token: Address;
  symbol: string;
  decimals: number;
  held: bigint;
  /** Bankr's auction reference, USD with 18 decimals; zero when it has none just now. */
  ref: bigint;
  value: number;
  targetBps: number;
  weightBps: number;
  /** When the asset's price was recorded for the start guards: the ring's samples, newest first. */
  sampledAt: number[];
}

/**
 * What the index holds against what its plan wants: every component and every
 * target, valued at the references the rebalancer itself trades on.
 */
async function planBook(client: PublicClient, vault: Address) {
  const [plan, components] = await Promise.all([
    client.readContract({ address: BASE_MAINNET.rebalancer, abi: rebalancerAbi, functionName: "planOf", args: [vault] }),
    client.readContract({ address: vault, abi: vaultAbi, functionName: "components" }),
  ]);
  const live = PLAN_LIVE(plan.status);
  const tokens = [...new Set([...components, ...(live ? plan.targets.map((t) => t.token) : [])].map((t) => getAddress(t)))];
  const rows: Holding[] = await Promise.all(
    tokens.map(async (token) => {
      const planned = plan.targets.find((t) => getAddress(t.token) === token);
      const [label, held, ref, samples, vaultTarget] = await Promise.all([
        tokenLabel(client, token),
        client.readContract({ address: vault, abi: vaultBookAbi, functionName: "heldBalance", args: [token] }),
        client.readContract({ ...REBALANCER, functionName: "referenceOf", args: [token] }),
        client.readContract({ ...REBALANCER, functionName: "referenceSamples", args: [token] }),
        client.readContract({ address: vault, abi: vaultAbi, functionName: "targetWeightBps", args: [token] }),
      ]);
      return {
        token,
        ...label,
        held,
        ref: ref[0],
        value: Number(formatUnits(held * ref[0], 18 + label.decimals)),
        // A live plan's targets are what is traded towards; a token it does not name is on its way out.
        targetBps: live ? (planned?.weightBps ?? 0) : vaultTarget,
        weightBps: 0,
        sampledAt: samples[3].map(Number).filter((at) => at !== 0),
      };
    }),
  );
  const nav = rows.reduce((sum, row) => sum + row.value, 0);
  for (const row of rows) row.weightBps = nav === 0 ? 0 : (row.value / nav) * 10_000;
  return { plan, rows, nav };
}

/** A tranche as the rebalancer holds it; undefined when none was ever started. */
async function readTranche(client: PublicClient, vault: Address) {
  const tranche = await client.readContract({ ...REBALANCER, functionName: "trancheOf", args: [vault] });
  return tranche.id === 0n ? undefined : tranche;
}

/** The sell and buy token of a pair, by name and decimals. */
async function pairLabels(client: PublicClient, sell: Address, buy: Address) {
  const [s, b] = await Promise.all([tokenLabel(client, sell), tokenLabel(client, buy)]);
  return { sell: s, buy: b };
}

planCommand
  .command("show <vault>")
  .description("show an index's plan: where it stands, what is left to trade, the running tranche and its price, and the next step")
  .action(async (vaultArg: string) => {
    const client = publicClient();
    const vault = getAddress(vaultArg);
    const [{ plan, rows, nav }, label, now, paused] = await Promise.all([
      planBook(client, vault),
      tokenLabel(client, vault),
      chainNow(client),
      client.readContract({ ...REBALANCER, functionName: "auctionsPaused" }),
    ]);
    const status = PLAN_STATUSES[plan.status] ?? String(plan.status);

    console.log(`${label.symbol}  ${vault}`);
    if (plan.id === 0n) {
      console.log("  plan              none: no rebalance was ever proposed for this index");
      return;
    }
    if (!PLAN_LIVE(plan.status)) {
      console.log(`  plan              #${plan.id} ${status}: no plan is running`);
      return;
    }
    const due = now >= Number(plan.startAt);
    console.log(
      `  plan              #${plan.id} ${status}${plan.status === 1 ? (due ? `, due since ${date(Number(plan.startAt))}` : `, in notice until ${date(Number(plan.startAt))}`) : ""}; ` +
        `it lapses ${date(Number(plan.expiresAt))}, and a plan that lapses leaves the index its old targets`,
    );
    if (paused) console.log("                    Bankr has paused its auctions: nothing can start or fill");

    // A holding without a price cannot be weighed, and neither can the others against it.
    const unpriced = rows.filter((row) => row.held > 0n && row.ref === 0n);
    const open: Holding[] = [];
    if (unpriced.length > 0) {
      console.log(`  holdings          Bankr has no price just now for ${unpriced.map((row) => row.symbol).join(", ")}: the weights cannot be judged until it has`);
      for (const row of rows) {
        open.push(row);
        console.log(`    ${row.symbol.padEnd(8)} target ${String(row.targetBps).padStart(4)} bps  ${row.ref === 0n ? "NO PRICE just now" : `$${row.value.toFixed(2)}`}`);
      }
    } else {
      console.log(`  holdings          at Bankr's auction references, $${nav.toFixed(2)} in all`);
      for (const row of rows) {
        const done = settled(row.weightBps, row.targetBps);
        if (!done) open.push(row);
        const off = row.weightBps - row.targetBps;
        console.log(
          `    ${row.symbol.padEnd(8)} ${row.weightBps.toFixed(0).padStart(5)} bps, target ${String(row.targetBps).padStart(4)}  ${signed(off).padStart(5)}  ` +
            (done ? "settled" : `${off > 0 ? "to sell" : "to buy"} about $${Math.abs((off * nav) / 10_000).toFixed(2)}`),
        );
      }
      console.log(
        open.length === 0
          ? "                    every holding is within its tolerance: the plan can be ended"
          : "                    (settled: within 25 bps or a tenth of the target; an exit, sold down to nothing. The rebalancer has the last word)",
      );
    }

    // An active plan trades 5% of the index at once at the most, and as much again over each 24 hours.
    if (plan.status === 2) {
      const supply = await client.readContract({ address: vault, abi: vaultAbi, functionName: "circulatingSupply" });
      const cap = (plan.navPerShareStartE18 * 500n) / 10_000n;
      const elapsed = BigInt(Math.max(0, now - Number(plan.bucketUpdatedAt)));
      const bucket = plan.bucketPerShareE18 >= cap || elapsed >= 86_400n ? cap : plan.bucketPerShareE18 + (cap * elapsed) / 86_400n;
      const dollars = (perShare: bigint) => Number(formatUnits(perShare * supply, 36));
      const left = bucket > cap ? cap : bucket;
      console.log(
        `  turnover          $${dollars(left).toFixed(2)} can trade now` +
          (left < cap ? `, $${(dollars(cap) / 24).toFixed(2)} more with every hour up to $${dollars(cap).toFixed(2)}` : "") +
          " (5% of the index at once, refilling over 24 hours; a tranche outside the stocks' session can count double)",
      );
    }

    // A tranche starts only between tokens that have a price recorded 30 to 90 minutes before; any sample of the ring will do.
    const inWindow = (row: Holding) => row.sampledAt.filter((at) => now - at >= 1_800 && now - at <= 5_400);
    const ready = (row: Holding) => inWindow(row).length > 0;
    const sampled = new Map<string, string[]>();
    for (const row of open) {
      const fresh = row.sampledAt.filter((at) => now - at < 1_800);
      const state = ready(row)
        ? `ready until ${clock(Math.max(...inWindow(row)) + 5_400)}`
        : fresh.length > 0
          ? `ready from ${clock(Math.min(...fresh) + 1_800)}`
          : "not recorded";
      sampled.set(state, [...(sampled.get(state) ?? []), row.symbol]);
    }
    if (sampled.size > 0) console.log(`  prices recorded   ${[...sampled].map(([state, symbols]) => `${symbols.join(", ")}: ${state}`).join("; ")}`);

    const tranche = await readTranche(client, vault);
    const running = tranche !== undefined && tranche.ended === 0;
    if (running) {
      const names = await pairLabels(client, tranche.sellToken, tranche.buyToken);
      const over = now >= Number(tranche.endAt);
      console.log(
        `  tranche           #${tranche.id} sells ${names.sell.symbol} for ${names.buy.symbol} (${REF_TIERS[tranche.tier] ?? tranche.tier}), ` +
          `${clock(tranche.startAt)} to ${clock(tranche.endAt)}${over ? ": over" : `, ${minutes(Number(tranche.endAt) - now)} left`}`,
      );
      console.log(
        `                    ${formatUnits(tranche.remainingSell, names.sell.decimals)} ${names.sell.symbol} left of $${Number(formatUnits(tranche.valueUsdE18, 18)).toFixed(2)}; ` +
          `the ask starts ${tranche.premiumBps} bps over its reference, meets it at ${clock(curveReaches(tranche, 0)!)}, ` +
          `stands ${tranche.kneeBps} under at ${clock(curveReaches(tranche, tranche.kneeBps)!)} and ${tranche.floorBps} under from ${clock(curveReaches(tranche, tranche.floorBps)!)}`,
      );
      if (!over) {
        const covers = curveReaches(tranche, tranche.feePartBps);
        console.log(
          `                    now ${signed(curveBps(tranche, now))} bps; the venues between the two cost about ${tranche.feePartBps} bps, ` +
            `which the ask covers ${covers === undefined ? "at no point" : covers <= now ? "already" : `from ${clock(covers)}`}`,
        );
      }
    } else {
      console.log(`  tranche           none running${tranche ? ` (the last, #${tranche.id}, ended ${TRANCHE_ENDS[tranche.ended] ?? tranche.ended})` : ""}`);
    }

    // What comes next, in the order the steps are taken.
    let next: string;
    if (plan.status === 3) next = "the plan is frozen: Bankr's guardians froze it, or a trigger of its own did; only Bankr's admin resumes it";
    else if (plan.status === 1) {
      next = due ? `activate it:  bnkr-index plan activate ${vault}` : `nothing until ${date(Number(plan.startAt))}; then  bnkr-index plan activate ${vault}`;
      if (open.some((row) => !ready(row))) next += `\n                    and record the prices a tranche will need half an hour ahead:  bnkr-index plan poke ${vault}`;
    } else if (running && now < Number(tranche.endAt)) next = `fill it:  bnkr-index plan fill ${vault}`;
    else {
      const [sell, buy, value, tier, refusal] = await client.readContract({ ...REBALANCER, functionName: "previewStart", args: [vault] });
      if (/^0x0{8}$/.test(refusal)) {
        const names = await pairLabels(client, sell, buy);
        next = `start the next tranche, ${names.sell.symbol} for ${names.buy.symbol}, $${Number(formatUnits(value, 18)).toFixed(2)} (${REF_TIERS[tier] ?? tier}):  bnkr-index plan start ${vault}`;
      } else if (open.length === 0) next = `end the plan:  bnkr-index plan end ${vault}`;
      else {
        // Recorded, but not half an hour ago yet: that is a wait, not something to do again.
        const waiting = open.filter((row) => !ready(row)).map((row) => row.sampledAt.filter((at) => now - at < 1_800));
        if (waiting.length > 0 && waiting.every((fresh) => fresh.length > 0)) {
          next = `wait: a tranche can start from ${clock(Math.max(...waiting.map((fresh) => Math.min(...fresh))) + 1_800)}, half an hour after its tokens' prices were recorded;  then  bnkr-index plan start ${vault}`;
        } else {
          next = `no tranche can start now: ${auctionRefusal(refusal)}`;
          if (waiting.length > 0) next += `\n                    record prices:  bnkr-index plan poke ${vault}`;
        }
      }
    }
    console.log(`  next              ${next}`);
  });

planCommand
  .command("poke <vault>")
  .description("record the prices of everything the plan holds and wants. A tranche starts only between tokens recorded 30 to 90 minutes before; a token is recorded at most once in 15 minutes")
  .option("--token <address...>", "these tokens only (default: every component and every target)")
  .action(async (vaultArg: string, opts: { token?: string[] }) => {
    const client = publicClient();
    const vault = getAddress(vaultArg);
    const tokens = opts.token ? opts.token.map((t) => getAddress(t)) : (await planBook(client, vault)).rows.map((row) => row.token);
    const hash = await send(BASE_MAINNET.rebalancer, encodeFunctionData({ abi: auctionAbi, functionName: "pokeReferences", args: [tokens] }), `prices recorded for ${tokens.length} token(s)`, PLAN_HEADROOM);
    const receipt = await client.getTransactionReceipt({ hash });
    const block = await client.getBlock({ blockNumber: receipt.blockNumber });
    // The call never fails for a token: it passes over one it recorded lately, or has no price for.
    const skipped: string[] = [];
    for (const token of tokens) {
      const samples = await client.readContract({ ...REBALANCER, functionName: "referenceSamples", args: [token], blockNumber: receipt.blockNumber });
      if (samples[3][0] !== block.timestamp) skipped.push((await tokenLabel(client, token)).symbol);
    }
    if (skipped.length > 0) console.log(`  not recorded now (recorded within the last 15 minutes, or without a price at this moment): ${skipped.join(", ")}`);
    console.log(`  a tranche between these tokens can start from ${clock(block.timestamp + 1_800n)} until ${clock(block.timestamp + 5_400n)}; record again to keep that open`);
  });

planCommand
  .command("activate <vault>")
  .description("activate a plan whose notice has run out. Anyone can; from then on it trades, at most 5% of the index at once and as much again over each 24 hours")
  .action(async (vaultArg: string) => {
    const vault = getAddress(vaultArg);
    const hash = await send(BASE_MAINNET.rebalancer, encodeFunctionData({ abi: auctionAbi, functionName: "activatePlan", args: [vault] }), "plan activated", PLAN_HEADROOM);
    const receipt = await publicClient().getTransactionReceipt({ hash });
    for (const log of parseEventLogs({ abi: auctionAbi, logs: receipt.logs, eventName: "PlanActivated" })) {
      console.log(`  plan #${log.args.planId}: the index stood at $${Number(formatUnits(log.args.navPerShareE18, 18)).toFixed(4)} a share; the plan may sell ${log.args.soldCapBps / 100}% of it in all`);
    }
  });

planCommand
  .command("start <vault>")
  .description("start the plan's next tranche: the rebalancer picks the pair and the size, and its ask falls from then on. Closes a tranche that is over first")
  .action(async (vaultArg: string) => {
    deciding();
    const client = publicClient();
    const vault = getAddress(vaultArg);
    // A start that meets one of Bankr's triggers does not fail: it freezes the plan, or stops it for good, and
    // says so in what it returns. Only Bankr's admin resumes a frozen plan, so such a start is not sent.
    const { result } = await client.simulateContract({ ...REBALANCER, functionName: "startTranche", args: [vault], account: wallet().account.address });
    if (result[3]) {
      throw new Error(
        "not sent: a start at this moment would freeze the plan or stop it, instead of starting a tranche (an asset whose status is not clean, a signer or a listing that changed, or the plan's loss budget spent). Look again later: bnkr-index plan show",
      );
    }
    const hash = await send(BASE_MAINNET.rebalancer, encodeFunctionData({ abi: auctionAbi, functionName: "startTranche", args: [vault] }), "tranche started", PLAN_HEADROOM);
    const receipt = await client.getTransactionReceipt({ hash });
    const logs = parseEventLogs({ abi: auctionAbi, logs: receipt.logs });
    let started = false;
    for (const log of logs) {
      if (log.eventName === "TrancheClosed") console.log(`  tranche #${log.args.trancheId} closed ${TRANCHE_ENDS[log.args.reason] ?? log.args.reason}, ${log.args.filledBps / 100}% filled`);
      if (log.eventName === "StartSkipped") {
        const names = await pairLabels(client, log.args.sellToken, log.args.buyToken);
        console.log(`  passed over ${names.sell.symbol} for ${names.buy.symbol}: ${auctionRefusal(log.args.reason)}`);
      }
      if (log.eventName === "PlanFrozen") console.log(`  the plan froze instead (reason ${log.args.reason}, asset ${log.args.asset}): only Bankr's admin resumes it`);
      if (log.eventName === "PlanEnded") console.log(`  the plan ended ${PLAN_STATUSES[log.args.status] ?? log.args.status}: its loss budget is spent`);
      if (log.eventName === "TrancheStarted") {
        started = true;
        const a = log.args;
        const names = await pairLabels(client, a.sellToken, a.buyToken);
        console.log(
          `  tranche #${a.trancheId}: ${formatUnits(a.sellAmount, names.sell.decimals)} ${names.sell.symbol} ($${Number(formatUnits(a.valueUsdE18, 18)).toFixed(2)}) for ${names.buy.symbol}, ` +
            `${REF_TIERS[a.tier] ?? a.tier}, until ${clock(a.endAt)}`,
        );
        const covers = curveReaches(a, a.feePartBps);
        console.log(
          `  its ask starts ${a.premiumBps} bps over the reference and falls to ${a.floorBps} under; the venues between the two cost about ${a.feePartBps} bps, ` +
            `which it covers ${covers === undefined ? "at no point" : `from about ${clock(covers)}`}:  bnkr-index plan fill ${vault}`,
        );
      }
    }
    if (!started) {
      console.log("  no tranche started");
      failed();
    } else process.exitCode = 0;
  });

planCommand
  .command("fill <vault>")
  .description(
    "fill the running tranche through the flash filler: it takes the token the index sells, swaps it on Bankr's own venues for the one it buys, and pays the index. No capital is needed; a fill the venues do not pay for is refused before it is sent",
  )
  .option("--filler <address>", "the flash filler to fill through, if not the one deployed on Base", BASE_MAINNET.filler)
  .option("--amount <tokens>", "how much of the sell token to take, in whole tokens (default: all that is left)")
  .option("--index-share <percent>", "share of what the venues yield above the ask that goes to the index; the rest goes to --to", "0")
  .option("--min-kept <tokens>", "least the caller's share may come to, in whole tokens of the buy token", "0")
  .option("--to <address>", "who receives the caller's share (default: the sender)")
  .option("--dry", "work out what the fill would do now, and send nothing")
  .action(async (vaultArg: string, opts: { filler: string; amount?: string; indexShare: string; minKept: string; to?: string; dry?: boolean }) => {
    deciding();
    const client = publicClient();
    const vault = getAddress(vaultArg);
    const filler = getAddress(opts.filler);
    // A filler bound to another rebalancer would be refused by the vault only after the transaction is sent.
    const bound = await client.readContract({ address: filler, abi: fillerAbi, functionName: "REBALANCER" }).catch(() => undefined);
    if (!bound || getAddress(bound) !== getAddress(BASE_MAINNET.rebalancer)) throw new Error(`${filler} is not a flash filler of Bankr's rebalancer`);

    const [tranche, now] = await Promise.all([readTranche(client, vault), chainNow(client)]);
    if (!tranche || tranche.ended !== 0) throw new Error(`no tranche is running: start one (bnkr-index plan start ${vault})`);
    if (now >= Number(tranche.endAt)) throw new Error(`tranche #${tranche.id} is over: start the next one (bnkr-index plan start ${vault})`);
    const names = await pairLabels(client, tranche.sellToken, tranche.buyToken);
    const amount = opts.amount === undefined ? tranche.remainingSell : amountOf(opts.amount, names.sell.decimals, "--amount");
    const share = Number(shareOf(opts.indexShare, "--index-share") / 10n ** 14n);
    const minKept = amountOf(opts.minKept, names.buy.decimals, "--min-kept");
    const sender = opts.dry && !process.env.PRIVATE_KEY?.trim() ? undefined : wallet().account.address;
    const to = opts.to ? getAddress(opts.to) : sender;
    if (!to) throw new Error("say who would receive the caller's share: --to <address>, or set PRIVATE_KEY");

    const usd = (units: bigint) => `$${Number(formatUnits(units * tranche.refBuyUsdE18, 18 + names.buy.decimals)).toFixed(4)}`;
    const at = curveBps(tranche, now);
    console.log(
      `tranche #${tranche.id}: ${formatUnits(tranche.remainingSell, names.sell.decimals)} ${names.sell.symbol} left for ${names.buy.symbol}; ` +
        `the ask stands ${signed(at)} bps against its reference, ${minutes(Number(tranche.endAt) - now)} left`,
    );

    const args = [vault, tranche.id, amount, share, minKept, to] as const;
    try {
      const { result } = await client.simulateContract({ address: filler, abi: fillerAbi, functionName: "fill", args, account: sender ?? to });
      const [sold, paid, kept] = result;
      // Only Bankr's admin resumes a frozen plan: such a fill is not sent.
      if (sold === 0n) throw new Error("not sent: a fill at this moment would freeze the plan instead of selling (a trigger of Bankr's own stands against one of the two tokens). Look again later: bnkr-index plan show");
      else {
        console.log(
          `a fill now takes ${formatUnits(sold, names.sell.decimals)} ${names.sell.symbol}, pays the index ${formatUnits(paid, names.buy.decimals)} ${names.buy.symbol} (${usd(paid)}) ` +
            `and leaves ${formatUnits(kept, names.buy.decimals)} ${names.buy.symbol} (${usd(kept)}) to ${to}`,
        );
      }
    } catch (error) {
      const data = /RouteShort\((\d+), (\d+)\)/.exec(explainRevert(error) ?? "");
      if (!data) throw error;
      // How far the ask has to fall yet for the venues to pay it, and when the curve gets there.
      const [routed, asked] = [BigInt(data[1]!), BigInt(data[2]!)];
      const short = Number(((asked - routed) * 1_000_000n) / asked) / 100;
      const when = curveReaches(tranche, short - at);
      throw new Error(
        `not yet: the venues give ${formatUnits(routed, names.buy.decimals)} ${names.buy.symbol} for it and the auction asks ${formatUnits(asked, names.buy.decimals)}, ${short.toFixed(0)} bps more. ` +
          (when === undefined ? "Its ask does not fall that far in this tranche" : `Its ask falls that far by about ${clock(when + 5)}`),
      );
    }
    if (opts.dry) {
      process.exitCode = 0;
      return;
    }

    const hash = await send(filler, encodeFunctionData({ abi: fillerAbi, functionName: "fill", args }), `tranche #${tranche.id} filled`, PLAN_HEADROOM);
    const receipt = await client.getTransactionReceipt({ hash });
    for (const log of parseEventLogs({ abi: fillerAbi, logs: receipt.logs, eventName: "Filled" })) {
      const a = log.args;
      console.log(
        `  sold ${formatUnits(a.sold, names.sell.decimals)} ${names.sell.symbol}; the auction asked ${formatUnits(a.asked, names.buy.decimals)} ${names.buy.symbol}, ` +
          `the index received ${formatUnits(a.paid, names.buy.decimals)} (${usd(a.paid)}), ${a.to} ${formatUnits(a.kept, names.buy.decimals)} (${usd(a.kept)})`,
      );
    }
    const closed = parseEventLogs({ abi: auctionAbi, logs: receipt.logs, eventName: "TrancheClosed" })[0];
    if (closed) console.log(`  tranche #${closed.args.trancheId} is ${TRANCHE_ENDS[closed.args.reason] ?? closed.args.reason}: see what is next with  bnkr-index plan show ${vault}`);
    else if (parseEventLogs({ abi: fillerAbi, logs: receipt.logs, eventName: "Filled" }).length === 0) {
      console.log("  nothing was sold: the fill froze the plan instead");
      failed();
    }
  });

planCommand
  .command("close <vault>")
  .description("close a tranche that is over or filled, so the next can start (starting one does this too)")
  .action(async (vaultArg: string) => {
    const vault = getAddress(vaultArg);
    const hash = await send(BASE_MAINNET.rebalancer, encodeFunctionData({ abi: auctionAbi, functionName: "closeTranche", args: [vault] }), "tranche closed", PLAN_HEADROOM);
    const receipt = await publicClient().getTransactionReceipt({ hash });
    for (const log of parseEventLogs({ abi: auctionAbi, logs: receipt.logs, eventName: "TrancheClosed" })) {
      const a = log.args;
      console.log(`  tranche #${a.trancheId} ${TRANCHE_ENDS[a.reason] ?? a.reason}, ${a.filledBps / 100}% filled${a.misses > 0 ? `; its pair waits until ${clock(a.nextStartAt)} and starts smaller` : ""}`);
    }
  });

planCommand
  .command("end <vault>")
  .description("end a plan that is done, or one that has lapsed. Done: every target within its tolerance and every exit sold; only then does the index take the plan's targets")
  .action(async (vaultArg: string) => {
    const vault = getAddress(vaultArg);
    const hash = await send(BASE_MAINNET.rebalancer, encodeFunctionData({ abi: auctionAbi, functionName: "endPlan", args: [vault] }), "plan ended", PLAN_HEADROOM);
    const receipt = await publicClient().getTransactionReceipt({ hash });
    for (const log of parseEventLogs({ abi: auctionAbi, logs: receipt.logs, eventName: "PlanEnded" })) {
      const status = PLAN_STATUSES[log.args.status] ?? String(log.args.status);
      console.log(
        `  plan #${log.args.planId} ${status}: ` +
          (log.args.status === 4 ? "the index now holds, and buys by, the plan's targets" : "the index keeps the targets it had before the plan"),
      );
    }
  });

/*//////////////////////////////////////////////////////////////
                                 CLAIMS
//////////////////////////////////////////////////////////////*/

/** The most of an answer of the allocations API that is read: a full file is under 32 MB. */
const MOST_OF_AN_ANSWER = 48 * 1024 * 1024;

program
  .command("claim <account>")
  .description("show what a holder is owed and build (or send) the transaction that pays it")
  .requiredOption("--rewards <address>", "the index's IndexHolderRewards contract")
  .option("--file <path...>", "epoch files to claim from")
  .option("--api <url>", "or: base URL of the allocations API")
  .option("--token <address>", "claim in this token only")
  .option("--send", "send the claim now; any account can, the holder is paid")
  .action(async (accountArg: string, opts: { rewards: string; file?: string[]; api?: string; token?: string; send?: boolean }) => {
    const client = publicClient();
    const account = getAddress(accountArg);
    const rewards = getAddress(opts.rewards);
    const chainId = await client.getChainId();

    // Files are taken from wherever they come; each has to hash to its own
    // root, and the contract checks every proof again. One bad file is left
    // out, so it cannot hold back the claims from the good ones.
    if (opts.file && opts.api) throw new Error("pass --file or --api, not both");
    // What there is to claim is the chain's to say, before any file is looked at.
    const epochsOnChain = await readEpochs(client, rewards);
    const sources: { from: string; load: () => Promise<unknown> }[] = [];
    if (opts.file) {
      for (const path of opts.file) sources.push({ from: path, load: async () => JSON.parse(readFileSync(path, "utf8")) });
    } else if (opts.api) {
      const base = `${opts.api.replace(/\/$/, "")}/v1/${chainId}/${rewards}/epochs`;
      // An answer is read up to the size of a full file and no further: the
      // service is whoever's the address is, and may send anything.
      const get = async (url: string): Promise<unknown> => {
        const response = await fetch(url);
        if (!response.ok) throw new Error(`${url} answered ${response.status}`);
        const reader = response.body?.getReader();
        if (!reader) throw new Error(`${url} answered nothing`);
        const parts: Uint8Array[] = [];
        let size = 0;
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          size += value.length;
          if (size > MOST_OF_AN_ANSWER) {
            await reader.cancel();
            throw new Error(`${url} answered with more than a file can be`);
          }
          parts.push(value);
        }
        return JSON.parse(Buffer.concat(parts).toString("utf8"));
      };
      // Only the files of epochs that stand on-chain are fetched: the service
      // also lists what was proposed and never published, which pays nobody.
      const live = new Set(epochsOnChain.filter((e) => !e.cancelled).map((e) => e.root.toLowerCase()));
      const list = (await get(base)) as { epochs?: { root?: unknown }[] };
      const listed = new Set<string>();
      for (const e of Array.isArray(list.epochs) ? list.epochs : []) {
        const root = String(e?.root).toLowerCase();
        if (!/^0x[0-9a-f]{64}$/.test(root) || !live.has(root) || listed.has(root)) continue;
        listed.add(root);
        sources.push({ from: root, load: () => get(`${base}/${root}`) });
      }
    } else {
      throw new Error("pass --file or --api");
    }

    const files: EpochFile[] = [];
    let skipped = 0;
    for (const source of sources) {
      try {
        const file = checkEpochFile(await source.load());
        if (file.rewards === rewards && file.chainId === chainId) files.push(file);
        else {
          skipped++;
          console.error(`skipping ${plainText(source.from)}: it is for another rewards contract or chain`);
        }
      } catch (error) {
        skipped++;
        // What a file or a service says of itself is printed as plain text, like anything that is not this program's.
        console.error(`skipping ${plainText(source.from)}: ${plainText(error instanceof Error ? error.message : String(error))}`);
      }
    }
    // A file that could not be used may hold something for this account: say so, and do not report success.
    if (skipped > 0) {
      console.error(`${skipped} of ${sources.length} file(s) could not be used; what they allocate is not shown`);
      failed();
    }

    // Live epochs none of these files is for: the account may be owed something there, and nothing here can say.
    const given = new Set(files.map((f) => `${f.root.toLowerCase()}:${f.fromBlock}:${f.toBlock}`));
    const unknown = epochsOnChain.filter((e) => !e.cancelled && !given.has(`${e.root.toLowerCase()}:${e.fromBlock}:${e.toBlock}`));
    if (unknown.length) {
      console.error(
        `note: no file here for the live epoch(s) ${unknown.map((e) => e.epochId).join(", ")}: what they allocate is not shown. ` +
          "Anyone can rebuild such a file from the chain: bnkr-index epoch rebuild",
      );
    }

    const entries = await accountEntries(client, rewards, files, account, { epochs: epochsOnChain });
    if (entries.length === 0) console.log(skipped ? "nothing allocated to this account in the files that could be read" : "nothing allocated to this account in these epochs");
    for (const e of entries) {
      // A token that cannot say what it is called is still claimable: show the raw amount.
      const label = await tokenLabel(client, e.token).catch(() => undefined);
      const amount = label ? `${formatUnits(e.amount, label.decimals)} ${label.symbol}` : `${e.amount} of ${e.token}`;
      const state = e.claimed ? "claimed" : e.status;
      console.log(`  epoch ${e.epochId ?? "-"}  ${amount}  ${state}`);
    }

    const { claims, transaction, transactions } = claimTransaction(rewards, chainId, account, entries, {
      token: opts.token ? getAddress(opts.token) : undefined,
    });
    if (!transaction) {
      console.log("nothing to claim right now");
      return;
    }
    if (opts.send) {
      await sendClaims(rewards, account, claims);
    } else {
      // `transaction` is the first, or only, one; an account with more than a hundred claims needs them all.
      console.log(JSON.stringify({ transaction, transactions }, null, 2));
    }
  });

/**
 * Sends claims in transactions of bounded size. A transaction is all or
 * nothing, so when one cannot go through (a token that refuses to pay this
 * account, a claim somebody else sent a moment ago), its claims are tried one
 * by one: those that would be paid are sent, the others are named.
 */
async function sendClaims(rewards: Address, account: Address, claims: ClaimInput[]): Promise<void> {
  const from = wallet().account.address;
  const reader = publicClient();
  const refusal = async (batch: ClaimInput[]): Promise<string | null> => {
    try {
      await reader.call({ account: from, to: rewards, data: encodeClaim(batch) });
      return null;
    } catch (error) {
      const e = error as { shortMessage?: string; message?: string };
      return e.shortMessage ?? e.message ?? String(error);
    }
  };

  const { batches, leftOut } = await payableBatches(claims, refusal);
  for (const batch of batches) {
    await send(rewards, encodeClaim(batch), `claimed ${batch.length} allocation(s) for ${account}`);
  }
  for (const { claim, reason } of leftOut) {
    console.error(`  left out: epoch ${claim.epochId}, token ${claim.token}: ${plainText(reason)}`);
  }
  if (leftOut.length > 0) {
    console.error(`${leftOut.length} allocation(s) could not be claimed now`);
    failed();
  }
}

program
  .parseAsync()
  .then(() => {
    // Ran to its end: the answer is whatever the command said it was.
    process.exitCode = flagged ? 1 : 0;
  })
  .catch((error: unknown) => {
    // A contract's refusal by its name, where it is one of the module's or the kernel's.
    const message = explainRevert(error) ?? (error instanceof Error ? error.message : String(error));
    // An RPC URL usually carries its key, and client errors quote the URL: in
    // the form the URL parser gives it, not as it was typed. What a contract
    // or a server chose to say is printed as plain text.
    const url = program.opts().rpc ?? process.env.BASE_RPC_URL ?? process.env.RPC_URL;
    console.error(plainText(hideUrl(message, url)));
    process.exit(1);
  });
