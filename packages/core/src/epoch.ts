import {
  BaseError,
  ContractFunctionRevertedError,
  ContractFunctionZeroDataError,
  erc20Abi,
  getAddress,
  isAddress,
  isHex,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { assetControllerAbi, bankrLaunchFactoryAbi, dacAbi, dealAbi, poolAbi, rewardsAbi, tokenDealAbi } from "./abi.ts";
import { BASE_MAINNET, DEAD_ADDRESS, ZERO_ADDRESS } from "./addresses.ts";
import { buildTree, packTree, packedRoot } from "./merkle.ts";
import { mergeTransfers, transferEvent, type Transfer } from "./transfers.ts";
import { allocateWithFloors, computeWeights, NoTimeError, type Allocation, type Floor, type Weights } from "./twab.ts";

/**
 * Everything needed to check or claim one rewards epoch. Amounts are decimal
 * strings so the file is plain JSON.
 */
export interface EpochFile {
  version: 1;
  chainId: number;
  /** IndexHolderRewards contract the epoch is published to. */
  rewards: Address;
  /** The token whose holders are paid: an index, or a token paired with one. */
  index: Address;
  /**
   * Other tokens a balance of which counts as a balance of `index`: its wrapped
   * form, in a DAC built on the token. Absent when there is none.
   */
  heldAs?: Address[];
  /** Block range the epoch covers, both inclusive. */
  fromBlock: string;
  toBlock: string;
  /** Timestamps of `fromBlock` and of `toBlock + 1`: holding time is measured between them. */
  windowStart: number;
  windowEnd: number;
  /** Addresses that hold the token without being holders. */
  excluded: Address[];
  /** How much of each token the epoch sets aside for its holders. */
  totals: { token: Address; total: string }[];
  /**
   * Smallest payouts, where the epoch has any. A holder's share of `of` that
   * comes to less than `least` is not paid, and not set aside either: the
   * token's entry in `totals` is `of` less every such share. Absent when
   * every share of at least one unit is paid.
   */
  floors?: { token: Address; least: string; of: string }[];
  holders: number;
  totalWeight: string;
  root: Hex;
  allocations: { account: Address; token: Address; amount: string }[];
  /** Where this file is published; goes on-chain with the root. */
  uri: string;
}

export interface BuildEpochInput {
  client: PublicClient;
  rewards: Address;
  /** Returns a token's whole transfer history up to `toBlock`. */
  loadTransfers: (token: Address, toBlock: bigint) => Promise<Transfer[]>;
  totals: { token: Address; total: bigint }[];
  /** Smallest payouts: a share below a token's `least` stays in the budget instead of being set aside. */
  floors?: Floor[];
  /** Last block of the epoch. Default: the newest final block, about twenty minutes behind the head on Base. */
  toBlock?: bigint;
  /** Extra addresses to leave out, on top of the deal's own rules. */
  exclude?: Address[];
  /** Told what the build had to settle for, in words: an RPC that names no final block, for one. */
  note?: (message: string) => void;
  /** Where the file will be published. `{root}` stands for the epoch's root. */
  uri?: string;
}

/**
 * Addresses that are never holders of an index: burns, the index itself, its
 * manager, Bankr's plumbing, and the launch contracts (Doppler's, Bankr's own),
 * which hold the index for others once a token is paired with it.
 */
export function defaultExclusions(index: Address, deal: Address, rewards: Address): Address[] {
  const list: Address[] = [
    ZERO_ADDRESS,
    DEAD_ADDRESS,
    index,
    deal,
    rewards,
    BASE_MAINNET.poolManager,
    BASE_MAINNET.hook,
    BASE_MAINNET.dopplerFees,
    BASE_MAINNET.dopplerAirlock,
    BASE_MAINNET.dopplerRehypeHook,
    BASE_MAINNET.bankrLaunchFactory,
    BASE_MAINNET.bankrLedger,
    BASE_MAINNET.bankrLaunchHook,
    BASE_MAINNET.bankrLocker,
  ];
  return [...new Set(list.map((a) => getAddress(a)))];
}

/**
 * The same for a Bankr token. The token contract (Doppler) or a launch's escrow
 * (Launch v4, found on the chain) holds the unvested allocation, the pool
 * manager the liquidity, the launch contracts the fees in transit; the DAC's
 * treasury and the wrapper hold tokens for others.
 */
export function tokenExclusions(scope: {
  token: Address;
  deal: Address;
  rewards: Address;
  proxy: Address;
  treasury: Address;
  /** The DAC's main token when it wraps the token. */
  wrapped?: Address;
}): Address[] {
  const list: Address[] = [
    ZERO_ADDRESS,
    DEAD_ADDRESS,
    scope.token,
    scope.deal,
    scope.rewards,
    scope.proxy,
    scope.treasury,
    BASE_MAINNET.poolManager,
    BASE_MAINNET.hook,
    BASE_MAINNET.dopplerFees,
    BASE_MAINNET.dopplerAirlock,
    BASE_MAINNET.dopplerRehypeHook,
    BASE_MAINNET.bankrLaunchFactory,
    BASE_MAINNET.bankrLedger,
    BASE_MAINNET.bankrLaunchHook,
    BASE_MAINNET.bankrLocker,
  ];
  if (scope.wrapped) list.push(scope.wrapped);
  return [...new Set(list.map((a) => getAddress(a)))];
}

/** True when a call failed because the contract has no such function, not because the RPC did. */
function isMissingFunction(error: unknown): boolean {
  return (
    error instanceof BaseError &&
    error.walk((e) => e instanceof ContractFunctionRevertedError || e instanceof ContractFunctionZeroDataError) !== null
  );
}

/**
 * Who is not a holder, and what else counts as holding the token, read from
 * the deal behind a rewards contract. An index deal and a token deal differ.
 *
 * Which kind the deal is, is taken from what it says it is about: a token deal
 * names the token, an index deal its vault. A deal that names neither, or
 * cannot be read, is an error; it is never taken for the other kind, whose
 * rules would leave fewer addresses out.
 *
 * Read at `blockNumber`, the epoch's last block, when given: the rules for a
 * past epoch are the ones in force when it ended, whatever changed since.
 */
export async function holderScope(
  client: PublicClient,
  held: Address,
  deal: Address,
  rewards: Address,
  blockNumber?: bigint,
): Promise<{ heldAs: Address[]; excluded: Address[]; controller: Address }> {
  const at = blockNumber === undefined ? {} : { blockNumber };
  const subject = async (abi: typeof tokenDealAbi | typeof dealAbi, functionName: "token" | "vault") => {
    try {
      return getAddress(
        await client.readContract({ address: deal, abi: abi as typeof tokenDealAbi, functionName: functionName as "token", ...at }),
      );
    } catch (error) {
      if (isMissingFunction(error)) return undefined;
      throw error;
    }
  };
  const [token, vault] = await Promise.all([subject(tokenDealAbi, "token"), subject(dealAbi, "vault")]);

  if (vault !== getAddress(held) && token !== getAddress(held)) {
    throw new Error(`cannot tell what kind of deal ${deal} is: it is about neither a token nor an index called ${held}`);
  }
  // Both kinds name their DAC the same way.
  const dac = await client.readContract({ address: deal, abi: tokenDealAbi, functionName: "dac", ...at });
  const controller = getAddress(await client.readContract({ address: dac, abi: dacAbi, functionName: "getAssetController", ...at }));
  if (vault === getAddress(held)) return { heldAs: [], excluded: defaultExclusions(held, deal, rewards), controller };

  const [wrapped, proxy] = await Promise.all([
    client.readContract({ address: deal, abi: tokenDealAbi, functionName: "wrappedToken", ...at }),
    client.readContract({ address: deal, abi: tokenDealAbi, functionName: "proxy", ...at }),
  ]);
  const heldAs = wrapped === ZERO_ADDRESS ? [] : [getAddress(wrapped)];
  return {
    heldAs,
    excluded: tokenExclusions({ token: held, deal, rewards, proxy, treasury: controller, wrapped: heldAs[0] }),
    controller,
  };
}

/**
 * From this share of an epoch's weight up, an account is looked at for what it
 * is: one part in ten thousand. Below it a contract that holds for others
 * takes next to nothing, and an epoch can have a hundred thousand holders.
 */
export const LOOKED_AT_FROM = 10_000n;

const PROBE_CHUNK = 300;
/** Questions asked of each account looked at. */
const PROBES = 4;

/**
 * Accounts that hold the token for others, found on the chain itself:
 *
 * - a liquidity pool of the token, of the kind that names its two tokens
 *   (`token0`, `token1`: Uniswap V2 and V3, Aerodrome and their many forks).
 *   What such a pool holds belongs to its liquidity providers, and a payout
 *   sent to it is lost to everybody or taken by whoever comes first;
 * - a contract of the deal's own DAC, by its asset controller's word: its
 *   deals, their rewards contracts, its treasury;
 * - a contract of Bankr's own launches, by its launch factory's word
 *   (`isSuite`): a launch's vesting escrow, its holder rewards distributor,
 *   the buyback, the tokens it launched. Before the factory existed nothing is.
 *
 * Read at the epoch's last block, for every account with at least one part in
 * ten thousand of the epoch's weight under the deal's fixed rules, so that
 * whoever works the epoch out again finds the same accounts. A pooling
 * contract of another kind (a lending market, a vault) is not found this way:
 * it has to be left out by name, and whoever verifies accepts it by name.
 */
export async function contractExclusions(
  client: PublicClient,
  held: Address[],
  controller: Address,
  weights: Weights,
  blockNumber: bigint,
): Promise<Address[]> {
  const tokens = new Set(held.map((a) => getAddress(a)));
  const candidates = [...weights.byAccount].filter(([, weight]) => weight * LOOKED_AT_FROM >= weights.total).map(([account]) => account);
  const found: Address[] = [];

  for (let i = 0; i < candidates.length; i += PROBE_CHUNK) {
    const chunk = candidates.slice(i, i + PROBE_CHUNK);
    const calls = chunk.flatMap(
      (account) =>
        [
          { address: account, abi: poolAbi, functionName: "token0" },
          { address: account, abi: poolAbi, functionName: "token1" },
          { address: controller, abi: assetControllerAbi, functionName: "isControlledAddress", args: [account] },
          { address: BASE_MAINNET.bankrLaunchFactory, abi: bankrLaunchFactoryAbi, functionName: "isSuite", args: [account] },
        ] as const,
    );
    let answers: unknown[];
    if (typeof client.multicall === "function") {
      const results = await client.multicall({ contracts: calls, blockNumber, allowFailure: true, batchSize: 1 << 20 });
      answers = results.map((r) => (r.status === "success" ? r.result : undefined));
    } else {
      answers = await Promise.all(
        calls.map((call) =>
          client.readContract({ ...call, blockNumber } as Parameters<PublicClient["readContract"]>[0]).catch((error: unknown) => {
            // An account that is no such contract has no answer; an RPC that fails is another matter.
            if (isMissingFunction(error)) return undefined;
            throw error;
          }),
        ),
      );
    }
    chunk.forEach((account, n) => {
      const [token0, token1, controlled, bankrs] = answers.slice(n * PROBES, n * PROBES + PROBES);
      const names = (value: unknown) => typeof value === "string" && isAddress(value) && tokens.has(getAddress(value));
      if (names(token0) || names(token1) || controlled === true || bankrs === true) found.push(account);
    });
  }
  return found;
}

const BALANCE_CHUNK = 400;

/** `balanceOf` for many accounts at one block: batched where the client can, one by one otherwise. */
async function balancesAt(client: PublicClient, token: Address, accounts: Address[], blockNumber: bigint): Promise<bigint[]> {
  const out: bigint[] = [];
  for (let i = 0; i < accounts.length; i += BALANCE_CHUNK) {
    const chunk = accounts.slice(i, i + BALANCE_CHUNK);
    if (typeof client.multicall === "function") {
      const results = await client.multicall({
        contracts: chunk.map((account) => ({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [account] }) as const),
        blockNumber,
        allowFailure: false,
        batchSize: 1 << 20,
      });
      out.push(...(results as bigint[]));
    } else {
      out.push(
        ...(await Promise.all(
          chunk.map((account) =>
            client.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [account], blockNumber }),
          ),
        )),
      );
    }
  }
  return out;
}

