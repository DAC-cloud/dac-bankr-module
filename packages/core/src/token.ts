import {
  encodeAbiParameters,
  encodeFunctionData,
  encodePacked,
  erc20Abi,
  getAddress,
  keccak256,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { bankrEscrowAbi, bankrLaunchFactoryAbi, bankrLaunchSettingsAbi, bankrLedgerAbi, dopplerFeesAbi, dopplerTokenAbi, feeProxyAbi, moduleAbi } from "./abi.ts";
import { withBuilderCodes, type BuilderCodesOption } from "./attribution.ts";
import { BASE_MAINNET } from "./addresses.ts";

/** A Uniswap v4 pool key, as Doppler stores it. */
export interface PoolKey {
  currency0: Address;
  currency1: Address;
  fee: number;
  tickSpacing: number;
  hooks: Address;
}

export function poolIdOf(key: PoolKey): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
      [key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks],
    ),
  );
}

/** The fee ledger's bucket ids (Bankr's BucketIds.sol): the creators' bucket, and the early-trading surplus. */
export function bankrBuckets(poolId: Hex): { creator: Hex; decay: Hex } {
  return {
    creator: keccak256(encodePacked(["bytes32", "string"], [poolId, "creator"])),
    decay: keccak256(encodePacked(["bytes32", "string"], [poolId, "decay"])),
  };
}

/** Doppler's pool status for a locked launch: the liquidity can never be withdrawn. */
const STATUS_LOCKED = 2;
const ZERO: Address = "0x0000000000000000000000000000000000000000";

/**
 * How a Bankr token was launched. `doppler`: through Doppler, Bankr's path
 * until the end of November 2026, the only one that paired a token with an
 * index. `bankr`: through Bankr's own contracts (Launch v4, the Launch SDK).
 * Each has its own token deal kind.
 */
export type LaunchKind = "doppler" | "bankr";

export interface TokenPool {
  kind: LaunchKind;
  token: Address;
  /** What the pool is quoted in: for a paired launch, the index token. */
  quote: Address;
  locked: boolean;
  key: PoolKey;
  poolId: Hex;
  /** Where the creator's fee share is kept: the pool id at Doppler, the creators' bucket on Bankr's ledger. */
  feeBucket: Hex;
  /** Launch v4: the bucket of the early-trading surplus, which a launchpad may share with the creator. */
  decayBucket?: Hex;
  /** Launch v4: the escrow that holds the vested allocations (zero when nothing vests). */
  escrow?: Address;
  /**
   * Launch v4: the launch allowed a community takeover, by which Bankr's
   * takeover authority can move the creators' fees to somebody else. No token
   * deal takes such a token.
   */
  takeover?: boolean;
}

/**
 * The pool a Bankr token trades in, through whichever path launched it.
 * Doppler is asked first, as the fee proxy does. Throws for a token neither knows.
 */
export async function readTokenPool(client: PublicClient, token: Address): Promise<TokenPool> {
  const [quote, , , , status, key] = await client.readContract({
    address: BASE_MAINNET.dopplerFees,
    abi: dopplerFeesAbi,
    functionName: "getState",
    args: [token],
  });
  if (key.hooks !== ZERO) {
    const poolId = poolIdOf(key);
    return { kind: "doppler", token: getAddress(token), quote: getAddress(quote), locked: status === STATUS_LOCKED, key, poolId, feeBucket: poolId };
  }
  const v4 = await readBankrPool(client, token);
  if (!v4) throw new Error(`${token} was not launched through Bankr: neither Doppler nor Bankr's launch factory knows it`);
  return v4;
}

async function readBankrPool(client: PublicClient, token: Address): Promise<TokenPool | undefined> {
  const factory = { address: BASE_MAINNET.bankrLaunchFactory, abi: bankrLaunchFactoryAbi } as const;
  // Before Bankr's factory existed (an old block, a chain without it) nothing was launched there.
  if (!(await client.getCode({ address: BASE_MAINNET.bankrLaunchFactory }))) return undefined;
  const [[poolId, key], escrow] = await Promise.all([
    client.readContract({ ...factory, functionName: "poolOf", args: [token] }),
    client.readContract({ ...factory, functionName: "vestingEscrowOf", args: [token] }),
  ]);
  if (key.hooks === ZERO) return undefined;
  const buckets = bankrBuckets(poolId);
  const takeover = await client.readContract({
    address: BASE_MAINNET.bankrLedger,
    abi: bankrLedgerAbi,
    functionName: "ctoEligible",
    args: [buckets.creator],
  });
  const quote = getAddress(key.currency0) === getAddress(token) ? key.currency1 : key.currency0;
  return {
    kind: "bankr",
    token: getAddress(token),
    quote: getAddress(quote),
    // Bankr's locker has no function that takes liquidity out.
    locked: true,
    key,
    poolId,
    feeBucket: buckets.creator,
    decayBucket: buckets.decay,
    escrow: getAddress(escrow),
    takeover,
  };
}

/**
 * Whether Bankr itself lists `quote` as a currency to launch against (Launch
 * v4). A launchpad may allow a quote that is not on the list: then the quote
 * is a contract of the launcher's choosing, and the fees paid in it are worth
 * what that contract is worth. Undefined when Bankr's settings cannot say.
 */
