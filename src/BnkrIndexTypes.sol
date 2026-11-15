// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*//////////////////////////////////////////////////////////////
                              DEAL KINDS
//////////////////////////////////////////////////////////////*/

interface IBnkrIndexDeals {
    function createBnkrIndexDeal() external pure returns (bytes4);
    function createBnkrIndexManagerDeal() external pure returns (bytes4);
    function createBnkrTokenDeal() external pure returns (bytes4);
}

library BnkrDealType {
    /// Creates a new Bankr index at deal creation, paid by a sponsor.
    bytes4 internal constant BNKR_INDEX = IBnkrIndexDeals.createBnkrIndexDeal.selector;
    /// Takes over an index that already exists, once its owner hands the roles over.
    bytes4 internal constant BNKR_INDEX_MANAGER = IBnkrIndexDeals.createBnkrIndexManagerDeal.selector;
    /// Takes over the creator income of a Bankr token: its trading fees and its vested allocation.
    bytes4 internal constant BNKR_TOKEN = IBnkrIndexDeals.createBnkrTokenDeal.selector;
}

/*//////////////////////////////////////////////////////////////
                           EVALUATOR KINDS
//////////////////////////////////////////////////////////////*/

interface IBnkrIndexEvaluators {
    function createTimeUnlockEvaluator() external pure returns (bytes4);
}

library BnkrEvaluatorType {
    /// Unlocks rewards with time alone. `evaluatorConfig` = abi.encode(TimeUnlockConfig).
    bytes4 internal constant TIME_UNLOCK = IBnkrIndexEvaluators.createTimeUnlockEvaluator.selector;
}

/*//////////////////////////////////////////////////////////////
                    STAKED-AGENT PROPOSAL TYPES
//////////////////////////////////////////////////////////////*/

interface IBnkrIndexProposals {
    function proposeRebalance() external pure returns (bytes4);
    function cancelPlan() external pure returns (bytes4);
    function setMode() external pure returns (bytes4);
    function setFeeRecipient() external pure returns (bytes4);
    function transferRebalancer() external pure returns (bytes4);
    function setHolderFeeShare() external pure returns (bytes4);
    function publishEpoch() external pure returns (bytes4);
    function cancelEpoch() external pure returns (bytes4);
    function fundRewards() external pure returns (bytes4);
    function invest() external pure returns (bytes4);
    function transferProxy() external pure returns (bytes4);
}

/// Every type is a typed action: the deal builds the Bankr call itself from the
/// fields below and never forwards calldata.
///
/// "DAC can challenge" means the type is open to the kernel's CAST_VETO_DEAL on
/// a deal created with `vetoEnabled`. The kernel sets no waiting time: the veto
/// holds a proposal only if it is cast before the agents execute it, and staked
/// agents who reach the quorum can execute as soon as they have voted. A DAC
/// that needs more than that should rely on what a deal's agents stake, or on
/// its own DEAL_MESSAGE kinds below.
library BnkrProposalType {
    // data = abi.encode(Target[] targets)                      Default quorum, DAC can challenge
    bytes4 internal constant PROPOSE_REBALANCE = IBnkrIndexProposals.proposeRebalance.selector;
    // no fields                                                Default quorum, never challengeable (fast safety path)
    bytes4 internal constant CANCEL_PLAN = IBnkrIndexProposals.cancelPlan.selector;
    // data = abi.encode(ModeConfig mode)                       High quorum
    bytes4 internal constant SET_MODE = IBnkrIndexProposals.setMode.selector;
    // target = new recipient                                   High quorum, DAC can challenge
    bytes4 internal constant SET_FEE_RECIPIENT = IBnkrIndexProposals.setFeeRecipient.selector;
    // target = new rebalancer (zero withdraws a pending offer) High quorum, DAC can challenge
    bytes4 internal constant TRANSFER_REBALANCER = IBnkrIndexProposals.transferRebalancer.selector;
    // i = share of claimed fees streamed to holders, in bps    High quorum, DAC can challenge
    bytes4 internal constant SET_HOLDER_FEE_SHARE = IBnkrIndexProposals.setHolderFeeShare.selector;
    // data = abi.encode(bytes32 root, uint64 fromBlock, uint64 toBlock, address[] tokens, uint256[] totals, string uri)
    //                                                          Default quorum, DAC can challenge
    bytes4 internal constant PUBLISH_EPOCH = IBnkrIndexProposals.publishEpoch.selector;
    // i = epoch id, still inside its challenge window          Default quorum, never challengeable (fast safety path)
    bytes4 internal constant CANCEL_EPOCH = IBnkrIndexProposals.cancelEpoch.selector;
    // target = token, i = amount of the deal's idle balance to add to the holders' budget
    //                                                          Default quorum, DAC can challenge
    bytes4 internal constant FUND_REWARDS = IBnkrIndexProposals.fundRewards.selector;
    // i = amount of idle USDC to put into the index            Default quorum, DAC can challenge
    bytes4 internal constant INVEST = IBnkrIndexProposals.invest.selector;
    // target = new owner of the token's fee proxy              High quorum, DAC can challenge (token deals)
    bytes4 internal constant TRANSFER_PROXY = IBnkrIndexProposals.transferProxy.selector;
}

