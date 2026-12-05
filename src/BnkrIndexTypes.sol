// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*//////////////////////////////////////////////////////////////
                              DEAL KINDS
//////////////////////////////////////////////////////////////*/

interface IBnkrIndexDeals {
    function createBnkrIndexDeal() external pure returns (bytes4);
    function createBnkrIndexManagerDeal() external pure returns (bytes4);
    function createBnkrTokenDeal() external pure returns (bytes4);
    function createBnkrTokenV4Deal() external pure returns (bytes4);
}

library BnkrDealType {
    /// Creates a new Bankr index at deal creation, paid by a sponsor.
    bytes4 internal constant BNKR_INDEX = IBnkrIndexDeals.createBnkrIndexDeal.selector;
    /// Takes over an index that already exists, once its owner hands the roles over.
    bytes4 internal constant BNKR_INDEX_MANAGER = IBnkrIndexDeals.createBnkrIndexManagerDeal.selector;
    /// Takes over the creator income of a Bankr token launched through Doppler: its trading
    /// fees and its vested allocation.
    bytes4 internal constant BNKR_TOKEN = IBnkrIndexDeals.createBnkrTokenDeal.selector;
    /// The same for a token launched through Bankr's own contracts (Launch v4, the Launch SDK).
    bytes4 internal constant BNKR_TOKEN_V4 = IBnkrIndexDeals.createBnkrTokenV4Deal.selector;
}

/*//////////////////////////////////////////////////////////////
                           EVALUATOR KINDS
//////////////////////////////////////////////////////////////*/

interface IBnkrIndexEvaluators {
    function createTimeUnlockEvaluator() external pure returns (bytes4);
    function createIndexPriceEvaluator() external pure returns (bytes4);
    function createIndexBasketEvaluator() external pure returns (bytes4);
}

library BnkrEvaluatorType {
    /// Unlocks rewards with time alone. `evaluatorConfig` = abi.encode(TimeUnlockConfig).
    bytes4 internal constant TIME_UNLOCK = IBnkrIndexEvaluators.createTimeUnlockEvaluator.selector;
    /// Unlocks rewards as the index's price rises above where it stood when the DAC
    /// approved the deal. For the two index deal kinds. `evaluatorConfig` =
    /// abi.encode(IndexPerformanceConfig).
    bytes4 internal constant INDEX_PRICE = IBnkrIndexEvaluators.createIndexPriceEvaluator.selector;
    /// Unlocks rewards as the index does better than the basket it held when the DAC
    /// approved the deal would have done, left alone. Same deals, same config.
    bytes4 internal constant INDEX_BASKET = IBnkrIndexEvaluators.createIndexBasketEvaluator.selector;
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
/// Three types hand something to somebody else for good: SET_FEE_RECIPIENT,
/// TRANSFER_REBALANCER and TRANSFER_PROXY. Passed, they wait the deal's
/// `executionDelay` before they can be executed, and in a deal created with
/// `lockRoles` they do not exist. Every other type is day-to-day management
/// that a later proposal, or the DAC, can undo: it is executable as soon as it
/// has passed, as the kernel has it.
///
/// "DAC can challenge" means the type is open to the kernel's CAST_VETO_DEAL on
/// a deal created with `vetoEnabled`. For the three types above the delay is
/// the time the DAC has to cast it.
library BnkrProposalType {
    // data = abi.encode(Target[] targets)                      Default quorum, DAC can challenge
    bytes4 internal constant PROPOSE_REBALANCE = IBnkrIndexProposals.proposeRebalance.selector;
    // no fields                                                Default quorum, never challengeable (fast safety path)
    bytes4 internal constant CANCEL_PLAN = IBnkrIndexProposals.cancelPlan.selector;
    // data = abi.encode(ModeConfig mode)                       High quorum, DAC can challenge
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
    function dacReleaseProxy() external pure returns (bytes4);
}

/// Commands the DAC itself can send through the kernel's DEAL_MESSAGE proposal
/// (`abi.encode(dealId, kind, data)`). They are the main-token holders' direct
/// lever over the index: stop a plan the agents started, or move the roles out,
/// without going through the deal's staked agents. A deal takes them while it
/// is active; one that has ended still takes the two about reward epochs. A
/// deal created with `lockRoles` takes none that moves a role out.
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
    // data = abi.encode(address newOwner): hand a token deal's fee proxy to another address
    bytes4 internal constant TRANSFER_PROXY = IBnkrIndexMessages.dacTransferProxy.selector;
    // data = the same as a PUBLISH_EPOCH proposal's: publish a holder-rewards epoch without the
    // deal's staked agents, who may all have left once the kernel closed the deal
    bytes4 internal constant PUBLISH_EPOCH = IBnkrIndexMessages.dacPublishEpoch.selector;
    // no data: for a token deal with locked roles that the kernel has closed. Sends its fee proxy
    // back where it came from without the last claim `reclaim` makes first, for the case where
    // that claim cannot be made; what the proxy still holds then goes with it
    bytes4 internal constant RELEASE_PROXY = IBnkrIndexMessages.dacReleaseProxy.selector;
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
    address dopplerFees; // Doppler's pool initializer: holds the creator fee shares of Bankr's Doppler tokens
    address bankrLaunchFactory; // Bankr's own launch factory (Launch v4): every Bankr launch since November 2026
}