/**
 * Checks a transfer history against the token itself. Replayed from its first
 * transfer, every balance must be the one the token reports at `toBlock`, and
 * together they must add up to its supply. A history that starts too late, was
 * cut short, or lost records on the way fails here instead of quietly paying
 * the wrong holders.
 */
export async function checkHistory(client: PublicClient, token: Address, transfers: Transfer[], toBlock: bigint): Promise<void> {
  const balances = new Map<Address, bigint>();
  for (const t of transfers) {
    if (t.blockNumber > toBlock) break;
    // The zero address is left out: a mint has no sender to debit, and what a
    // token keeps at that address is read from the token below.
    if (t.from !== ZERO_ADDRESS) balances.set(t.from, (balances.get(t.from) ?? 0n) - t.value);
    if (t.to !== ZERO_ADDRESS) balances.set(t.to, (balances.get(t.to) ?? 0n) + t.value);
  }

  const holders = [...balances].filter(([, balance]) => balance !== 0n);
  const actual = await balancesAt(client, token, holders.map(([account]) => account), toBlock);
  let sum = 0n;
  holders.forEach(([account, balance], n) => {
    if (balance !== actual[n]) {
      throw new Error(
        `transfer history of ${token} is incomplete: it gives ${account} ${balance} at block ${toBlock}, the token says ${actual[n]}`,
      );
    }
    sum += balance;
  });

  const [supply, atZero] = await Promise.all([
    client.readContract({ address: token, abi: erc20Abi, functionName: "totalSupply", blockNumber: toBlock }),
    // Some tokens accept transfers to the zero address without burning; most report nothing there.
    client
      .readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [ZERO_ADDRESS], blockNumber: toBlock })
      .catch((error: unknown) => {
        if (isMissingFunction(error)) return 0n;
        throw error;
      }),
  ]);
  if (sum + atZero !== supply) {
    throw new Error(
      `transfer history of ${token} is incomplete: it accounts for ${sum + atZero} at block ${toBlock}, the supply is ${supply}`,
    );
  }
}

