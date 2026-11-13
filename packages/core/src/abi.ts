import { parseAbi } from "viem";

/** IndexHolderRewards (src/rewards/IndexHolderRewards.sol). */
export const rewardsAbi = parseAbi([
  "struct Epoch { bytes32 root; uint64 fromBlock; uint64 toBlock; uint64 claimableAt; bool cancelled; address[] tokens; }",
  "struct Claim { uint256 epochId; address account; address token; uint256 amount; bytes32[] proof; }",
  "function index() view returns (address)",
  "function deal() view returns (address)",
  "function claimDelay() view returns (uint64)",
  "function epochCount() view returns (uint256)",
  "function nextFromBlock() view returns (uint64)",
  "function budget(address token) view returns (uint256)",
  "function reserved(address token) view returns (uint256)",
  "function epochTotal(uint256 epochId, address token) view returns (uint256)",
  "function epochClaimed(uint256 epochId, address token) view returns (uint256)",
  "function claimed(uint256 epochId, address account, address token) view returns (bool)",
  "function epoch(uint256 epochId) view returns (Epoch)",
  "function claim(Claim[] claims)",
  "event EpochPublished(uint256 indexed epochId, bytes32 indexed root, uint64 fromBlock, uint64 toBlock, uint64 claimableAt, address[] tokens, uint256[] totals, string uri)",
  "event EpochCancelled(uint256 indexed epochId)",
  "event Claimed(uint256 indexed epochId, address indexed account, address indexed token, uint256 amount)",
]);

/** BnkrIndexDealBase plus the kernel's Deal entry points. */
export const dealAbi = parseAbi([
  "struct ProposalParams { bytes4 typ; address target; bytes32 i; bytes data; }",
  "function status() view returns (uint8)",
  "function vault() view returns (address)",
  "function rewards() view returns (address)",
  "function handoverFrom() view returns (address)",
  "function holderFeeShareBps() view returns (uint16)",
  "function investToleranceBps() view returns (uint16)",
  "function investedShares() view returns (uint256)",
  "function pendingInvestment() view returns (uint256)",
  "function pendingPool() view returns (uint256)",
  "function seedShares() view returns (uint256)",
  "function seedUnlockAt() view returns (uint64)",
  "function getCell() view returns (address)",
  "function getProposal(uint256 proposalId) view returns (address)",
  "function createStakedAgentProposal(ProposalParams params) returns (uint256 proposalId)",
  "function executeStakedAgentProposal(uint256 proposalId)",
  "function claimFees()",
  "function distributeRewardPool(uint256 evaluatorId)",
  "function invest()",
  "function reclaim()",
  "function claimSeed()",
  "event DealManagementProposalCreated(address indexed cell, address indexed prop, uint256 id, bytes4 indexed typ, address target, bytes32 data1, bytes data2)",
]);

/** A kernel proposal (staked-agent or DAC level). */
export const proposalAbi = parseAbi([
  "function vote(bool support)",
  "function yesVotes() view returns (uint256)",
  "function noVotes() view returns (uint256)",
  "function quorum() view returns (uint256)",
  "function endTime() view returns (uint256)",
  "function isExecuted() view returns (bool)",
  "function typ() view returns (bytes4)",
]);

/** Bankr's index contracts: only what the tooling reads. */
export const rebalancerAbi = parseAbi([
  "struct ModeConfig { uint8 mode; uint8 rule; uint16 driftBps; }",
  "struct ModeView { ModeConfig current; ModeConfig pending; uint64 pendingEffectiveAt; uint64 since; }",
  "function rebalancerOf(address vault) view returns (address)",
  "function pendingRebalancerOf(address vault) view returns (address)",
  "function modeOf(address vault) view returns (ModeView)",
  "function nextProposalAt(address vault) view returns (uint64)",
]);

export const feeSplitterAbi = parseAbi([
  "function creatorRecipientOf(address vault) view returns (address)",
  "function creatorShareBpsOf(address vault) view returns (uint16)",
  "function claimable(address account, address token) view returns (uint256)",
]);

export const hookAbi = parseAbi(["function feeBpsOf(address vault) view returns (uint16)"]);

export const lensAbi = parseAbi([
  "function navUsdE18(address vault) view returns (uint256 nav, uint256 circulating, uint256 navPerShareE18, bool complete)",
]);

export const vaultAbi = parseAbi([
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function components() view returns (address[])",
  "function targetWeightBps(address token) view returns (uint16)",
  "function createdAt() view returns (uint64)",
  "function circulatingSupply() view returns (uint256)",
  "event Transfer(address indexed from, address indexed to, uint256 value)",
]);