export async function quoteListed(client: PublicClient, quote: Address): Promise<boolean | undefined> {
  try {
    const settings = await client.readContract({ address: BASE_MAINNET.bankrLaunchFactory, abi: bankrLaunchFactoryAbi, functionName: "settings" });
    const list = await client.readContract({ address: settings, abi: bankrLaunchSettingsAbi, functionName: "quoteList" });
    return list.some((listed) => getAddress(listed) === getAddress(quote));
  } catch {
    return undefined;
  }
}

export interface Vesting {
  total: bigint;
  released: bigint;
  /** Not released yet: `total - released`. */
  locked: bigint;
  /** Releasable right now. */
  available: bigint;
  /** Unix seconds: nothing unlocks before `cliffAt`, everything has by `endsAt`. */
  cliffAt: number;
  endsAt: number;
}

/**
 * A recipient's vested allocation: inside a Doppler token (Bankr launches use
 * one schedule), or in a Launch v4 token's escrow, where the recipient's pull
 * schedules are summed (push schedules are its holders', never a creator's).
 */
export async function readVesting(client: PublicClient, pool: TokenPool, recipient: Address): Promise<Vesting> {
  if (pool.kind === "bankr") return readEscrowVesting(client, pool.escrow ?? ZERO, recipient);
  const read = { address: pool.token, abi: dopplerTokenAbi } as const;
  const [[total, released], available, start, [cliff, duration]] = await Promise.all([
    client.readContract({ ...read, functionName: "vestingOf", args: [recipient, 0n] }),
    client.readContract({ ...read, functionName: "computeAvailableVestedAmount", args: [recipient] }),
    client.readContract({ ...read, functionName: "vestingStart" }),
    client.readContract({ ...read, functionName: "vestingSchedules", args: [0n] }),
  ]);
  return {
    total,
    released,
    locked: total - released,
    available,
    cliffAt: Number(start) + Number(cliff),
    endsAt: Number(start) + Number(duration),
  };
}

async function readEscrowVesting(client: PublicClient, escrow: Address, recipient: Address): Promise<Vesting> {
  const none = { total: 0n, released: 0n, locked: 0n, available: 0n, cliffAt: 0, endsAt: 0 };
  if (escrow === ZERO) return none;
  const read = { address: escrow, abi: bankrEscrowAbi } as const;
  const [ids, available, start] = await Promise.all([
    client.readContract({ ...read, functionName: "getScheduleIdsOf", args: [recipient] }),
    client.readContract({ ...read, functionName: "computeAvailableVestedAmount", args: [recipient] }),
    client.readContract({ ...read, functionName: "vestingStart" }),
  ]);
  const schedules = await Promise.all(ids.map((id) => client.readContract({ ...read, functionName: "scheduleOf", args: [id] })));
  const v = { ...none, available, cliffAt: Number.MAX_SAFE_INTEGER };
  for (const [, total, released, cliff, duration, push] of schedules) {
    if (push) continue;
    v.total += total;
    v.released += released;
    v.cliffAt = Math.min(v.cliffAt, Number(start) + Number(cliff));
    v.endsAt = Math.max(v.endsAt, Number(start) + Number(duration));
  }
  if (v.total === 0n) return none;
  return { ...v, locked: v.total - v.released };
}

export interface ProxyState {
  owner: Address;
  allowedDac: Address;
  attached: boolean;
  /** Who owned the proxy before the present owner. */
  previousOwner: Address;
  /** The module factory the proxy says made it. */
  module: Address;
  /** Whether that factory confirms it. A contract can name any factory; only the factory's word counts. */
  genuine: boolean;
}

/** Reads a fee proxy. Throws if the address does not answer as one. */
export async function readProxy(client: PublicClient, proxy: Address): Promise<ProxyState> {
  const read = { address: proxy, abi: feeProxyAbi } as const;
  const [owner, allowedDac, attached, previousOwner, module] = await Promise.all([
    client.readContract({ ...read, functionName: "owner" }),
    client.readContract({ ...read, functionName: "allowedDac" }),
    client.readContract({ ...read, functionName: "attached" }),
    client.readContract({ ...read, functionName: "previousOwner" }),
    client.readContract({ ...read, functionName: "MODULE" }),
  ]);
  const genuine = await client
    .readContract({ address: module, abi: moduleAbi, functionName: "isFeeProxy", args: [proxy] })
    .catch(() => false);
  return { owner, allowedDac, attached, previousOwner, module, genuine };
}

/**
 * A beneficiary's share of a token's creator fees; 1e18 is all of it. A
 * Doppler launch's creator has 0.95e18 of the pool fee; a Launch v4 creator's
 * share is of the creators' bucket, after the launch's holders and auto-LP.
 */