/**
 * The histories of the token and of everything that counts as holding it, as
 * one, each checked against the token it came from: at the epoch's last block,
 * and at the block before its first. Most of an epoch's weight comes from
 * balances held since before it began, so both ends are held to the chain;
 * what could still go unnoticed is a pair of records inside the window that
 * cancel each other out.
 */
export async function loadHoldings(
  client: PublicClient,
  loadTransfers: BuildEpochInput["loadTransfers"],
  tokens: Address[],
  toBlock: bigint,
  fromBlock?: bigint,
): Promise<Transfer[]> {
  const histories: Transfer[][] = [];
  const spelled = new Map<string, Address>();
  const spell = (address: Address): Address => {
    let checked = spelled.get(address);
    if (!checked) spelled.set(address, (checked = getAddress(address)));
    return checked;
  };
  // One after another: transfer history is the heaviest thing asked of the RPC.
  for (const token of tokens) {
    // Addresses are compared as they are written, so they are written one way,
    // whatever the source of the history does.
    const history = (await loadTransfers(token, toBlock)).map((t) => ({ ...t, from: spell(t.from), to: spell(t.to) }));
    await checkHistory(client, token, history, toBlock);
    if (fromBlock !== undefined && fromBlock > 0n) {
      if (history.some((t) => t.blockNumber < fromBlock)) {
        await checkHistory(client, token, history, fromBlock - 1n);
      } else {
        // A history with nothing from before the epoch says the token had no
        // holder then. That has to be true of the token, or the history
        // simply starts too late.
        const supply = await client
          .readContract({ address: token, abi: erc20Abi, functionName: "totalSupply", blockNumber: fromBlock - 1n })
          .catch((error: unknown) => {
            // Not there yet at that block.
            if (isMissingFunction(error)) return 0n;
            throw error;
          });
        if (supply !== 0n) {
          throw new Error(
            `transfer history of ${token} is incomplete: it has nothing before block ${fromBlock}, where the supply was already ${supply}`,
          );
        }
      }
    }
    if (fromBlock !== undefined) await checkSample(client, token, history, fromBlock, toBlock);
    histories.push(history);
  }
  return mergeTransfers(histories);
}

