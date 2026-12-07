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
  "function feeFrom() view returns (address)",
  "function noteFeeRecipient() returns (address recipient)",
  "function takeBack()",
  "function recovering() view returns (bool)",
  "function holderFeeShareBps() view returns (uint16)",
  "function investToleranceBps() view returns (uint16)",
  // A manager deal's terms for the index it takes over; an index deal that creates its index has none.
  "function requireFeeRecipient() view returns (bool)",
  "function expectedFeeBps() view returns (uint16)",
  "function expectedCreatorShareBps() view returns (uint16)",
  "function investedShares() view returns (uint256)",
  "function pendingInvestment() view returns (uint256)",
  "function pendingPool() view returns (uint256)",
  "function seedShares() view returns (uint256)",
  "function seedUnlockAt() view returns (uint64)",
  "function dac() view returns (address)",
  "function dealId() view returns (uint256)",
  "function executionDelay() view returns (uint64)",
  "function rolesLocked() view returns (bool)",
  "error ExecutionDelayNotPassed(uint256 executableAt)",
  "error ExecutionWindowTooShort()",
  "error InvalidExecutionDelay()",
  "error Vetoed()",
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
  "event FeesClaimed(address indexed token, uint256 amount, uint256 toHolders, uint256 toTreasury)",
  "event FeesNotClaimed(address indexed token)",
]);

/** A kernel proposal (staked-agent or DAC level). */
export const proposalAbi = parseAbi([
  "function vote(bool support)",
  "function yesVotes() view returns (uint256)",
  "function noVotes() view returns (uint256)",
  "function quorum() view returns (uint256)",
  "function endTime() view returns (uint256)",
  "function isExecuted() view returns (bool)",
  "function resolutionTime() view returns (uint256)",
  "function typ() view returns (bytes4)",
  "function data() view returns (bytes)",
]);

