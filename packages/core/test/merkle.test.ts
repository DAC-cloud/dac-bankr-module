import { StandardMerkleTree } from "@openzeppelin/merkle-tree";
import { fixture } from "./fixture.ts";
import { describe, expect, it } from "vitest";
import type { Address, Hex } from "viem";
import {
  buildTree,
  checkEpochFile,
  packTree,
  packedProof,
  packedRoot,
  encodeClaim,
  proofFor,
  proposals,
  withBuilderCodes,
  DAC_MESSAGE,
  dacMessages,
  PROPOSAL,
  type Allocation,
  type EpochFile,
} from "../src/index.ts";

const USDC = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" as Address;
const MAIN = "0x1111111111111111111111111111111111111111" as Address;
/** Whom the fixture's messages hand a role or the proxy to. */
const MESSAGE_TARGET = "0x00000000000000000000000000000000000B0b0b" as Address;
const holder = (n: number) => `0x${n.toString(16).padStart(40, "0")}` as Address;

/** Tree sizes the contract is shown proofs for: one leaf, powers of two and their neighbours. */
const TREE_SIZES = [1, 2, 3, 4, 5, 7, 8, 9, 16, 17, 33];

/** `size` holders of one token, with amounts that tell the trees and the leaves apart. */
const treeOf = (size: number): Allocation[] =>
  Array.from({ length: size }, (_, i) => ({
    account: holder(0x10000 + size * 1000 + i),
    token: USDC,
    amount: BigInt(size) * 1_000_000n + BigInt(i) + 1n,
  }));

const allocations: Allocation[] = [
  { account: holder(0xa1), token: USDC, amount: 6_300_000n },
  { account: holder(0xa1), token: MAIN, amount: 18_750n * 10n ** 18n },
  { account: holder(0xb2), token: USDC, amount: 2_100_000n },
  { account: holder(0xb2), token: MAIN, amount: 6_250n * 10n ** 18n },
  { account: holder(0xc3), token: USDC, amount: 1n },
];

const file: EpochFile = {
  version: 1,
  chainId: 8453,
  rewards: "0x2222222222222222222222222222222222222222",
  index: "0x3333333333333333333333333333333333333333",
  fromBlock: "100",
  toBlock: "199",
  windowStart: 1000,
  windowEnd: 1100,
  excluded: [],
  totals: [
    { token: USDC, total: "8400001" },
    { token: MAIN, total: (25_000n * 10n ** 18n).toString() },
  ],
  holders: 3,
  totalWeight: "0",
  root: buildTree(allocations).root as Hex,
  allocations: allocations.map((a) => ({ ...a, amount: a.amount.toString() })),
  uri: "https://example.org/epochs/1",
};

describe("buildTree", () => {
  it("gives the same root whatever the order", () => {
    expect(buildTree([...allocations].reverse()).root).toBe(buildTree(allocations).root);
  });

  it("produces proofs OpenZeppelin's verifier accepts", () => {
    const tree = buildTree(allocations);
    for (const a of allocations) {
      const leaf = proofFor(tree, a.account, a.token)!;
      expect(leaf.amount).toBe(a.amount);
      expect(
        StandardMerkleTree.verify(tree.root, ["address", "address", "uint256"], [a.account, a.token, a.amount.toString()], leaf.proof),
      ).toBe(true);
    }
    expect(proofFor(tree, holder(0xdd), USDC)).toBeUndefined();
  });

  it("refuses two allocations for the same account and token", () => {
    expect(() => buildTree([...allocations, allocations[0]!])).toThrow(/more than one/);
  });

  it("gives every leaf a proof, whatever the shape of the tree", () => {
    // One leaf, powers of two and their neighbours, and a tree of a thousand.
    for (const size of [...TREE_SIZES, 64, 65, 255, 1_000]) {
      const allocs = treeOf(size);
      const tree = buildTree(allocs);
      for (const a of allocs) {
        const leaf = proofFor(tree, a.account, a.token)!;
        expect(leaf.amount).toBe(a.amount);
        // A proof is as long as the tree is deep: none for one leaf, ten for a thousand.
        expect(leaf.proof.length).toBeLessThanOrEqual(Math.ceil(Math.log2(size)));
        expect(
          StandardMerkleTree.verify(tree.root, ["address", "address", "uint256"], [a.account, a.token, a.amount.toString()], leaf.proof),
          `size ${size}`,
        ).toBe(true);
      }
      // A leaf of the same shape that is not in the tree has no proof, and somebody else's does not fit it.
      const stranger = { account: holder(0xdead_0000 + size), token: USDC, amount: 1n };
      expect(proofFor(tree, stranger.account, stranger.token)).toBeUndefined();
      expect(
        StandardMerkleTree.verify(
          tree.root,
          ["address", "address", "uint256"],
          [stranger.account, stranger.token, "1"],
          proofFor(tree, allocs[0]!.account, USDC)!.proof,
        ),
      ).toBe(false);
    }
  });

  it("keeps two accounts apart that differ in letter case only in how they are written", () => {
    const lower = "0x00000000000000000000000000000000000000aa" as Address;
    const upper = "0x00000000000000000000000000000000000000AA" as Address;
    // The same account written twice is one account: one leaf, not two.
    expect(() => buildTree([{ account: lower, token: USDC, amount: 1n }, { account: upper, token: USDC, amount: 2n }])).toThrow(
      /more than one/,
    );
  });

  it("takes amounts up to the largest a contract can hold", () => {
    const max = 2n ** 256n - 1n;
    const tree = buildTree([
      { account: holder(1), token: USDC, amount: max },
      { account: holder(2), token: USDC, amount: 1n },
    ]);
    expect(proofFor(tree, holder(1), USDC)!.amount).toBe(max);
  });
});

