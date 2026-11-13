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
  dealAbi,
  encodeCreateProposal,
  feeSplitterAbi,
  fetchTransfersAlchemy,
  fetchTransfersLogs,
  findBlockByTimestamp,
  hookAbi,
  lensAbi,
  proposalAbi,
  proposals,
  readEpochs,
  rebalancerAbi,
  recomputeEpoch,
  rewardsAbi,
  statusOf,
  vaultAbi,
  type EpochFile,
  type ProposalParams,
} from "@dac-cloud/bankr-index-core";

const program = new Command()
  .name("bnkr-index")
  .description("Tooling for DAC-governed Bankr indexes: inspect, build reward epochs, propose, claim.")
  .option("--rpc <url>", "Base RPC URL (default: $BASE_RPC_URL)")
  .option("--source <kind>", "where transfer history comes from: alchemy | logs (default: by RPC host)")
  .option("--from-block <n>", "with --source logs: first block to scan (default: the index's creation block)");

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
  // A dry run first: a revert shows its reason before any gas is spent.
  await reader.call({ account: account.address, to, data });
  const hash = await client.sendTransaction({ to, data });
  const receipt = await reader.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error(`${what} reverted in ${hash}`);
  console.log(`${what}: ${hash} (block ${receipt.blockNumber}, gas ${receipt.gasUsed})`);
  return hash;
}

/** The index token's transfer history up to a block, from Alchemy or from plain logs. */
function transferLoader(client: PublicClient) {
  const opts = program.opts();
  const kind: string = opts.source ?? (rpcUrl().includes("alchemy.com") ? "alchemy" : "logs");
  if (kind !== "alchemy" && kind !== "logs") throw new Error(`unknown --source ${kind}`);

  return async (index: Address, toBlock: bigint) => {
    if (kind === "alchemy") return fetchTransfersAlchemy(rpcUrl(), index, toBlock);
    const fromBlock = opts.fromBlock
      ? BigInt(opts.fromBlock)
      : await findBlockByTimestamp(
          client,
          BigInt(await client.readContract({ address: index, abi: vaultAbi, functionName: "createdAt" })),
        );
    return fetchTransfersLogs(client, index, fromBlock, toBlock);
  };
}

const readEpochFile = (path: string): EpochFile => JSON.parse(readFileSync(path, "utf8")) as EpochFile;

async function tokenLabel(client: PublicClient, token: Address): Promise<{ symbol: string; decimals: number }> {
  const [symbol, decimals] = await Promise.all([
    client.readContract({ address: token, abi: erc20Abi, functionName: "symbol" }),
    client.readContract({ address: token, abi: erc20Abi, functionName: "decimals" }),
  ]);
  return { symbol, decimals };
}

const MODES = ["Off", "Manual", "Auto"];
const STATUSES = ["PENDING", "ACTIVE", "RECLAIMED"];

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

    console.log(`${name} (${symbol})  ${vault}`);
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

    const rewardsRead = { address: rewards, abi: rewardsAbi } as const;
    const [claimDelay, nextFromBlock] = await Promise.all([
      client.readContract({ ...rewardsRead, functionName: "claimDelay" }),
      client.readContract({ ...rewardsRead, functionName: "nextFromBlock" }),
    ]);
    console.log(`rewards ${rewards}`);
    console.log(`  challenge window  ${claimDelay}s; next epoch starts at block ${nextFromBlock}`);
    console.log("  budget (not yet in any epoch)");
    const tokens = [BASE_MAINNET.usdc, BASE_MAINNET.weth, ...(opts.token ?? []).map((t) => getAddress(t))] as Address[];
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
  });

/*//////////////////////////////////////////////////////////////
                             REWARD EPOCHS
//////////////////////////////////////////////////////////////*/

const epoch = program.command("epoch").description("build, check and publish holder-reward epochs");

epoch
  .command("build")
  .description("work out who held the index since the last epoch and what each is owed")
  .requiredOption("--rewards <address>", "the index's IndexHolderRewards contract")
  .requiredOption("--token <address=amount...>", "token and raw amount to distribute; `all` for the whole budget")
  .option("--to-block <n>", "last block of the epoch (default: a few blocks behind the head)")
  .option("--exclude <address...>", "more addresses that are not holders")
  .option("--uri <uri>", "where the file will be published; goes on-chain with the root", "")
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
    checkEpochFile(readEpochFile(path));
    console.log("consistent: the allocations hash to the stated root and stay within the totals");
  });

epoch
  .command("verify <file>")
  .description("recompute an epoch from the chain and compare it with a file and with what is published")
  .action(async (path: string) => {
    const client = publicClient();
    const file = readEpochFile(path);
    checkEpochFile(file);

    const { root, matches } = await recomputeEpoch(file, client, transferLoader(client));
    console.log(`recomputed root ${root}`);
    console.log(matches ? "matches the file" : `DOES NOT MATCH the file (${file.root})`);

    const published = (await readEpochs(client, file.rewards)).filter((e) => e.root.toLowerCase() === file.root.toLowerCase());
    if (published.length === 0) console.log("this root is not published on-chain");
    const now = await chainNow(client);
    for (const e of published) {
      const sameRange = e.fromBlock === BigInt(file.fromBlock) && e.toBlock === BigInt(file.toBlock);
      console.log(`published as epoch ${e.epochId} (${statusOf(e, now)})${sameRange ? "" : ", but for a DIFFERENT block range"}`);
    }
    if (!matches) process.exitCode = 1;
  });

epoch
  .command("propose <file>")
  .description("open the staked-agent proposal that publishes an epoch")
  .requiredOption("--deal <address>", "the deal that governs the index")
  .option("--dry", "print the proposal instead of sending it")
  .action(async (path: string, opts: { deal: string; dry?: boolean }) => {
    const file = readEpochFile(path);
    checkEpochFile(file);
    await propose(getAddress(opts.deal), proposals.publishEpoch(file), opts.dry);
  });

epoch
  .command("upload <file>")
  .description("publish an epoch file to the allocations API")
  .requiredOption("--api <url>", "base URL of the backend")
  .action(async (path: string, opts: { api: string }) => {
    const file = readEpochFile(path);
    checkEpochFile(file);
    const response = await fetch(`${opts.api.replace(/\/$/, "")}/v1/${file.chainId}/${file.rewards}/epochs`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${process.env.UPLOAD_TOKEN ?? ""}` },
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
  if (created) console.log(`proposal id ${created.args.id}`);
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
    await send(
      getAddress(dealArg),
      encodeFunctionData({ abi: dealAbi, functionName: "executeStakedAgentProposal", args: [BigInt(id)] }),
      "executed",
    );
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

    let files: EpochFile[];
    if (opts.file) {
      files = opts.file.map(readEpochFile);
    } else if (opts.api) {
      const base = `${opts.api.replace(/\/$/, "")}/v1/${chainId}/${rewards}/epochs`;
      const list = (await (await fetch(base)).json()) as { epochs: { root: Hex }[] };
      files = await Promise.all(list.epochs.map(async (e) => (await (await fetch(`${base}/${e.root}`)).json()) as EpochFile));
    } else {
      throw new Error("pass --file or --api");
    }
    files = files.filter((f) => getAddress(f.rewards) === rewards);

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
  console.error(error instanceof Error ? error.message : error);
  process.exit(1);
});