const SAMPLED_BLOCKS = 16;

/**
 * Holds what a history says of a spread of the epoch's blocks to the chain's
 * own record of them: the block's time, by which holding time is measured,
 * and the transfers in it. A record placed in the wrong second or the wrong
 * block moves weight without touching any balance at either end of the epoch.
 * Every block would be the whole answer and thousands of requests; the first,
 * the last and a spread between them catch a source that is wrong as a rule,
 * and all of them are looked at when there are few.
 */
async function checkSample(client: PublicClient, token: Address, history: Transfer[], fromBlock: bigint, toBlock: bigint): Promise<void> {
  const byBlock = new Map<bigint, Transfer[]>();
  for (const t of history) {
    if (t.blockNumber < fromBlock || t.blockNumber > toBlock) continue;
    const records = byBlock.get(t.blockNumber) ?? [];
    if (records.length && records[0]!.timestamp !== t.timestamp) {
      throw new Error(`transfer history of ${token} gives block ${t.blockNumber} two times, ${records[0]!.timestamp} and ${t.timestamp}`);
    }
    records.push(t);
    byBlock.set(t.blockNumber, records);
  }
  const blocks = [...byBlock.keys()];
  const step = Math.max(1, Math.ceil(blocks.length / SAMPLED_BLOCKS));
  const sample = blocks.filter((_, n) => n % step === 0 || n === blocks.length - 1);
  const line = (t: { logIndex: number; from: Address; to: Address; value: bigint }) =>
    `${t.logIndex}:${getAddress(t.from)}:${getAddress(t.to)}:${t.value}`;

  await Promise.all(
    sample.map(async (blockNumber) => {
      const records = byBlock.get(blockNumber)!;
      const [header, logs] = await Promise.all([
        client.getBlock({ blockNumber }),
        client.getLogs({ address: token, event: transferEvent, fromBlock: blockNumber, toBlock: blockNumber }),
      ]);
      if (Number(header.timestamp) !== records[0]!.timestamp) {
        throw new Error(
          `transfer history of ${token} gives block ${blockNumber} the time ${records[0]!.timestamp}, the chain says ${header.timestamp}`,
        );
      }
      const onChain = logs
        .filter((log) => log.args.from && log.args.to && log.args.value !== undefined && log.args.value !== 0n)
        .map((log) => line({ logIndex: log.logIndex, from: log.args.from!, to: log.args.to!, value: log.args.value! }))
        .sort();
      const stated = records.map(line).sort();
      if (onChain.length !== stated.length || onChain.some((entry, n) => entry !== stated[n])) {
        throw new Error(
          `transfer history of ${token} gives block ${blockNumber} ${stated.length} transfer(s), and they are not the ${onChain.length} the chain has there`,
        );
      }
    }),
  );
}