/// How a deal's staked agents are held in check. Every deal of the module has these terms.
struct GovernanceTerms {
    // Seconds a proposal that hands a role, or the fee proxy, to somebody else waits,
    // after the vote that passed it, before it can be executed: the time the DAC has
    // to veto what cannot be undone. Never zero, and at most half of the deal's
    // execution window (`VotingConfig.executionValidityDuration`), so that a proposal
    // which has waited can still be executed. Nothing else the agents pass waits.
    // Ignored with `lockRoles`: such a deal has no proposal of that kind.
    uint64 executionDelay;
    // The deal never hands its roles, or its fee proxy, to anybody: neither its agents
    // nor the DAC can move them. They go back where they came from once the kernel has
    // closed the deal. Bankr's role transfers cannot be undone; this rules them out.
    bool lockRoles;
}

/// Shared by the two index deal kinds.
struct RewardsConfig {
    uint16 holderFeeShareBps; // share of claimed index fees added to the holders' budget (0..5000)
    uint16 investToleranceBps; // most a buy may fall short of NAV, index fee included (0..1000)
    uint64 claimDelay; // challenge window of a holder-rewards epoch, in seconds (0..30 days)
}

/// One point of a TIME_UNLOCK schedule.
struct UnlockPoint {
    uint64 elapsed; // seconds since the clock started
    uint256 share; // share of the deal's rewards unlocked by then, in total (1e18 = all)
}

/// `evaluatorConfig` of a TIME_UNLOCK evaluator.
struct TimeUnlockConfig {
    // Unix time the clock starts; 0 = at once. Never before the DAC approves the
    // deal, whatever is set here: the time a deal is voted on earns nothing.
    uint64 start;
    uint64 cliff; // seconds after the start before anything unlocks, whatever the schedule says
    // When how much is unlocked. Times grow from point to point and shares never
    // fall. One point, (duration, 1e18) with `linear`, is the plain schedule:
    // everything, evenly, over that long. Several points without `linear` are
    // milestones: a quarter after 90 days, half after 180, and so on. No point at
    // all makes an evaluator that unlocks nothing and only closes the deal.
    UnlockPoint[] schedule;
    // true: the share grows evenly from one point to the next, and from nothing up
    // to the first. false: it waits for each point and steps up there.
    bool linear;
    // Seconds after the start from which an evaluation closes the deal: at the end
    // of the schedule, or later. 0 = this evaluator never closes it, and leaves
    // that to another one. The kernel closes a deal by itself only once every
    // reward has in fact been converted, which a later tranche with rewards, or
    // a share below 1e18, keeps from happening: a deal that has to end, one with
    // locked roles above all, needs an evaluator that says so.
    uint64 closeAfter;
}

/// `evaluatorConfig` of the INDEX_PRICE and INDEX_BASKET evaluators. What is
/// measured is a level against a start: 1e18 = where it started, 1.5e18 = 50% up.
/// For INDEX_PRICE the level is the index's price (NAV per share) over its price
/// at the start; for INDEX_BASKET it is the index's price over what the basket
/// one share stood for at the start is worth at the same moment.
struct IndexPerformanceConfig {
    uint256 hurdle; // the level at which unlocking begins (1.1e18 = from 10% up)
    uint256 target; // the level at which everything is unlocked
    // The shape in between, as the kernel's revenue evaluator writes a curve: the
    // coefficients of a polynomial, lowest power first. Its argument runs from 0 at
    // the hurdle to 1e18 at the target; its value, cut to 0..1e18, is the part
    // unlocked. [0, 1e18] is a straight line, [0, 0, 1e18] pays mostly near the target.
    int256[] curve;
    uint256 rewardShare; // share of the deal's rewards this evaluator unlocks in total (1e18 = all)
    // Seconds after the DAC's approval from which an evaluation closes the deal,
    // whatever has unlocked by then. 0 = this evaluator never closes it: mind that
    // a deal nothing closes keeps its roles, locked ones included.
    uint64 closeAfter;
}

/// `DealParams.dealConfig` of a BNKR_INDEX_MANAGER deal. The deal activates only
/// if the live index matches these terms.
struct AttachConfig {
    address vault; // a Bankr index that exists
    // Hands the roles over, and gets them back if the deal never activates: the
    // index's rebalancer when the deal is created.
    address currentRebalancer;
    bool requireFeeRecipient; // the deal must already be the fee recipient at activation
    uint16 expectedFeeBps; // IndexHook.feeBpsOf(vault)
    uint16 expectedCreatorShareBps; // FeeSplitter.creatorShareBpsOf(vault)
    address[] expectedComponents; // empty = not checked; order does not matter
    RewardsConfig rewards;
    GovernanceTerms governance;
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
    GovernanceTerms governance;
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
    GovernanceTerms governance;
}

/// `DealParams.dealConfig` of a BNKR_TOKEN_V4 deal: a token launched through
/// Bankr's own contracts (Launch v4). The same terms as a BNKR_TOKEN deal, but
/// for the currency the pool is quoted in, which need not be an index.
struct TokenV4DealConfig {
    address token; // a token launched through Bankr's launch factory
    address proxy; // BnkrFeeProxy created through this module; its owner must have allowed this DAC
    address quote; // the currency the token's pool must be quoted in; zero takes whatever it is
    uint256 feeShare; // least share of the creators' fee bucket the proxy must hold (1e18 = all)
    // Zero: the proxy itself is the launch's vesting recipient. Otherwise the
    // account that is, and that lets the proxy move its released vested tokens by allowance.
    address vestingRecipient;
    // Least amount of the token that must not have vested yet for that recipient when
    // the deal activates. Vesting runs with time, so name what will be left by then.
    uint256 vestingLocked;
    uint16 holderFeeShareBps; // share of the trading fees added to the token holders' budget (0..5000)
    uint64 claimDelay; // challenge window of a holder-rewards epoch, in seconds (0..30 days)
    GovernanceTerms governance;
}
