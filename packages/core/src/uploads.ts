import { getAddress, hashTypedData, keccak256, type Account, type Address, type Hex, type PublicClient } from "viem";
import { dealCellOfAbi, dealStakeAbi, rewardsAbi } from "./abi.ts";

/*
 * Who may give an allocations service an epoch file.
 *
 * A file's allocations are held to its root, but the rest of what it says
 * (its link, who it leaves out, its counts) is the word of whoever supplied
 * it, and the first file a service is given for a root is the one it serves.
 * So a service takes a file from the people who answer for the epoch: an
 * agent with stake in the deal behind the rewards contract, who signs for
 * exactly that file, or its own operator. Nobody else's upload is read at all.
 */

/** How long a signed upload stays valid at most: long enough to send a large file, too short to be kept for later. */
export const UPLOAD_VALIDITY_SECONDS = 3_600;

/**
 * The headers a signed upload carries, all five: what was signed (the file's
 * root, the hash of the body, the deadline), by whom, and the signature. They
 * are all a service needs to know who is asking before it reads the body.
 */
export const UPLOAD_HEADERS = {
  root: "x-epoch-root",
  content: "x-epoch-content",
  signer: "x-epoch-signer",
  deadline: "x-epoch-deadline",
  signature: "x-epoch-signature",
} as const;

export interface UploadTicket {
  /** The root of the file being uploaded. */
  root: Hex;
  /** keccak256 of the request body, byte for byte. */
  contentHash: Hex;
  /** Unix time after which the signature is refused. */
  deadline: bigint;
}

/** What an agent signs (EIP-712): this file, for this rewards contract on this chain, until this time. */
export function uploadTypedData(chainId: number, rewards: Address, ticket: UploadTicket) {
  return {
    domain: { name: "Bankr index allocations", version: "1", chainId, verifyingContract: getAddress(rewards) },
    types: {
      EpochUpload: [
        { name: "root", type: "bytes32" },
        { name: "contentHash", type: "bytes32" },
        { name: "deadline", type: "uint64" },
      ],
    },
    primaryType: "EpochUpload",
    message: ticket,
  } as const;
}

export function uploadDigest(chainId: number, rewards: Address, ticket: UploadTicket): Hex {
  return hashTypedData(uploadTypedData(chainId, rewards, ticket));
}

/** The body as it goes over the wire, and the headers that sign for it. */
export async function signUpload(
  account: Account,
  chainId: number,
  rewards: Address,
  root: Hex,
  body: string,
  now: number,
  validFor: number = UPLOAD_VALIDITY_SECONDS / 2,
): Promise<Record<string, string>> {
  if (!account.signTypedData) throw new Error("this account cannot sign typed data");
  const ticket: UploadTicket = { root, contentHash: keccak256(new TextEncoder().encode(body)), deadline: BigInt(now + validFor) };
  const signature = await account.signTypedData(uploadTypedData(chainId, rewards, ticket));
  return {
    [UPLOAD_HEADERS.root]: root,
    [UPLOAD_HEADERS.content]: ticket.contentHash,
    [UPLOAD_HEADERS.signer]: account.address,
    [UPLOAD_HEADERS.deadline]: ticket.deadline.toString(),
    [UPLOAD_HEADERS.signature]: signature,
  };
}

/**
 * The stake an account has in the deal behind a rewards contract, in the
 * deal's own stake token: what makes it one of the deal's agents right now.
 * Zero for anybody else, and once the deal is closed and its agents have left.
 */
export async function agentStake(client: PublicClient, rewards: Address, account: Address): Promise<bigint> {
  const deal = await client.readContract({ address: rewards, abi: rewardsAbi, functionName: "deal" });
  const cell = await client.readContract({ address: deal, abi: dealCellOfAbi, functionName: "getCell" });
  const stakeToken = await client.readContract({ address: cell, abi: dealStakeAbi, functionName: "stakeToken" });
  return client.readContract({
    address: stakeToken,
    abi: [{ type: "function", name: "balanceOf", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] }],
    functionName: "balanceOf",
    args: [account],
  });
}
