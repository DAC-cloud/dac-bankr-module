import {
  encodeAbiParameters,
  encodeFunctionData,
  erc20Abi,
  getAddress,
  keccak256,
  type Address,
  type Hex,
  type PublicClient,
} from "viem";
import { dopplerFeesAbi, dopplerTokenAbi, feeProxyAbi, moduleAbi } from "./abi.ts";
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

/** Doppler's pool status for a locked launch: the liquidity can never be withdrawn. */
const STATUS_LOCKED = 2;

export interface TokenPool {
  token: Address;
  /** What the pool is quoted in: for a paired launch, the index token. */
  quote: Address;
  locked: boolean;
  key: PoolKey;
  poolId: Hex;
}

/** The Doppler pool a Bankr token trades in. Throws if Doppler has none for it. */
export async function readTokenPool(client: PublicClient, token: Address): Promise<TokenPool> {
  const [quote, , , , status, key] = await client.readContract({
    address: BASE_MAINNET.dopplerFees,
    abi: dopplerFeesAbi,
    functionName: "getState",
    args: [token],
  });
  if (key.hooks === "0x0000000000000000000000000000000000000000") {
    throw new Error(`${token} was not launched through Doppler's pool initializer`);
  }
  return { token: getAddress(token), quote: getAddress(quote), locked: status === STATUS_LOCKED, key, poolId: poolIdOf(key) };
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

/** A recipient's vested allocation inside a Doppler token (Bankr launches use one schedule). */
export async function readVesting(client: PublicClient, token: Address, recipient: Address): Promise<Vesting> {
  const read = { address: token, abi: dopplerTokenAbi } as const;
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

/** A beneficiary's share of a token's pool fee; 1e18 is all of it (a Bankr creator has 0.95e18). */
export function readFeeShare(client: PublicClient, pool: TokenPool, beneficiary: Address): Promise<bigint> {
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
 * For a token launched to somebody's own account: the two ordinary transactions
 * that account sends to commit the token's income to a fee proxy.
 *
 *   1. Move the fee rights to the proxy. This cannot be taken back.
 *   2. Let the proxy move exactly the vested tokens that are still locked.
 *      The allowance can be withdrawn; the proxy shows it when it is.
 *
 * Any wallet can send them, a Bankr wallet through its transaction-submit API.
 */
export async function commitTransactions(
  client: PublicClient,
  input: { token: Address; proxy: Address; recipient: Address; builderCodes?: BuilderCodesOption },
): Promise<{ transactions: Transaction[]; feeShare: bigint; locked: bigint }> {
  const token = getAddress(input.token);
  const proxy = getAddress(input.proxy);
  const recipient = getAddress(input.recipient);
  const [pool, chainId] = await Promise.all([readTokenPool(client, token), client.getChainId()]);
  const [feeShare, vesting] = await Promise.all([readFeeShare(client, pool, recipient), readVesting(client, token, recipient)]);

  const transactions: Transaction[] = [];
  if (feeShare > 0n) {
    transactions.push({
      to: BASE_MAINNET.dopplerFees,
      data: withBuilderCodes(
        encodeFunctionData({ abi: dopplerFeesAbi, functionName: "updateBeneficiary", args: [pool.poolId, proxy] }),
        input.builderCodes,
      ),
      value: "0",
      chainId,
      description: `move the fee rights of ${token} to the proxy ${proxy} (cannot be undone)`,
    });
  }
  if (vesting.locked > 0n) {
    transactions.push({
      to: token,
      data: withBuilderCodes(
        encodeFunctionData({ abi: erc20Abi, functionName: "approve", args: [proxy, vesting.locked] }),
        input.builderCodes,
      ),
      value: "0",
      chainId,
      description: `let the proxy move the ${vesting.locked} vested tokens that are still locked, as they unlock`,
    });
  }
  return { transactions, feeShare, locked: vesting.locked };
}