export function readFeeShare(client: PublicClient, pool: TokenPool, beneficiary: Address): Promise<bigint> {
  if (pool.kind === "bankr") {
    return client.readContract({
      address: BASE_MAINNET.bankrLedger,
      abi: bankrLedgerAbi,
      functionName: "getShares",
      args: [pool.feeBucket, beneficiary],
    });
  }
  return client.readContract({
    address: BASE_MAINNET.dopplerFees,
    abi: dopplerFeesAbi,
    functionName: "getShares",
    args: [pool.poolId, beneficiary],
  });
}

export interface Transaction {
  to: Address;
  data: Hex;
  value: "0";
  chainId: number;
  /** What the transaction does, for whoever signs it. */
  description: string;
}

/**
 * For a token launched to somebody's own account: the ordinary transactions
 * that account sends to commit the token's income to a fee proxy.
 *
 *   1. Move the fee rights to the proxy. This cannot be taken back. A Launch
 *      v4 token can have two buckets to move: the creators', and the
 *      early-trading surplus when its launchpad shares that.
 *   2. Let the proxy move exactly the vested tokens that are still locked.
 *      The allowance can be withdrawn; the proxy shows it when it is. For a
 *      Launch v4 token the account also has to release its vest from Bankr's
 *      escrow as it unlocks, which only the account itself can do: the proxy
 *      passes on what was released.
 *
 * Any wallet can send them, a Bankr wallet through its transaction-submit API.
 * A Launch v4 token whose launch allowed a community takeover is refused: no
 * token deal takes it.
 */
export async function commitTransactions(
  client: PublicClient,
  input: { token: Address; proxy: Address; recipient: Address; builderCodes?: BuilderCodesOption },
): Promise<{ transactions: Transaction[]; feeShare: bigint; locked: bigint; kind: LaunchKind }> {
  const token = getAddress(input.token);
  const proxy = getAddress(input.proxy);
  const recipient = getAddress(input.recipient);
  const [pool, chainId] = await Promise.all([readTokenPool(client, token), client.getChainId()]);
  if (pool.takeover) {
    throw new Error(`${token}'s launch allows a community takeover of its fees: no token deal takes it, so nothing is committed`);
  }
  const [feeShare, vesting, decayShare] = await Promise.all([
    readFeeShare(client, pool, recipient),
    readVesting(client, pool, recipient),
    pool.decayBucket
      ? client.readContract({ address: BASE_MAINNET.bankrLedger, abi: bankrLedgerAbi, functionName: "getShares", args: [pool.decayBucket, recipient] })
      : 0n,
  ]);

  const transactions: Transaction[] = [];
  const tx = (to: Address, data: Hex, description: string) =>
    transactions.push({ to, data: withBuilderCodes(data, input.builderCodes), value: "0", chainId, description });
  const fees = pool.kind === "bankr" ? BASE_MAINNET.bankrLedger : BASE_MAINNET.dopplerFees;
  const abi = pool.kind === "bankr" ? bankrLedgerAbi : dopplerFeesAbi;
  if (feeShare > 0n) {
    tx(
      fees,
      encodeFunctionData({ abi, functionName: "updateBeneficiary", args: [pool.feeBucket, proxy] }),
      `move the fee rights of ${token} to the proxy ${proxy} (cannot be undone)`,
    );
  }
  if (decayShare > 0n && pool.decayBucket) {
    tx(
      fees,
      encodeFunctionData({ abi: bankrLedgerAbi, functionName: "updateBeneficiary", args: [pool.decayBucket, proxy] }),
      `move the early-trading fee rights of ${token} to the proxy ${proxy} (cannot be undone)`,
    );
  }
  if (vesting.locked > 0n) {
    tx(
      token,
      encodeFunctionData({ abi: erc20Abi, functionName: "approve", args: [proxy, vesting.locked] }),
      pool.kind === "bankr"
        ? `let the proxy move the ${vesting.locked} vested tokens that are still locked, once released from Bankr's escrow ${pool.escrow} (only this account can release them)`
        : `let the proxy move the ${vesting.locked} vested tokens that are still locked, as they unlock`,
    );
  }
  return { transactions, feeShare, locked: vesting.locked, kind: pool.kind };
}

/**
 * For an account that committed a Launch v4 token's vesting by allowance: the
 * transaction that releases what has vested from Bankr's escrow to the
 * account, where the proxy can pull it. Undefined when nothing is available.
 */
export async function releaseTransaction(
  client: PublicClient,
  input: { token: Address; recipient: Address; builderCodes?: BuilderCodesOption },
): Promise<{ transaction?: Transaction; available: bigint }> {
  const pool = await readTokenPool(client, getAddress(input.token));
  if (pool.kind !== "bankr" || !pool.escrow || pool.escrow === ZERO) return { available: 0n };
  const [vesting, chainId] = await Promise.all([readVesting(client, pool, getAddress(input.recipient)), client.getChainId()]);
  if (vesting.available === 0n) return { available: 0n };
  return {
    available: vesting.available,
    transaction: {
      to: pool.escrow,
      data: withBuilderCodes(
        encodeFunctionData({ abi: bankrEscrowAbi, functionName: "release", args: [vesting.available] }),
        input.builderCodes,
      ),
      value: "0",
      chainId,
      description: `release the ${vesting.available} vested tokens of ${pool.token} from Bankr's escrow to this account`,
    },
  };
}
