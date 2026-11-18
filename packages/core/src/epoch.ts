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
import { dacAbi, dealAbi, rewardsAbi, tokenDealAbi } from "./abi.ts";
import { BASE_MAINNET, DEAD_ADDRESS, ZERO_ADDRESS } from "./addresses.ts";
import { buildTree } from "./merkle.ts";
import { mergeTransfers, type Transfer } from "./transfers.ts";
import { allocate, computeWeights, type Allocation } from "./twab.ts";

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
  /** How much of each token the epoch distributes. */
  totals: { token: Address; total: string }[];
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
  /** Last block of the epoch. Default: a few blocks behind the head. */
  toBlock?: bigint;
  /** Extra addresses to leave out, on top of the defaults. */
  exclude?: Address[];
  /** Where the file will be published. `{root}` stands for the epoch's root. */
  uri?: string;
}

/**
 * Addresses that are never holders of an index: burns, the index itself, its
 * manager, Bankr's plumbing, and Doppler's contracts, which hold the index for
 * others once a token is paired with it.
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
  ];
  return [...new Set(list.map((a) => getAddress(a)))];
}

/**
 * The same for a token paired with an index. The token contract holds the
 * unvested allocation, the pool manager the liquidity, Doppler's contracts the
 * fees in transit; the DAC's treasury and the wrapper hold tokens for others.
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
): Promise<{ heldAs: Address[]; excluded: Address[] }> {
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

  if (vault === getAddress(held)) return { heldAs: [], excluded: defaultExclusions(held, deal, rewards) };
  if (token !== getAddress(held)) {
    throw new Error(`cannot tell what kind of deal ${deal} is: it is about neither a token nor an index called ${held}`);
  }

  const [wrapped, proxy, dac] = await Promise.all([
    client.readContract({ address: deal, abi: tokenDealAbi, functionName: "wrappedToken", ...at }),
    client.readContract({ address: deal, abi: tokenDealAbi, functionName: "proxy", ...at }),
    client.readContract({ address: deal, abi: tokenDealAbi, functionName: "dac", ...at }),
  ]);
  const treasury = await client.readContract({ address: dac, abi: dacAbi, functionName: "getAssetController", ...at });
  const heldAs = wrapped === ZERO_ADDRESS ? [] : [getAddress(wrapped)];
  return { heldAs, excluded: tokenExclusions({ token: held, deal, rewards, proxy, treasury, wrapped: heldAs[0] }) };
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
  // One after another: transfer history is the heaviest thing asked of the RPC.
  for (const token of tokens) {
    const history = await loadTransfers(token, toBlock);
    await checkHistory(client, token, history, toBlock);
    // Before its first transfer a token has nothing to compare, and may not exist yet.
    if (fromBlock !== undefined && fromBlock > 0n && history.some((t) => t.blockNumber < fromBlock)) {
      await checkHistory(client, token, history, fromBlock - 1n);
    }
    histories.push(history);
  }
  return mergeTransfers(histories);
}

/** The newest block that cannot be reorganised any more, or failing that the newest safe one. */
async function settledBlock(client: PublicClient): Promise<bigint> {
  for (const blockTag of ["finalized", "safe"] as const) {
    try {
      const block = await client.getBlock({ blockTag });
      if (block?.number !== null && block?.number !== undefined) return block.number;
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
  totals: { token: Address; total: bigint }[];
  exclude?: Address[];
  uri?: string;
  loadTransfers: BuildEpochInput["loadTransfers"];
}

/** Who held the token over a block range, weighted by time, and what each gets of the totals. */
async function computeEpoch(terms: EpochTerms): Promise<EpochFile> {
  const { client, rewards, index, deal, fromBlock, toBlock } = terms;
  const [startBlock, endBlock] = await Promise.all([
    client.getBlock({ blockNumber: fromBlock }),
    client.getBlock({ blockNumber: toBlock + 1n }),
  ]);
  const window = { fromBlock, toBlock, start: Number(startBlock.timestamp), end: Number(endBlock.timestamp) };

  const scope = await holderScope(client, index, deal, rewards, toBlock);
  const excluded = [...new Set([...scope.excluded, ...(terms.exclude ?? []).map((a) => getAddress(a))])];
  const transfers = await loadHoldings(client, terms.loadTransfers, [index, ...scope.heldAs], toBlock, fromBlock);
  const weights = computeWeights(transfers, window, excluded);
  const allocations = allocate(weights, terms.totals);
  const root = buildTree(allocations).root as Hex;

  return {
    version: 1,
    chainId: terms.chainId,
    rewards: getAddress(rewards),
    index: getAddress(index),
    ...(scope.heldAs.length ? { heldAs: scope.heldAs } : {}),
    fromBlock: fromBlock.toString(),
    toBlock: toBlock.toString(),
    windowStart: window.start,
    windowEnd: window.end,
    excluded,
    totals: terms.totals.map((t) => ({ token: getAddress(t.token), total: t.total.toString() })),
    holders: weights.byAccount.size,
    totalWeight: weights.total.toString(),
    root,
    allocations: allocations.map((a) => ({ account: a.account, token: a.token, amount: a.amount.toString() })),
    uri: (terms.uri ?? "").replaceAll("{root}", root),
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

  const toBlock = input.toBlock ?? (await settledBlock(client));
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
  const file = await computeEpoch({
    ...input,
    index,
    deal,
    chainId,
    fromBlock: epoch.fromBlock,
    toBlock: epoch.toBlock,
    totals,
  });
  return { file, published: epoch.root, matches: file.root.toLowerCase() === epoch.root.toLowerCase() };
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
  const uri = typeof f.uri === "string" && f.uri.length <= EPOCH_LIMITS.uri ? f.uri : fail("uri is not a short string");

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
    holders: count(f.holders, "holders"),
    totalWeight: amount(f.totalWeight, "totalWeight"),
    root,
    allocations,
    uri,
  };
  if (BigInt(file.fromBlock) > BigInt(file.toBlock)) fail("the block range ends before it starts");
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

  const root = buildTree(allocations).root;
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
