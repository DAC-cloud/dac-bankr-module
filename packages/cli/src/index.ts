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
  parseEventLogs,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { base } from "viem/chains";
import {
  accountEntries,
  BASE_MAINNET,
  buildEpoch,
  chainNow,
  checkEpochFile,
  claimTransaction,
  commitTransactions,
  dealAbi,
  dopplerTokenAbi,
  encodeCreateProposal,
  feeProxyAbi,
  feeSplitterAbi,
  DELAYED_PROPOSALS,
  fetchTransfersAlchemy,
  fetchTransfersLogs,
  findBlockByTimestamp,
  hookAbi,
  lensAbi,
  moduleAbi,
  proposalAbi,
  proposals,
  readEpochs,
  readFeeShare,
  readProxy,
  readTokenPool,
  readVesting,
  rebalancerAbi,
  recomputeEpoch,
  rewardsAbi,
  statusOf,
  tokenDealAbi,
  vaultAbi,
  type EpochFile,
  type ProposalParams,
} from "@dac-cloud/bankr-index-core";

const program = new Command()
  .name("bnkr-index")
  .description("Tooling for DAC-governed Bankr indexes and the tokens paired with them: inspect, hand over, build reward epochs, propose, claim.")
  .option("--rpc <url>", "Base RPC URL (default: $BASE_RPC_URL)")
  .option("--source <kind>", "where transfer history comes from: alchemy | logs (default: by RPC host)")
  .option("--from-block <n>", "with --source logs: first block to scan (default: the token's creation block)");

/*//////////////////////////////////////////////////////////////
                              PLUMBING
//////////////////////////////////////////////////////////////*/

function rpcUrl(): string {
  const url = program.opts().rpc ?? process.env.BASE_RPC_URL ?? process.env.RPC_URL;
  if (!url) throw new Error("no RPC: pass --rpc or set BASE_RPC_URL");
  return url;
}

function publicClient(): PublicClient {
  return createPublicClient({ chain: base, transport: http(rpcUrl()) }) as PublicClient;
}

function wallet() {
  const key = process.env.PRIVATE_KEY;
  if (!key) throw new Error("set PRIVATE_KEY to send transactions");
  const account = privateKeyToAccount(key as Hex);
  return { account, client: createWalletClient({ account, chain: base, transport: http(rpcUrl()) }) };
}

async function send(to: Address, data: Hex, what: string): Promise<Hex> {
  const { account, client } = wallet();
  const reader = publicClient();
  // A call to an address without code succeeds and does nothing: a mistyped
  // address would otherwise be reported as a success.
  if (!(await reader.getCode({ address: to }))) throw new Error(`${to} is not a contract`);
  // A dry run first: a revert shows its reason before any gas is spent.
  await reader.call({ account: account.address, to, data });
  const hash = await client.sendTransaction({ to, data });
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
    let fromBlock: bigint | undefined = opts.fromBlock ? BigInt(opts.fromBlock) : undefined;
    if (fromBlock === undefined) {
      const created = await createdAt(client, token);
      fromBlock = created !== undefined ? await findBlockByTimestamp(client, created) : lastStart;
    }
    if (fromBlock === undefined) throw new Error(`cannot tell when ${token} was created: pass --from-block`);
    lastStart = fromBlock;
    return fetchTransfersLogs(client, token, fromBlock, toBlock);
  };
}

/** Reads an epoch file and checks it against itself; throws with the reason if it is malformed or inconsistent. */
const readEpochFile = (path: string): EpochFile => checkEpochFile(JSON.parse(readFileSync(path, "utf8")));

/** Text a contract chose, made safe to print: control characters could rewrite what the terminal shows. */
const printable = (text: string) => text.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/g, "?").slice(0, 64);

async function tokenLabel(client: PublicClient, token: Address): Promise<{ symbol: string; decimals: number }> {
  const [symbol, decimals] = await Promise.all([
    client.readContract({ address: token, abi: erc20Abi, functionName: "symbol" }),
    client.readContract({ address: token, abi: erc20Abi, functionName: "decimals" }),
  ]);
  return { symbol: printable(symbol), decimals };
}