/** Bankr's index contracts: only what the tooling reads. */
export const rebalancerAbi = parseAbi([
  "struct ModeConfig { uint8 mode; uint8 rule; uint16 driftBps; }",
  "struct ModeView { ModeConfig current; ModeConfig pending; uint64 pendingEffectiveAt; uint64 since; }",
  "function rebalancerOf(address vault) view returns (address)",
  "function pendingRebalancerOf(address vault) view returns (address)",
  "function modeOf(address vault) view returns (ModeView)",
  "function nextProposalAt(address vault) view returns (uint64)",
  "struct Target { address token; uint16 weightBps; }",
  "struct PlanView { uint64 id; uint8 status; bool isAuto; uint64 proposedAt; uint64 startAt; uint64 expiresAt; bool usesSigned; uint16 lossBudgetBps; uint16 soldCapBps; uint128 navPerShareStartE18; uint128 lossPerShareE18; uint128 lossReservedPerShareE18; uint128 soldPerShareE18; uint128 signedSoldPerShareE18; uint128 bucketPerShareE18; uint64 bucketUpdatedAt; uint64 frozenAt; uint8 freezeReason; uint64 signerEpochAtStart; uint64 trancheCount; Target[] targets; }",
  "function planOf(address vault) view returns (PlanView)",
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

/** BnkrTokenDeal (src/deals/BnkrTokenDeal.sol): what differs from an index deal. */
export const tokenDealAbi = parseAbi([
  "function status() view returns (uint8)",
  "function token() view returns (address)",
  "function proxy() view returns (address)",
  "function index() view returns (address)",
  "function quote() view returns (address)",
  "function feeShare() view returns (uint256)",
  "function vestingRecipient() view returns (address)",
  "function vestingLocked() view returns (uint256)",
  "function mainTokenWrapsToken() view returns (bool)",
  "function wrappedToken() view returns (address)",
  "function dac() view returns (address)",
  "function rewards() view returns (address)",
  "function holderFeeShareBps() view returns (uint16)",
  "function pendingPool() view returns (uint256)",
  "function handoverFrom() view returns (address)",
  "function executionDelay() view returns (uint64)",
  "function rolesLocked() view returns (bool)",
  "error ExecutionDelayNotPassed(uint256 executableAt)",
  "error ExecutionWindowTooShort()",
  "error InvalidExecutionDelay()",
  "error Vetoed()",
  "function claim()",
  "function claimFees()",
  "function claimToken()",
  "function reclaim()",
  "event FeesClaimed(address indexed token, uint256 amount, uint256 toHolders, uint256 toTreasury)",
  "event VestedClaimed(uint256 amount)",
  "event VestedPullFailed(address indexed vestingRecipient)",
]);

/** BnkrFeeProxy (src/token/BnkrFeeProxy.sol). */
export const feeProxyAbi = parseAbi([
  "function owner() view returns (address)",
  "function allowedDac() view returns (address)",
  "function attached() view returns (bool)",
  "function previousOwner() view returns (address)",
  "function MODULE() view returns (address)",
  "function vestedForwarded(address token) view returns (uint256)",
  "function vestingCover(address token, address recipient) view returns (uint256 locked, uint256 allowance, uint256 pullable)",
  "struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }",
  "function launchOf(address token) view returns (uint8 kind, bytes32 poolId, PoolKey key)",
  "function feeShareOf(address token) view returns (uint256)",
  "function vestingOf(address token, address holder) view returns (uint256 total, uint256 released, uint256 available)",
  "function LAUNCHES() view returns (address)",
  "function LEDGER() view returns (address)",
  "function allow(address dac)",
  "function transferOwnership(address to)",
  "function collect(address token) returns (address quote, uint256 quoteFees, uint256 tokenFees, uint256 vested)",
  "function collectFees(address token) returns (address quote, uint256 quoteFees)",
  "function collectToken(address token) returns (uint256 tokenFees, uint256 vested)",
  "function pullVested(address token, address recipient) returns (uint256 amount)",
  "event Collected(address indexed token, address indexed quote, uint256 quoteFees, uint256 tokenFees, uint256 vested)",
  "event FeesCollected(address indexed token, address indexed quote, uint256 quoteFees)",
  "event TokenCollected(address indexed token, uint256 tokenFees, uint256 vested)",
  "event FeesNotCollected(address indexed token)",
  "event VestedPulled(address indexed token, address indexed recipient, uint256 amount)",
]);

/** BnkrIndexModuleFactory: the part that makes fee proxies. */
export const moduleAbi = parseAbi([
  "function createFeeProxy() returns (address proxy)",
  "function isFeeProxy(address proxy) view returns (bool)",
  "function feeProxyCount(address creator) view returns (uint256)",
  "function dealGovernanceFactory() view returns (address)",
  "function moduleId() view returns (bytes32)",
  "event FeeProxyCreated(address indexed proxy, address indexed creator)",
]);

/** Doppler's pool initializer, where a Bankr token's creator fee share lives. */
export const dopplerFeesAbi = parseAbi([
  "struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }",
  "function getState(address asset) view returns (address numeraire, uint256 totalTokensOnBondingCurve, address dopplerHook, bytes graduationDopplerHookCalldata, uint8 status, PoolKey poolKey, int24 farTick)",
  "function getShares(bytes32 poolId, address beneficiary) view returns (uint256)",
  "function updateBeneficiary(bytes32 poolId, address newBeneficiary)",
  "function collectFees(bytes32 poolId) returns (uint128 fees0, uint128 fees1)",
]);

/** Bankr's own launch factory (Launch v4, the Launch SDK's `bankr_v4`): which pool and escrow a token has. */
export const bankrLaunchFactoryAbi = parseAbi([
  "struct PoolKey { address currency0; address currency1; uint24 fee; int24 tickSpacing; address hooks; }",
  "function poolOf(address token) view returns (bytes32 poolId, PoolKey key)",
  "function vestingEscrowOf(address token) view returns (address)",
  "function launcherOf(address token) view returns (address)",
  "function isSuite(address account) view returns (bool)",
  "function settings() view returns (address)",
]);

/** Bankr's launch settings (Launch v4): the currencies Bankr itself lists as quotes. A launchpad may allow others. */
export const bankrLaunchSettingsAbi = parseAbi(["function quoteList() view returns (address[])"]);

/** Bankr's fee ledger (Launch v4): fee rights per pool, in buckets. Its payout names are Doppler's. */
export const bankrLedgerAbi = parseAbi([
  "function getShares(bytes32 bucketId, address beneficiary) view returns (uint256)",
  "function claimable(bytes32 bucketId, address beneficiary) view returns (uint256, uint256)",
  "function updateBeneficiary(bytes32 bucketId, address newBeneficiary)",
  "function claimRestricted(address account) view returns (bool)",
  "function ctoEligible(bytes32 bucketId) view returns (bool)",
]);

/** The escrow that holds a Launch v4 token's vested allocations. */
export const bankrEscrowAbi = parseAbi([
  "function vestingStart() view returns (uint256)",
  "function getScheduleIdsOf(address beneficiary) view returns (uint256[])",
  "function scheduleOf(uint256 scheduleId) view returns (address beneficiary, uint256 total, uint256 released, uint64 cliff, uint64 duration, bool push)",
  "function computeAvailableVestedAmount(address beneficiary) view returns (uint256)",
  "function release(uint256 amount)",
]);

/** A token launched through Doppler: its built-in vesting. */
export const dopplerTokenAbi = parseAbi([
  "function vestingStart() view returns (uint256)",
  "function vestingSchedules(uint256 scheduleId) view returns (uint64 cliff, uint64 duration)",
  "function vestingOf(address beneficiary, uint256 scheduleId) view returns (uint256 totalAmount, uint256 releasedAmount)",
  "function computeAvailableVestedAmount(address beneficiary) view returns (uint256)",
]);

/** The kernel's DACCell: only what the tooling reads. */
export const dacAbi = parseAbi([
  "function getAssetController() view returns (address)",
  "function getMainToken() view returns (address)",
  "function getDealManager() view returns (address)",
  "function getGovernanceSchema() view returns (address)",
  "struct VotingConfig { uint256 quorumPercent; uint256 blockingPercent; uint256 highQuorumPercent; uint256 duration; uint256 qualification; uint256 executionValidityDuration; }",
  "function getVotingConfig() view returns (VotingConfig config)",
]);

/**
 * A DAC's governance schema: how its votes are timed. The schema of a DAC
 * with its own token answers too, with nothing for the phases only a DAC on
 * an existing token has (the oracle's deadline, the warm-up, the fallback vote).
 */
export const hybridSchemaAbi = parseAbi([
  "struct GovernanceStrategyConfig { uint256 quorumPercent; uint256 highQuorumPercent; uint256 blockingPercent; uint256 duration; uint256 qualification; uint256 executionValidityDuration; uint256 oraclePublishDeadline; uint256 fallbackWarmupDuration; uint256 fallbackDuration; bool blockingOnAllProposals; bool blockingOnHighQuorum; bool oraclePrimaryEnabled; uint256 voteRetentionPercent; uint256 voteLockDuration; }",
  "function getStrategyConfig() view returns (GovernanceStrategyConfig config)",
]);

/** The module's two index evaluators (src/evaluators): what they are set to and what they read now. */
export const indexEvaluatorAbi = parseAbi([
  "struct Holding { address token; uint256 amount; }",
  "function vault() view returns (address)",
  "function cell() view returns (address)",
  "function hurdle() view returns (uint256)",
  "function target() view returns (uint256)",
  "function rewardShare() view returns (uint256)",
  "function closeAfter() view returns (uint64)",
  "function closesAt() view returns (uint256)",
  "function curve() view returns (int256[])",
  "function startedAt() view returns (uint64)",
  "function unlocked() view returns (uint256)",
  "function level() view returns (bool measured, uint256 value)",
  "function unlockedAt(uint256 value) view returns (uint256)",
  "function start()",
  "function startPrice() view returns (uint256)",
  "function basket() view returns (Holding[])",
  "function basketShares() view returns (uint256)",
  "error CannotStartNow()",
  "error IndexUnsettled()",
  "error InvalidConfig()",
]);

/** The kernel's DealManager and DealCell: what it takes to check that a deal is listed in a DAC. */
/** A DAC's deal manager (the kernel's): which deals are the DAC's, and which module's factory made each. */
export const dealManagerAbi = parseAbi([
  "function deals(uint256 id) view returns (address cell)",
  "function dealState(address cell) view returns (uint256 id, address deal, address module, bool active, bool liquidated, uint256 rewardsLimit, uint256 rewardsUnlocked, uint256 rewardsPaid, bytes initParams)",
]);
export const dealCellAbi = parseAbi(["function deal() view returns (address)"]);

/** What a liquidity pool of the Uniswap V2 and V3 kind, and their forks, says of itself. */
export const poolAbi = parseAbi(["function token0() view returns (address)", "function token1() view returns (address)"]);

/** The kernel's asset controller (a DAC's treasury): which addresses are the DAC's own. */
export const assetControllerAbi = parseAbi(["function isControlledAddress(address addr) view returns (bool)"]);

/** The kernel's Deal and DealCell: who has stake in a deal. */
export const dealCellOfAbi = parseAbi(["function getCell() view returns (address)"]);
export const dealStakeAbi = parseAbi(["function stakeToken() view returns (address)"]);

/** The kernel's deal-level proposal: which deal it belongs to, and what it would do. */
export const dealProposalAbi = parseAbi([
  "function deal() view returns (address)",
  "function typ() view returns (bytes4)",
  "function target() view returns (address)",
  "function i() view returns (bytes32)",
  "function data() view returns (bytes)",
  "function vote(bool support)",
]);

/** The module's time unlock (src/evaluators/TimeUnlockEvaluator.sol): its schedule, and where it stands. */
export const timeUnlockAbi = parseAbi([
  "struct UnlockPoint { uint64 elapsed; uint256 share; }",
  "function schedule() view returns (UnlockPoint[])",
  "function linear() view returns (bool)",
  "function cliff() view returns (uint64)",
  "function duration() view returns (uint64)",
  "function closeAfter() view returns (uint64)",
  "function rewardShare() view returns (uint256)",
  "function start() view returns (uint64)",
  "function closesAt() view returns (uint256)",
  "function vested() view returns (uint256)",
  "function unlocked() view returns (uint256)",
]);
