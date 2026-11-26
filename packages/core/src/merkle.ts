import { StandardMerkleTree } from "@openzeppelin/merkle-tree";
import { bytesToHex, encodeAbiParameters, getAddress, keccak256, type Address, type Hex } from "viem";
import type { Allocation } from "./twab.ts";

/** Leaf value, as IndexHolderRewards hashes it: (account, token, amount). */
const LEAF_TYPES = ["address", "address", "uint256"];

export type RewardsTree = StandardMerkleTree<[string, string, string]>;

/** OpenZeppelin's StandardMerkleTree over the allocations. The root does not depend on their order. */
export function buildTree(allocations: Allocation[]): RewardsTree {
  if (allocations.length === 0) throw new Error("no allocations");

  const seen = new Set<string>();
  for (const a of allocations) {
    const key = `${getAddress(a.account)}:${getAddress(a.token)}`;
    // The contract tracks claims per (account, token), so each pair gets one leaf.
    if (seen.has(key)) throw new Error(`more than one allocation for ${key}`);
    seen.add(key);
  }

  return StandardMerkleTree.of(
    allocations.map((a) => [getAddress(a.account), getAddress(a.token), a.amount.toString()] as [string, string, string]),
    LEAF_TYPES,
  );
}

export function rootOf(allocations: Allocation[]): Hex {
  return buildTree(allocations).root as Hex;
}

/** Proof for one (account, token) leaf, or undefined if the tree has none. */
export function proofFor(tree: RewardsTree, account: Address, token: Address): { amount: bigint; proof: Hex[] } | undefined {
  const wantAccount = getAddress(account);
  const wantToken = getAddress(token);
  for (const [index, value] of tree.entries()) {
    if (value[0] === wantAccount && value[1] === wantToken) {
      return { amount: BigInt(value[2]), proof: tree.getProof(index) as Hex[] };
    }
  }
  return undefined;
}

/*
 * The same tree, kept as bytes.
 *
 * OpenZeppelin's StandardMerkleTree hashes every leaf when it is made and
 * holds the tree as hex strings: fine for building an epoch, too slow and too
 * large for a service that answers "what is this account owed" out of many
 * files. A packed tree is the tree's nodes in one byte array, 32 bytes each,
 * in OpenZeppelin's own layout (the root first, the sorted leaves last, in
 * reverse). It is made once, stored beside its file, and a proof is read out
 * of it without hashing anything but the one leaf asked for.
 */

/** A leaf as IndexHolderRewards and StandardMerkleTree hash it: keccak256(keccak256(abi.encode(account, token, amount))). */
export function leafHash(account: Address, token: Address, amount: bigint): Uint8Array {
  const encoded = encodeAbiParameters([{ type: "address" }, { type: "address" }, { type: "uint256" }], [account, token, amount]);
  return keccak256(keccak256(encoded, "bytes"), "bytes");
}

const compare = (a: Uint8Array, b: Uint8Array): number => {
  for (let i = 0; i < 32; i++) if (a[i] !== b[i]) return a[i]! - b[i]!;
  return 0;
};

/** The nodes of the allocations' tree, 32 bytes each: `nodes.length / 32` is twice the leaves less one. */
export async function packTree(allocations: Allocation[], pause: () => Promise<void> = () => Promise.resolve()): Promise<Uint8Array> {
  if (allocations.length === 0) throw new Error("no allocations");
  const leaves: Uint8Array[] = [];
  const seen = new Set<string>();
  for (let n = 0; n < allocations.length; n++) {
    const a = allocations[n]!;
    const key = `${a.account.toLowerCase()}:${a.token.toLowerCase()}`;
    if (seen.has(key)) throw new Error(`more than one allocation for ${getAddress(a.account)}:${getAddress(a.token)}`);
    seen.add(key);
    leaves.push(leafHash(a.account, a.token, a.amount));
    // Hashing a large file takes seconds: whoever shares the thread gets a turn.
    if (n % 2_000 === 1_999) await pause();
  }
  leaves.sort(compare);

  const count = 2 * leaves.length - 1;
  const nodes = new Uint8Array(count * 32);
  leaves.forEach((leaf, n) => nodes.set(leaf, (count - 1 - n) * 32));
  const pair = new Uint8Array(64);
  for (let i = count - 1 - leaves.length; i >= 0; i--) {
    const left = nodes.subarray((2 * i + 1) * 32, (2 * i + 2) * 32);
    const right = nodes.subarray((2 * i + 2) * 32, (2 * i + 3) * 32);
    // A pair is hashed smaller first, so a proof needs no left or right.
    if (compare(left, right) <= 0) {
      pair.set(left, 0);
      pair.set(right, 32);
    } else {
      pair.set(right, 0);
      pair.set(left, 32);
    }
    nodes.set(keccak256(pair, "bytes"), i * 32);
    if (i % 4_000 === 0) await pause();
  }
  return nodes;
}

export function packedRoot(nodes: Uint8Array): Hex {
  return bytesToHex(nodes.subarray(0, 32));
}

/** Proof for one leaf out of a packed tree, or undefined if the tree has no such leaf. */
export function packedProof(nodes: Uint8Array, account: Address, token: Address, amount: bigint): Hex[] | undefined {
  const count = nodes.length / 32;
  const leaves = (count + 1) / 2;
  const want = leafHash(account, token, amount);
  // The leaves are sorted, and stored last to first.
  let low = 0;
  let high = leaves - 1;
  let index = -1;
  while (low <= high) {
    const mid = (low + high) >> 1;
    const at = count - 1 - mid;
    const order = compare(nodes.subarray(at * 32, at * 32 + 32), want);
    if (order === 0) {
      index = at;
      break;
    }
    if (order < 0) low = mid + 1;
    else high = mid - 1;
  }
  if (index < 0) return undefined;

  const proof: Hex[] = [];
  while (index > 0) {
    const sibling = index % 2 === 1 ? index + 1 : index - 1;
    proof.push(bytesToHex(nodes.subarray(sibling * 32, sibling * 32 + 32)));
    index = (index - 1) >> 1;
  }
  return proof;
}
