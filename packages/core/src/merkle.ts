import { StandardMerkleTree } from "@openzeppelin/merkle-tree";
import { getAddress, type Address, type Hex } from "viem";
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