/*//////////////////////////////////////////////////////////////
                       DAC-LEVEL DEAL MESSAGES
//////////////////////////////////////////////////////////////*/

interface IBnkrIndexMessages {
    function dacCancelPlan() external pure returns (bytes4);
    function dacSetMode() external pure returns (bytes4);
    function dacTransferRebalancer() external pure returns (bytes4);
    function dacSetFeeRecipient() external pure returns (bytes4);
    function dacCancelEpoch() external pure returns (bytes4);
    function dacTransferProxy() external pure returns (bytes4);
    function dacPublishEpoch() external pure returns (bytes4);
}

/// Commands the DAC itself can send through the kernel's DEAL_MESSAGE proposal
/// (`abi.encode(dealId, kind, data)`). They are the main-token holders' direct
/// lever over the index: stop a plan the agents started, or move the roles out,
/// without going through the deal's staked agents.
library BnkrDealMessage {
    // no data
    bytes4 internal constant CANCEL_PLAN = IBnkrIndexMessages.dacCancelPlan.selector;
    // data = abi.encode(ModeConfig mode)
    bytes4 internal constant SET_MODE = IBnkrIndexMessages.dacSetMode.selector;
    // data = abi.encode(address newRebalancer)
    bytes4 internal constant TRANSFER_REBALANCER = IBnkrIndexMessages.dacTransferRebalancer.selector;
    // data = abi.encode(address newRecipient)
    bytes4 internal constant SET_FEE_RECIPIENT = IBnkrIndexMessages.dacSetFeeRecipient.selector;
    // data = abi.encode(uint256 epochId): withdraw a holder-rewards epoch during its challenge window
    bytes4 internal constant CANCEL_EPOCH = IBnkrIndexMessages.dacCancelEpoch.selector;
    // data = abi.encode(address newOwner): hand a token deal's fee proxy to another address.
    // The one message a deal takes before it is active, so a proxy never stays in a deal nobody approved.
    bytes4 internal constant TRANSFER_PROXY = IBnkrIndexMessages.dacTransferProxy.selector;
    // data = the same as a PUBLISH_EPOCH proposal's: publish a holder-rewards epoch without the
    // deal's staked agents, who may all have left once the kernel closed the deal
    bytes4 internal constant PUBLISH_EPOCH = IBnkrIndexMessages.dacPublishEpoch.selector;
}

/*//////////////////////////////////////////////////////////////
                              CONFIG
//////////////////////////////////////////////////////////////*/