const MODES = ["Off", "Manual", "Auto"];
const STATUSES = ["PENDING", "ACTIVE", "RECLAIMED"];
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

async function printTokenDeal(client: PublicClient, deal: Address, extraTokens: Address[]): Promise<void> {
  const read = { address: deal, abi: tokenDealAbi } as const;
  const [status, token, proxy, index, feeShare, recipient, wrapped, dac, rewards, holderShare, pendingPool] = await Promise.all([
    client.readContract({ ...read, functionName: "status" }),
    client.readContract({ ...read, functionName: "token" }),
    client.readContract({ ...read, functionName: "proxy" }),
    client.readContract({ ...read, functionName: "index" }),
    client.readContract({ ...read, functionName: "feeShare" }),
    client.readContract({ ...read, functionName: "vestingRecipient" }),
    client.readContract({ ...read, functionName: "wrappedToken" }),
    client.readContract({ ...read, functionName: "dac" }),
    client.readContract({ ...read, functionName: "rewards" }),
    client.readContract({ ...read, functionName: "holderFeeShareBps" }),
    client.readContract({ ...read, functionName: "pendingPool" }),
  ]);
  const [owner, label, pool] = await Promise.all([
    client.readContract({ address: proxy, abi: feeProxyAbi, functionName: "owner" }),
    tokenLabel(client, token),
    readTokenPool(client, token),
  ]);
  const held = await readFeeShare(client, pool, proxy);

  console.log(`token deal ${deal}  ${STATUSES[status] ?? status}`);
  console.log(`  DAC               ${dac}`);
  console.log(`  token             ${label.symbol}  ${token}`);
  console.log(`  paired index      ${index}`);
  console.log(`  fee proxy         ${proxy}  (${owner === deal ? "owned by this deal" : `owned by ${owner}`})`);
  console.log(`  fee share         ${percent(held)} at the proxy, ${percent(feeShare)} promised`);
  if (recipient === ZERO) {
    const v = await readVesting(client, token, proxy);
    console.log(`  vesting           ${formatUnits(v.locked, label.decimals)} locked at the proxy, ${formatUnits(v.available, label.decimals)} claimable now`);
  } else {
    const [locked, allowance, pullable] = await client.readContract({
      address: proxy,
      abi: feeProxyAbi,
      functionName: "vestingCover",
      args: [token, recipient],
    });
    const gap = locked > allowance ? `  NOT COVERED: ${formatUnits(locked - allowance, label.decimals)} of it has no allowance` : "";
    console.log(`  vesting           by allowance from ${recipient}`);
    console.log(`                    ${formatUnits(locked, label.decimals)} locked, ${formatUnits(pullable, label.decimals)} ready to pull${gap}`);
  }
  console.log(`  holder fee share  ${holderShare} bps`);
  console.log(`  treasury gets     ${wrapped === ZERO ? "the token as it is" : `the token wrapped as the DAC's main token ${wrapped}`}`);
  console.log(`  reward pool       ${formatUnits(pendingPool, 18)} MAIN unlocked, not yet moved to the budget`);
  await printGovernance(client, deal, "fee proxy");

  await printRewards(client, rewards, [...new Set([token, index, ...(wrapped === ZERO ? [] : [wrapped]), ...extraTokens])]);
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
  .action(async (dealArg: string, opts: { token?: string[] }) => {
    const client = publicClient();
    const deal = getAddress(dealArg);
    const extra = (opts.token ?? []).map((t) => getAddress(t));
    if (await isTokenDeal(client, deal)) return printTokenDeal(client, deal, extra);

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
    console.log(`  index             ${vault}`);
    console.log(`  handed over by    ${handoverFrom}`);
    console.log(`  holder fee share  ${feeShare} bps`);
    console.log(`  DAC shares held   ${formatUnits(invested, 18)}  (USDC still to invest: ${formatUnits(pendingInvestment, 6)})`);
    console.log(`  reward pool       ${formatUnits(pendingPool, 18)} MAIN unlocked, not yet moved to the budget`);
    await printGovernance(client, deal, "index roles");

    await printRewards(client, rewards, [BASE_MAINNET.usdc, BASE_MAINNET.weth, ...extra]);
  });

/*//////////////////////////////////////////////////////////////
                       TOKENS PAIRED WITH AN INDEX
//////////////////////////////////////////////////////////////*/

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

    console.log(`${label.symbol}  ${address}`);
    console.log(`  quoted in         ${quote.symbol}  ${pool.quote}`);
    console.log(`  liquidity         ${pool.locked ? "locked for good" : "NOT locked"}`);
    console.log(`  pool id           ${pool.poolId}`);
    if (!opts.account) return;

    const account = getAddress(opts.account);
    const [share, v] = await Promise.all([readFeeShare(client, pool, account), readVesting(client, address, account)]);
    console.log(`account ${account}`);
    console.log(`  fee share         ${percent(share)} of the pool fee`);
    console.log(`  vesting           ${formatUnits(v.total, label.decimals)} in all, ${formatUnits(v.released, label.decimals)} released, ${formatUnits(v.available, label.decimals)} claimable now`);
    console.log(`                    cliff ${date(v.cliffAt)}, fully vested ${date(v.endsAt)}`);
  });