/**
 * The newest block that cannot be reorganised any more, or failing that the
 * newest safe one, and which of the two it is: on Base the first trails the
 * head by about twenty minutes, the second by under a minute.
 */
export async function settledBlock(client: PublicClient): Promise<{ number: bigint; tag: "finalized" | "safe" }> {
  for (const tag of ["finalized", "safe"] as const) {
    try {
      const block = await client.getBlock({ blockTag: tag });
      if (block?.number !== null && block?.number !== undefined) return { number: block.number, tag };
    } catch {
      // Not every RPC knows these tags.
    }
  }
  throw new Error("this RPC does not say which blocks are final: pass the epoch's last block explicitly");
}

/** What an epoch is computed from, once its block range and totals are settled. */
interface EpochTerms {
  client: PublicClient;
  rewards: Address;
  index: Address;
  deal: Address;
  chainId: number;
  fromBlock: bigint;
  toBlock: bigint;
  /** What the split is worked out from: the totals, before any share falls under a floor. */
  totals: { token: Address; total: bigint }[];
  floors?: Floor[];
  exclude?: Address[];
  uri?: string;
  loadTransfers: BuildEpochInput["loadTransfers"];
}

/**
 * Who holds, and how much time each held, over a block range: the one place
 * where building an epoch and working it out again meet. `extra` are the
 * addresses somebody chose to leave out beyond the rules.
 */
export async function holderWeights(
  client: PublicClient,
  loadTransfers: BuildEpochInput["loadTransfers"],
  scope: { index: Address; deal: Address; rewards: Address; fromBlock: bigint; toBlock: bigint; extra?: Address[] },
): Promise<{
  window: { fromBlock: bigint; toBlock: bigint; start: number; end: number };
  heldAs: Address[];
  /** Left out by the deal's rules: its fixed list, and the contracts found on the chain. */
  ruled: Address[];
  excluded: Address[];
  weights: Weights;
}> {
  const { index, deal, rewards, fromBlock, toBlock } = scope;
  const [startBlock, endBlock] = await Promise.all([
    client.getBlock({ blockNumber: fromBlock }),
    client.getBlock({ blockNumber: toBlock + 1n }),
  ]);
  const window = { fromBlock, toBlock, start: Number(startBlock.timestamp), end: Number(endBlock.timestamp) };
  if (window.end <= window.start) throw new NoTimeError();

  const rules = await holderScope(client, index, deal, rewards, toBlock);
  const transfers = await loadHoldings(client, loadTransfers, [index, ...rules.heldAs], toBlock, fromBlock);
  // Found under the fixed rules alone, so that what somebody adds by name
  // cannot change which contracts the chain is asked about.
  const found = await contractExclusions(
    client,
    [index, ...rules.heldAs],
    rules.controller,
    computeWeights(transfers, window, rules.excluded),
    toBlock,
  );
  const ruled = [...new Set([...rules.excluded, ...found])];
  const excluded = [...new Set([...ruled, ...(scope.extra ?? []).map((a) => getAddress(a))])];
  return { window, heldAs: rules.heldAs, ruled, excluded, weights: computeWeights(transfers, window, excluded) };
}