/// Bankr and Uniswap contracts a deal implementation is bound to.
struct BankrAddresses {
    address factory;
    address rebalancer;
    address feeSplitter;
    address hook;
    address lens;
    address router; // Uniswap Universal Router
    address permit2;
    address usdc;
    address weth;
    address rewardsFactory; // IndexHolderRewardsFactory
    address dopplerFees; // Doppler's pool initializer: holds the creator fee shares of Bankr tokens
}

/// Shared by the two index deal kinds.
struct RewardsConfig {
    uint16 holderFeeShareBps; // share of claimed index fees added to the holders' budget (0..5000)
    uint16 investToleranceBps; // most a buy may fall short of NAV, index fee included (0..1000)
    uint64 claimDelay; // challenge window of a holder-rewards epoch, in seconds (0..30 days)
}

/// `evaluatorConfig` of a TIME_UNLOCK evaluator.
struct TimeUnlockConfig {
    uint64 start; // unix time the clock starts; 0 = when the deal is created. A past time counts as already elapsed.
    uint64 cliff; // seconds after start before anything unlocks
    uint64 duration; // seconds after start by which everything is unlocked; cliff == duration unlocks all at once
    uint256 rewardShare; // share of the deal's rewards this evaluator unlocks in total (1e18 = all)
    // Close the deal once everything is unlocked. The kernel closes a deal by itself
    // when all of its rewards are converted, so this matters for a share below 1e18.
    bool closeWhenDone;
}

/// `DealParams.dealConfig` of a BNKR_INDEX_MANAGER deal. The deal activates only
/// if the live index matches these terms.
struct AttachConfig {
    address vault; // may be a predicted address of an index not created yet
    // Hands the roles over, and gets them back if the deal never activates. For an
    // index that exists it must be the index's rebalancer when the deal is created.
    address currentRebalancer;
    bool requireFeeRecipient; // the deal must already be the fee recipient at activation
    uint16 expectedFeeBps; // IndexHook.feeBpsOf(vault)
    uint16 expectedCreatorShareBps; // FeeSplitter.creatorShareBpsOf(vault)
    address[] expectedComponents; // empty = not checked; order does not matter
    RewardsConfig rewards;
}

/// `DealParams.dealConfig` of a BNKR_INDEX deal. The index is created inside
/// `createDealProposal`, so its ticker is taken the moment it becomes public.
struct CreateConfig {
    string name;
    string symbol;
    address[] components;
    uint16[] weightsBps;
    uint16 feeBps; // fixed for the index's life
    uint16 holderShareBps; // Bankr's own holder share, also fixed for life
    uint256 deadMintAmount; // USDC; buys the one burned share and so sets the starting share price
    uint256 creatorBuyAmount; // USDC; the seed buy
    uint256 creatorBuyMinShares;
    bytes32 salt;
    address sponsor; // pays deadMintAmount + creatorBuyAmount and owns the seed shares
    RewardsConfig rewards;
}

/// `DealParams.dealConfig` of a BNKR_TOKEN deal. The deal activates only if, at
/// approval, the proxy holds what these terms promise.
struct TokenDealConfig {
    address token; // a token launched through Bankr (Doppler)
    address proxy; // BnkrFeeProxy created through this module; its owner must have allowed this DAC
    address index; // the Bankr index the token's pool must be quoted in
    uint256 feeShare; // least share of the pool fee the proxy must hold (1e18 = all; a Bankr creator has 0.95e18)
    // Zero: the proxy itself is the launch's vesting recipient. Otherwise the
    // account that was, and that lets the proxy move its vested tokens by allowance.
    address vestingRecipient;
    // Least amount of the token that must not have vested yet for that recipient when
    // the deal activates. Vesting runs with time, so name what will be left by then.
    uint256 vestingLocked;
    uint16 holderFeeShareBps; // share of the trading fees added to the token holders' budget (0..5000)
    uint64 claimDelay; // challenge window of a holder-rewards epoch, in seconds (0..30 days)
}