const proxyCommand = token.command("proxy").description("fee proxies: the launch recipient that stands in for a DAC");

proxyCommand
  .command("create")
  .description("create a fee proxy owned by you; name its address as the fee recipient when you launch on Bankr")
  .requiredOption("--module <address>", "the Bankr index module factory")
  .action(async (opts: { module: string }) => {
    const module = getAddress(opts.module);
    const hash = await send(module, encodeFunctionData({ abi: moduleAbi, functionName: "createFeeProxy" }), "fee proxy created");
    const receipt = await publicClient().getTransactionReceipt({ hash });
    const [created] = parseEventLogs({ abi: moduleAbi, logs: receipt.logs, eventName: "FeeProxyCreated" });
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
    const [share, v] = await Promise.all([readFeeShare(client, pool, proxy), readVesting(client, address, proxy)]);
    console.log(`${label.symbol}  ${address}`);
    console.log(`  fee share         ${percent(share)} of the pool fee`);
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
  .option("--module <address>", "the module factory the proxy must come from")
  .option("--send", "send them now with PRIVATE_KEY, which must be the recipient's")
  .action(async (tokenArg: string, opts: { proxy: string; recipient: string; module?: string; send?: boolean }) => {
    const client = publicClient();
    const proxy = getAddress(opts.proxy);
    const recipient = getAddress(opts.recipient);

    // The fee rights move for good, so the destination is checked first: it has
    // to answer as a fee proxy, and the factory it names has to confirm it.
    const state = await readProxy(client, proxy).catch(() => {
      throw new Error(`${proxy} is not a fee proxy`);
    });
    if (!state.genuine) throw new Error(`${proxy} was not made by the module factory it names (${state.module})`);
    if (opts.module && getAddress(opts.module) !== getAddress(state.module)) {
      throw new Error(`${proxy} was made by ${state.module}, not by ${getAddress(opts.module)}`);
    }
    console.error(`proxy made by module ${state.module}; owner ${state.owner}${state.attached ? ", attached to a deal" : ""}`);
    if (!opts.module) console.error("  check that this is the module you mean, or pass --module to have it checked");

    const { transactions, feeShare, locked } = await commitTransactions(client, { token: getAddress(tokenArg), proxy, recipient });
    console.error(`fee share at the recipient: ${percent(feeShare)}; vested tokens still locked: ${locked}`);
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
  .command("claim <deal>")
  .description("have a token deal collect its fees and vested tokens and pass them on; anyone can send it")
  .action(async (dealArg: string) => {
    await send(getAddress(dealArg), encodeFunctionData({ abi: tokenDealAbi, functionName: "claim" }), "claimed");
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
  .option("--to-block <n>", "last block of the epoch (default: a few blocks behind the head)")
  .option("--exclude <address...>", "more addresses that are not holders")
  .option("--uri <uri>", "where the file will be published; goes on-chain with the root. {root} stands for the root", "")
  .requiredOption("--out <file>", "where to write the epoch file")
  .action(async (opts: { rewards: string; token: string[]; toBlock?: string; exclude?: string[]; uri: string; out: string }) => {
    const client = publicClient();
    const rewards = getAddress(opts.rewards);

    const totals = await Promise.all(
      opts.token.map(async (spec) => {
        const [tokenArg, amount] = spec.split("=");
        if (!tokenArg || !amount) throw new Error(`--token wants address=amount, got ${spec}`);
        const token = getAddress(tokenArg);
        const total =
          amount === "all"
            ? await client.readContract({ address: rewards, abi: rewardsAbi, functionName: "budget", args: [token] })
            : BigInt(amount);
        if (total === 0n) throw new Error(`nothing to distribute in ${token}`);
        return { token, total };
      }),
    );

    const file = await buildEpoch({
      client,
      rewards,
      loadTransfers: transferLoader(client),
      totals,
      toBlock: opts.toBlock ? BigInt(opts.toBlock) : undefined,
      exclude: opts.exclude?.map((a) => getAddress(a)),
      uri: opts.uri,
    });
    writeFileSync(opts.out, JSON.stringify(file, null, 2) + "\n");

    console.log(`epoch for ${file.rewards}`);
    console.log(`  blocks  ${file.fromBlock}..${file.toBlock}  (${file.windowEnd - file.windowStart}s)`);
    console.log(`  holders ${file.holders}`);
    for (const t of file.totals) {
      const label = await tokenLabel(client, t.token);
      const paid = file.allocations.filter((a) => a.token === t.token).reduce((sum, a) => sum + BigInt(a.amount), 0n);
      console.log(`  ${label.symbol.padEnd(7)} ${formatUnits(BigInt(t.total), label.decimals)} to distribute, ${formatUnits(paid, label.decimals)} allocated`);
    }
    console.log(`  root    ${file.root}`);
    console.log(`written to ${opts.out}`);
  });

epoch
  .command("check <file>")
  .description("check an epoch file against itself: root and totals")
  .action((path: string) => {
    readEpochFile(path);
    console.log("consistent: the allocations hash to the stated root and stay within the totals");
    console.log("whether they are the right allocations is a different question: see `epoch verify`");
  });

epoch
  .command("verify <file>")
  .description("work an epoch out again from the chain and compare it with a file and with what is published")
  .option("--accept-exclusion <address...>", "an address the file leaves out beyond the deal's own rules, accepted as justified")
  .action(async (path: string, opts: { acceptExclusion?: string[] }) => {
    const client = publicClient();
    const file = readEpochFile(path);

    // Who is paid is decided by the deal's rules, read from the chain: nothing
    // of that is taken on the file's word.
    const result = await recomputeEpoch(file, client, transferLoader(client), {
      acceptExclusions: opts.acceptExclusion?.map((a) => getAddress(a)),
    });
    console.log(`recomputed root ${result.root}`);
    console.log(result.rootMatches ? "the same as the file's" : `NOT the file's (${file.root})`);
    for (const a of result.extraExclusions) console.log(`left out beyond the deal's rules: ${a}`);
    for (const problem of result.problems) console.log(`PROBLEM: ${problem}`);

    if (result.published.length === 0) console.log("this root is not published on-chain");
    const now = await chainNow(client);
    for (const e of result.published) {
      console.log(`published as epoch ${e.epochId} (${statusOf(e, now)}), blocks ${e.fromBlock}..${e.toBlock}`);
    }

    console.log(result.matches ? "VERIFIED" : "NOT VERIFIED");
    if (!result.matches) process.exitCode = 1;
  });

epoch
  .command("propose <file>")
  .description("open the staked-agent proposal that publishes an epoch")
  .requiredOption("--deal <address>", "the deal that governs the index")
  .option("--dry", "print the proposal instead of sending it")
  .action(async (path: string, opts: { deal: string; dry?: boolean }) => {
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
    await propose(deal, proposals.publishEpoch(file), opts.dry);
  });

epoch
  .command("upload <file>")
  .description("publish an epoch file to the allocations API")
  .requiredOption("--api <url>", "base URL of the backend")
  .action(async (path: string, opts: { api: string }) => {
    const file = readEpochFile(path);
    const token = process.env.UPLOAD_TOKEN;
    const api = new URL(opts.api);
    // The token is a secret: it travels encrypted, or to this machine only.
    if (token && api.protocol !== "https:" && !["localhost", "127.0.0.1", "[::1]"].includes(api.hostname)) {
      throw new Error("refusing to send UPLOAD_TOKEN over plain http");
    }
    const response = await fetch(`${opts.api.replace(/\/$/, "")}/v1/${file.chainId}/${file.rewards}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify(file),
    });
    const body = await response.text();
    if (!response.ok) throw new Error(`upload failed (${response.status}): ${body}`);
    console.log(`uploaded: ${body}`);
  });

/*//////////////////////////////////////////////////////////////
                               PROPOSALS
//////////////////////////////////////////////////////////////*/

async function propose(deal: Address, params: ProposalParams, dry?: boolean): Promise<void> {
  if (dry) {
    console.log(JSON.stringify({ to: deal, data: encodeCreateProposal(params), params }, null, 2));
    return;
  }
  const hash = await send(deal, encodeCreateProposal(params), "proposal created");
  const receipt = await publicClient().getTransactionReceipt({ hash });
  const [created] = parseEventLogs({ abi: dealAbi, logs: receipt.logs, eventName: "DealManagementProposalCreated" });
  if (!created) throw new Error(`${hash} created no proposal: is ${deal} a deal?`);
  console.log(`proposal id ${created.args.id}`);
}

const proposeCommand = program.command("propose").description("open a staked-agent proposal on a deal");
const withDeal = (c: Command) =>
  c.requiredOption("--deal <address>", "the deal that governs the index").option("--dry", "print instead of sending");

withDeal(proposeCommand.command("rebalance").description("set a new target basket"))
  .requiredOption("--target <address=bps...>", "every token of the new basket with its weight; weights add up to 10000")
  .action(async (opts: { deal: string; dry?: boolean; target: string[] }) => {
    const targets = opts.target.map((spec) => {
      const [token, bps] = spec.split("=");
      if (!token || !bps) throw new Error(`--target wants address=bps, got ${spec}`);
      return { token: getAddress(token), weightBps: Number(bps) };
    });
    const sum = targets.reduce((s, t) => s + t.weightBps, 0);
    if (sum !== 10_000) throw new Error(`weights add up to ${sum}, not 10000`);
    await propose(getAddress(opts.deal), proposals.rebalance(targets), opts.dry);
  });

withDeal(proposeCommand.command("cancel-plan").description("cancel the running rebalance plan")).action(
  async (opts: { deal: string; dry?: boolean }) => propose(getAddress(opts.deal), proposals.cancelPlan(), opts.dry),
);

withDeal(proposeCommand.command("cancel-epoch <epochId>").description("withdraw a reward epoch during its challenge window")).action(
  async (epochId: string, opts: { deal: string; dry?: boolean }) =>
    propose(getAddress(opts.deal), proposals.cancelEpoch(BigInt(epochId)), opts.dry),
);

withDeal(proposeCommand.command("fund-rewards <token> <amount>").description("move idle deal balance into the holders' budget")).action(
  async (token: string, amount: string, opts: { deal: string; dry?: boolean }) =>
    propose(getAddress(opts.deal), proposals.fundRewards(getAddress(token), BigInt(amount)), opts.dry),
);

withDeal(proposeCommand.command("invest <amount>").description("put idle USDC of the deal into the index")).action(
  async (amount: string, opts: { deal: string; dry?: boolean }) =>
    propose(getAddress(opts.deal), proposals.invest(BigInt(amount)), opts.dry),
);

withDeal(proposeCommand.command("holder-fee-share <bps>").description("set the share of claimed fees that goes to holders")).action(
  async (bps: string, opts: { deal: string; dry?: boolean }) =>
    propose(getAddress(opts.deal), proposals.setHolderFeeShare(Number(bps)), opts.dry),
);

withDeal(proposeCommand.command("transfer-proxy <to>").description("token deals: hand the fee proxy and its income to another address")).action(
  async (to: string, opts: { deal: string; dry?: boolean }) =>
    propose(getAddress(opts.deal), proposals.transferProxy(getAddress(to)), opts.dry),
);

const proposal = program.command("proposal").description("vote on and execute a deal's proposals");

proposal
  .command("vote <deal> <id>")
  .description("vote on a staked-agent proposal")
  .option("--against", "vote no")
  .action(async (dealArg: string, id: string, opts: { against?: boolean }) => {
    const address = await publicClient().readContract({
      address: getAddress(dealArg),
      abi: dealAbi,
      functionName: "getProposal",
      args: [BigInt(id)],
    });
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
    await send(getAddress(dealArg), encodeFunctionData({ abi: dealAbi, functionName: "reclaim" }), "given back");
  });

/*//////////////////////////////////////////////////////////////
                                 CLAIMS
//////////////////////////////////////////////////////////////*/

program
  .command("claim <account>")
  .description("show what a holder is owed and build (or send) the transaction that pays it")
  .requiredOption("--rewards <address>", "the index's IndexHolderRewards contract")
  .option("--file <path...>", "epoch files to claim from")
  .option("--api <url>", "or: base URL of the allocations API")
  .option("--send", "send the claim now; any account can, the holder is paid")
  .action(async (accountArg: string, opts: { rewards: string; file?: string[]; api?: string; send?: boolean }) => {
    const client = publicClient();
    const account = getAddress(accountArg);
    const rewards = getAddress(opts.rewards);
    const chainId = await client.getChainId();

    // Files are taken from wherever they come; each has to hash to its own
    // root, and the contract checks every proof again. One bad file is left
    // out, so it cannot hold back the claims from the good ones.
    const sources: { from: string; load: () => Promise<unknown> }[] = [];
    if (opts.file) {
      for (const path of opts.file) sources.push({ from: path, load: async () => JSON.parse(readFileSync(path, "utf8")) });
    } else if (opts.api) {
      const base = `${opts.api.replace(/\/$/, "")}/v1/${chainId}/${rewards}/epochs`;
      const get = async (url: string): Promise<unknown> => {
        const response = await fetch(url);
        if (!response.ok) throw new Error(`${url} answered ${response.status}`);
        return response.json();
      };
      const list = (await get(base)) as { epochs?: { root?: unknown }[] };
      for (const e of list.epochs ?? []) {
        const root = String(e.root);
        if (/^0x[0-9a-fA-F]{64}$/.test(root)) sources.push({ from: root, load: () => get(`${base}/${root}`) });
      }
    } else {
      throw new Error("pass --file or --api");
    }

    const files: EpochFile[] = [];
    for (const source of sources) {
      try {
        const file = checkEpochFile(await source.load());
        if (file.rewards === rewards && file.chainId === chainId) files.push(file);
        else console.error(`skipping ${source.from}: it is for another rewards contract or chain`);
      } catch (error) {
        console.error(`skipping ${source.from}: ${error instanceof Error ? error.message : String(error)}`);
      }
    }

    const entries = await accountEntries(client, rewards, files, account);
    if (entries.length === 0) console.log("nothing allocated to this account in these epochs");
    for (const e of entries) {
      const label = await tokenLabel(client, e.token);
      const state = e.claimed ? "claimed" : e.status;
      console.log(`  epoch ${e.epochId ?? "-"}  ${formatUnits(e.amount, label.decimals)} ${label.symbol}  ${state}`);
    }

    const { claims, transaction } = claimTransaction(rewards, chainId, account, entries);
    if (!transaction) {
      console.log("nothing to claim right now");
      return;
    }
    if (opts.send) {
      await send(transaction.to, transaction.data, `claimed ${claims.length} allocation(s) for ${account}`);
    } else {
      console.log(JSON.stringify({ transaction }, null, 2));
    }
  });

program.parseAsync().catch((error: unknown) => {
  let message = error instanceof Error ? error.message : String(error);
  // An RPC URL usually carries its key, and client errors quote the URL.
  const url = program.opts().rpc ?? process.env.BASE_RPC_URL ?? process.env.RPC_URL;
  if (url) message = message.replaceAll(url, "<rpc>");
  console.error(message);
  process.exit(1);
});