/** Who held the token over a block range, weighted by time, and what each gets of the totals. */
async function computeEpoch(terms: EpochTerms): Promise<EpochFile> {
  const { client, rewards, index, deal, fromBlock, toBlock } = terms;
  checkTotals(terms.totals, terms.floors ?? []);
  const { window, heldAs, excluded, weights } = await holderWeights(client, terms.loadTransfers, {
    index,
    deal,
    rewards,
    fromBlock,
    toBlock,
    extra: terms.exclude,
  });
  const floors = (terms.floors ?? []).filter((f) => f.least > 1n);
  const { allocations, setAside } = allocateWithFloors(weights, terms.totals, floors);
  if (allocations.length > EPOCH_LIMITS.allocations) {
    throw new Error(
      `the epoch would pay ${allocations.length} allocations (${weights.byAccount.size} holders, ${terms.totals.length} tokens), and a file holds ${EPOCH_LIMITS.allocations}: ` +
        "name a smallest payout for each token, so that shares too small to be worth a claim stay in the budget",
    );
  }
  if (allocations.length === 0) throw new Error("no holder's share reaches the smallest payout: nothing to distribute");
  const root = buildTree(allocations).root as Hex;
  const base = new Map(terms.totals.map((t) => [getAddress(t.token), t.total]));

  const file: EpochFile = {
    version: 1,
    chainId: terms.chainId,
    rewards: getAddress(rewards),
    index: getAddress(index),
    ...(heldAs.length ? { heldAs } : {}),
    fromBlock: fromBlock.toString(),
    toBlock: toBlock.toString(),
    windowStart: window.start,
    windowEnd: window.end,
    excluded,
    totals: setAside.map((t) => ({ token: t.token, total: t.total.toString() })),
    ...(floors.length
      ? {
          floors: floors.map((f) => ({
            token: getAddress(f.token),
            least: f.least.toString(),
            of: base.get(getAddress(f.token))!.toString(),
          })),
        }
      : {}),
    holders: weights.byAccount.size,
    totalWeight: weights.total.toString(),
    root,
    allocations: allocations.map((a) => ({ account: a.account, token: a.token, amount: a.amount.toString() })),
    uri: (terms.uri ?? "").replaceAll("{root}", root),
  };
  // What is built is held to the limits of what is read: a file nobody after
  // this could use is refused here, with the reason.
  return checkEpochFile(file);
}

/** Totals and floors as an epoch can carry them. */
function checkTotals(totals: { token: Address; total: bigint }[], floors: Floor[]): void {
  if (totals.length === 0 || totals.length > EPOCH_LIMITS.tokens) {
    throw new Error(`an epoch distributes one to ${EPOCH_LIMITS.tokens} tokens`);
  }
  const tokens = totals.map((t) => getAddress(t.token));
  if (new Set(tokens).size !== tokens.length) throw new Error("a token appears twice in the totals");
  if (totals.some((t) => t.total <= 0n)) throw new Error("a total has to be above zero");
  for (const f of floors) {
    if (!tokens.includes(getAddress(f.token))) throw new Error(`a smallest payout is named for ${f.token}, which the epoch does not distribute`);
    if (f.least < 0n) throw new Error("a smallest payout is not negative");
  }
  if (new Set(floors.map((f) => getAddress(f.token))).size !== floors.length) throw new Error("a token has two smallest payouts");
}

/** The totals a file's split was worked out from, and its floors. */
export function splitOf(file: EpochFile): { totals: { token: Address; total: bigint }[]; floors: Floor[] } {
  const of = new Map((file.floors ?? []).map((f) => [getAddress(f.token), BigInt(f.of)]));
  return {
    totals: file.totals.map((t) => ({ token: getAddress(t.token), total: of.get(getAddress(t.token)) ?? BigInt(t.total) })),
    floors: (file.floors ?? []).map((f) => ({ token: getAddress(f.token), least: BigInt(f.least) })),
  };
}

/**
 * Builds the next epoch for a rewards contract: who held the index, for how long,
 * between the end of the previous epoch and `toBlock`, and what each is owed.
 *
 * Without `toBlock` the epoch ends at the newest block that is final: a root
 * published for blocks that are later reorganised would describe a history
 * that did not happen.
 */
export async function buildEpoch(input: BuildEpochInput): Promise<EpochFile> {
  const { client, rewards } = input;
  const read = { address: rewards, abi: rewardsAbi } as const;

  const [index, deal, fromBlock, head, chainId] = await Promise.all([
    client.readContract({ ...read, functionName: "index" }),
    client.readContract({ ...read, functionName: "deal" }),
    client.readContract({ ...read, functionName: "nextFromBlock" }),
    client.getBlockNumber(),
    client.getChainId(),
  ]);

  let toBlock = input.toBlock;
  if (toBlock === undefined) {
    const settled = await settledBlock(client);
    toBlock = settled.number;
    if (settled.tag === "safe") {
      input.note?.(`this RPC names no final block: the epoch ends at its newest safe block, ${toBlock}, which is under a minute old on Base`);
    }
  }
  if (toBlock < fromBlock) throw new Error(`nothing to cover yet: the next epoch starts at block ${fromBlock}, and block ${toBlock} is the newest it could end at`);
  if (toBlock >= head) throw new Error(`block ${toBlock} is not finished yet (head is ${head})`);

  for (const { token, total } of input.totals) {
    const budget = await client.readContract({ ...read, functionName: "budget", args: [token] });
    if (total > budget) throw new Error(`total ${total} of ${token} exceeds the budget ${budget}`);
  }

  return computeEpoch({ ...input, index, deal, chainId, fromBlock, toBlock });
}