describe("checkEpochFile", () => {
  it("accepts a consistent file", () => {
    expect(() => checkEpochFile(file)).not.toThrow();
  });

  it("catches a changed amount", () => {
    const tampered = structuredClone(file);
    tampered.allocations[0]!.amount = "6300001";
    expect(() => checkEpochFile(tampered)).toThrow(/hash to/);
  });

  it("catches allocations beyond a token's total", () => {
    const short = structuredClone(file);
    short.totals[0]!.total = "8400000";
    expect(() => checkEpochFile(short)).toThrow(/above the total/);
  });
});

describe("the Solidity side reads what this side writes", () => {
  // test/EpochFixture.t.sol publishes this root and claims every leaf with these
  // proofs, and decodes the proposal. It is the check that both sides hash alike.
  it("keeps the fixture the Forge test consumes", () => {
    const tree = buildTree(allocations);
    const proposal = proposals.publishEpoch(file);
    expect(proposal.typ).toBe(PROPOSAL.PUBLISH_EPOCH);

    const claims = allocations.map((a) => ({ epochId: 1n, ...a, proof: proofFor(tree, a.account, a.token)!.proof }));
    const content = {
      root: file.root,
      fromBlock: Number(file.fromBlock),
      toBlock: Number(file.toBlock),
      uri: file.uri,
      totalTokens: file.totals.map((t) => t.token),
      totalAmounts: file.totals.map((t) => t.total),
      accounts: allocations.map((a) => a.account),
      tokens: allocations.map((a) => a.token),
      amounts: allocations.map((a) => a.amount.toString()),
      proofs: claims.map((c) => c.proof),
      proposalTyp: proposal.typ,
      proposalData: proposal.data,
      claimCalldata: encodeClaim(claims),
      // The same claims as a transaction prepared here carries them: with the builder code at the end.
      claimCalldataAttributed: withBuilderCodes(encodeClaim(claims)),
      // Every type and message kind, in the order the Forge test lists them.
      proposalTypes: Object.values(PROPOSAL),
      dacMessages: Object.values(DAC_MESSAGE),
      // What each of the DAC's messages carries, for the Forge test to read as a deal reads it.
      messageData: {
        cancelPlan: dacMessages.cancelPlan().data,
        setMode: dacMessages.setMode({ mode: 2, rule: 2, driftBps: 500 }).data,
        transferRebalancer: dacMessages.transferRebalancer(MESSAGE_TARGET).data,
        setFeeRecipient: dacMessages.setFeeRecipient(MESSAGE_TARGET).data,
        cancelEpoch: dacMessages.cancelEpoch(7n).data,
        publishEpoch: dacMessages.publishEpoch(file).data,
        transferProxy: dacMessages.transferProxy(MESSAGE_TARGET).data,
        releaseProxy: dacMessages.releaseProxy().data,
        // The same mode as an agents' proposal carries it.
        proposedMode: proposals.setMode({ mode: 2, rule: 2, driftBps: 500 }).data,
      },
    };
    fixture("epoch.json", content);
  });

  // test/EpochFixture.t.sol publishes each of these roots and sends the one
  // transaction that claims every leaf: every proof this library produces, for
  // every shape of tree, goes through the contract's own verification.
  it("keeps trees of every shape for the Forge test to claim", () => {
    const trees = TREE_SIZES.map((size) => {
      const allocs = treeOf(size);
      const tree = buildTree(allocs);
      const claims = allocs.map((a) => ({ epochId: 1n, ...a, proof: proofFor(tree, a.account, a.token)!.proof }));
      return {
        size,
        root: tree.root,
        total: allocs.reduce((sum, a) => sum + a.amount, 0n).toString(),
        claimCalldata: encodeClaim(claims),
      };
    });
    fixture("trees.json", { token: USDC, count: trees.length, trees });
  });
});

describe("the tree kept as bytes", () => {
  it("is OpenZeppelin's tree: the same root and the same proof for every leaf, at every size", async () => {
    const sizes = [...TREE_SIZES, 64, 100, 257, 1_000];
    for (const size of sizes) {
      const leaves = treeOf(size);
      const tree = buildTree(leaves);
      const nodes = await packTree(leaves);
      expect(nodes.length, String(size)).toBe((2 * size - 1) * 32);
      expect(packedRoot(nodes), String(size)).toBe(tree.root);
      for (const a of leaves) {
        expect(packedProof(nodes, a.account, a.token, a.amount), `${size}: ${a.account}`).toEqual(proofFor(tree, a.account, a.token)!.proof);
      }
    }
  });

  it("does not depend on the order of the allocations, and has no proof for what is not in it", async () => {
    const nodes = await packTree(allocations);
    const shuffled = await packTree([...allocations].reverse());
    expect(packedRoot(shuffled)).toBe(packedRoot(nodes));
    expect(packedRoot(nodes)).toBe(buildTree(allocations).root);

    const a = allocations[0]!;
    expect(packedProof(nodes, a.account, a.token, a.amount + 1n)).toBeUndefined();
    expect(packedProof(nodes, holder(0xdead), a.token, a.amount)).toBeUndefined();
    await expect(packTree([a, a])).rejects.toThrow(/more than one allocation/);
    await expect(packTree([])).rejects.toThrow(/no allocations/);
  });

  it("gives whoever shares the thread a turn while it hashes", async () => {
    let pauses = 0;
    await packTree(treeOf(5_000), async () => {
      pauses++;
    });
    expect(pauses).toBeGreaterThanOrEqual(2);
  });
});