/**
 * Builds the allocation file of an epoch that is already published, from the
 * chain alone: its block range and totals are the ones the contract recorded.
 * This is how a lost file is recovered. Addresses that were left out beyond the
 * deal's own rules have to be named again; with other holder rules the root
 * comes out different, and `matches` says so.
 */
export async function rebuildEpoch(input: {
  client: PublicClient;
  rewards: Address;
  epochId: bigint;
  loadTransfers: BuildEpochInput["loadTransfers"];
  exclude?: Address[];
  /** The epoch's smallest payouts, if it had any, with the totals the split was worked out from. */
  floors?: { token: Address; least: bigint; of: bigint }[];
  uri?: string;
}): Promise<{ file: EpochFile; published: Hex; matches: boolean }> {
  const { client, rewards, epochId } = input;
  const read = { address: rewards, abi: rewardsAbi } as const;
  const [index, deal, chainId, epoch] = await Promise.all([
    client.readContract({ ...read, functionName: "index" }),
    client.readContract({ ...read, functionName: "deal" }),
    client.getChainId(),
    client.readContract({ ...read, functionName: "epoch", args: [epochId] }),
  ]);
  if (BigInt(epoch.root) === 0n) throw new Error(`${rewards} has no epoch ${epochId}`);

  const totals = await Promise.all(
    epoch.tokens.map(async (token) => ({
      token,
      total: await client.readContract({ ...read, functionName: "epochTotal", args: [epochId, token] }),
    })),
  );
  const of = new Map((input.floors ?? []).map((f) => [getAddress(f.token), f.of]));
  const file = await computeEpoch({
    ...input,
    index,
    deal,
    chainId,
    fromBlock: epoch.fromBlock,
    toBlock: epoch.toBlock,
    totals: totals.map((t) => ({ token: t.token, total: of.get(getAddress(t.token)) ?? t.total })),
    floors: (input.floors ?? []).map((f) => ({ token: f.token, least: f.least })),
  });
  // The same root, and the same amounts set aside: with a floor the second does not follow from the first.
  const setAside = new Map(file.totals.map((t) => [getAddress(t.token), BigInt(t.total)]));
  const matches =
    file.root.toLowerCase() === epoch.root.toLowerCase() && totals.every((t) => setAside.get(getAddress(t.token)) === t.total);
  return { file, published: epoch.root, matches };
}

export function allocationsOf(file: EpochFile): Allocation[] {
  return file.allocations.map((a) => ({
    account: getAddress(a.account),
    token: getAddress(a.token),
    amount: BigInt(a.amount),
  }));
}

/** What an epoch file may hold. The contract takes at most 16 tokens per epoch. */
export const EPOCH_LIMITS = { tokens: 16, allocations: 200_000, excluded: 1_000, heldAs: 8, uri: 2_048 } as const;

const MAX_UINT256 = 2n ** 256n - 1n;
const MAX_UINT64 = 2n ** 64n - 1n;

const DECIMAL = /^(0|[1-9][0-9]{0,77})$/;

/**
 * Reads untrusted JSON as an epoch file: every field must be there, of the
 * right type and within bounds. Returns a clean copy with nothing else in it,
 * addresses in checksum form. Throws with the reason otherwise.
 */
export function parseEpochFile(raw: unknown): EpochFile {
  const fail = (message: string): never => {
    throw new Error(message);
  };
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) fail("not an epoch file");
  const f = raw as Record<string, unknown>;

  const address = (value: unknown, what: string): Address =>
    typeof value === "string" && isAddress(value) ? getAddress(value) : fail(`${what} is not an address`);
  const amount = (value: unknown, what: string, most: bigint = MAX_UINT256): string =>
    typeof value === "string" && DECIMAL.test(value) && BigInt(value) <= most ? value : fail(`${what} is not a decimal amount`);
  const count = (value: unknown, what: string): number =>
    typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : fail(`${what} is not a count`);
  const list = (value: unknown, what: string, most: number): unknown[] =>
    Array.isArray(value) && value.length <= most ? value : fail(`${what} is not a list of at most ${most}`);
  const entry = (value: unknown, what: string): Record<string, unknown> =>
    typeof value === "object" && value !== null ? (value as Record<string, unknown>) : fail(`${what} is malformed`);

  if (f.version !== 1) fail(`unsupported epoch file version ${String(f.version)}`);
  const root = typeof f.root === "string" && isHex(f.root) && f.root.length === 66 ? (f.root as Hex) : fail("root is not a 32-byte hex value");
  // Printable text only: it is shown to people, and stored.
  const uri =
    typeof f.uri === "string" && f.uri.length <= EPOCH_LIMITS.uri && !/[\u0000-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/.test(f.uri)
      ? f.uri
      : fail("uri is not a short line of text");

  const totals = list(f.totals, "totals", EPOCH_LIMITS.tokens).map((t, n) => {
    const e = entry(t, `totals[${n}]`);
    return { token: address(e.token, `totals[${n}].token`), total: amount(e.total, `totals[${n}].total`) };
  });
  if (new Set(totals.map((t) => t.token)).size !== totals.length) fail("a token appears twice in totals");

  const allocations = list(f.allocations, "allocations", EPOCH_LIMITS.allocations).map((a, n) => {
    const e = entry(a, `allocations[${n}]`);
    return {
      account: address(e.account, `allocations[${n}].account`),
      token: address(e.token, `allocations[${n}].token`),
      amount: amount(e.amount, `allocations[${n}].amount`),
    };
  });

  const floors =
    f.floors === undefined
      ? []
      : list(f.floors, "floors", EPOCH_LIMITS.tokens).map((x, n) => {
          const e = entry(x, `floors[${n}]`);
          return { token: address(e.token, `floors[${n}].token`), least: amount(e.least, `floors[${n}].least`), of: amount(e.of, `floors[${n}].of`) };
        });
  for (const floor of floors) {
    const total = totals.find((t) => t.token === floor.token) ?? fail(`a smallest payout is named for ${floor.token}, which the epoch does not distribute`);
    if (BigInt(floor.of) < BigInt(total.total)) fail(`more of ${floor.token} is set aside than the split was worked out from`);
  }
  if (new Set(floors.map((x) => x.token)).size !== floors.length) fail("a token appears twice in floors");

  const heldAs =
    f.heldAs === undefined ? [] : list(f.heldAs, "heldAs", EPOCH_LIMITS.heldAs).map((a, n) => address(a, `heldAs[${n}]`));
  const file: EpochFile = {
    version: 1,
    chainId: count(f.chainId, "chainId"),
    rewards: address(f.rewards, "rewards"),
    index: address(f.index, "index"),
    ...(heldAs.length ? { heldAs } : {}),
    fromBlock: amount(f.fromBlock, "fromBlock", MAX_UINT64),
    toBlock: amount(f.toBlock, "toBlock", MAX_UINT64),
    windowStart: count(f.windowStart, "windowStart"),
    windowEnd: count(f.windowEnd, "windowEnd"),
    excluded: list(f.excluded, "excluded", EPOCH_LIMITS.excluded).map((a, n) => address(a, `excluded[${n}]`)),
    totals,
    ...(floors.length ? { floors } : {}),
    holders: count(f.holders, "holders"),
    totalWeight: amount(f.totalWeight, "totalWeight"),
    root,
    allocations,
    uri,
  };
  if (BigInt(file.fromBlock) > BigInt(file.toBlock)) fail("the block range ends before it starts");
  if (file.windowEnd <= file.windowStart) fail("the window ends before it starts");
  return file;
}

/**
 * Checks a file against itself: it is well formed, the allocations hash to the
 * stated root, and no token is handed out beyond its total. Returns the clean
 * copy `parseEpochFile` makes. Throws with the reason otherwise.
 *
 * This says nothing about whether the allocations are the right ones: see
 * `recomputeEpoch`.
 */
export function checkEpochFile(raw: unknown): EpochFile {
  const file = parseEpochFile(raw);
  const allocations = allocationsOf(file);
  return checkAllocations(file, allocations, buildTree(allocations).root);
}

/**
 * The same check for a service: the hashing, which takes seconds for a large
 * file, gives way to other work at every `pause`. Returns the tree it made as
 * well (see `packTree`), so the file is hashed once and not again when its
 * proofs are asked for.
 */
export async function checkEpochFileGently(raw: unknown, pause: () => Promise<void>): Promise<{ file: EpochFile; tree: Uint8Array }> {
  const file = parseEpochFile(raw);
  const allocations = allocationsOf(file);
  const tree = await packTree(allocations, pause);
  return { file: checkAllocations(file, allocations, packedRoot(tree)), tree };
}

function checkAllocations(file: EpochFile, allocations: Allocation[], root: string): EpochFile {
  if (root.toLowerCase() !== file.root.toLowerCase()) {
    throw new Error(`allocations hash to ${root}, the file states ${file.root}`);
  }

  const sums = new Map<string, bigint>();
  for (const a of allocations) {
    if (a.amount <= 0n) throw new Error(`non-positive allocation for ${a.account}`);
    sums.set(a.token, (sums.get(a.token) ?? 0n) + a.amount);
  }
  const totals = new Map(file.totals.map((t) => [t.token as string, BigInt(t.total)]));
  for (const [token, sum] of sums) {
    const total = totals.get(token);
    if (total === undefined) throw new Error(`allocations in ${token}, which the epoch does not distribute`);
    if (sum > total) throw new Error(`allocations in ${token} add up to ${sum}, above the total ${total}`);
  }
  return file;
}
