// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DealManagementProposal} from "dac-cloud/kernel/governance/DealManagementProposal.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IDealCellAdapter} from "dac-cloud/kernel/interfaces/IDealCellAdapter.sol";
import {DealParams, ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {
    IIndexFactory,
    IRebalancer,
    IFeeSplitter,
    IIndexHook,
    IIndexLens,
    IUniversalRouter,
    ModeConfig,
    ModeView,
    Target
} from "../bankr/IBankr.sol";
import {BnkrIndexLib} from "../libraries/BnkrIndexLib.sol";
import {IndexHolderRewards, IndexHolderRewardsFactory} from "../rewards/IndexHolderRewards.sol";
import {BankrAddresses, RewardsConfig, BnkrProposalType, BnkrDealMessage} from "../BnkrIndexTypes.sol";

/// @title BnkrIndexDealBase
/// @notice A deal that holds the two control roles of one Bankr index, its
///         rebalancer and its fee recipient, and exercises them only through DAC
///         governance. Agents get a proposal right, never a key.
///
///         Lifecycle:
///           PENDING    created, waiting for the DAC to approve tranche 0.
///           ACTIVE     approved. Approval only goes through if the deal ends up
///                      holding the rebalancer role, so a DAC can never activate a
///                      deal that controls nothing.
///           RECLAIMED  given back before activation. The party that handed the
///                      index over (`handoverFrom`) takes the roles back, and the
///                      deal can never activate.
///
///         What the two kinds differ in is only how the index gets here:
///         `_setUpIndex` (at deal creation) and `_takeRoles` (at activation).
abstract contract BnkrIndexDealBase is Deal {
    using SafeERC20 for IERC20;

    enum Status {
        PENDING,
        ACTIVE,
        RECLAIMED
    }

    uint256 internal constant BPS = 10_000;
    uint8 internal constant MODE_MANUAL = 1;

    uint16 public constant MAX_HOLDER_FEE_SHARE_BPS = 5_000;
    uint16 public constant MAX_INVEST_TOLERANCE_BPS = 1_000;

    IIndexFactory public immutable FACTORY;
    IRebalancer public immutable REBALANCER;
    IFeeSplitter public immutable FEE_SPLITTER;
    IIndexHook public immutable HOOK;
    IIndexLens public immutable LENS;
    IUniversalRouter public immutable ROUTER;
    address public immutable PERMIT2;
    IERC20 public immutable USDC;
    address public immutable WETH;
    IndexHolderRewardsFactory public immutable REWARDS_FACTORY;

    /// The index this deal governs.
    address public vault;
    /// Merkle rewards for the index's holders. Whatever this deal sends there
    /// can only leave as holder claims; this deal publishes the epochs.
    IndexHolderRewards public rewards;
    /// Who handed the index over: the previous owner, or the sponsor that paid
    /// for its creation. Roles go back here if the deal never activates.
    address public handoverFrom;
    Status public status;

    uint16 public holderFeeShareBps;
    uint16 public investToleranceBps;

    /// Index shares bought with DAC funding. They are DAC capital and go back to
    /// the treasury in kind when capital is withdrawn.
    uint256 public investedShares;
    /// USDC funding still waiting to be put into the index.
    uint256 public pendingInvestment;
    /// MainToken the evaluator credited to this deal and nobody has moved to the
    /// holders' budget yet.
    uint256 public pendingPool;
    /// Seed shares from index creation. They belong to the sponsor.
    uint256 public seedShares;
    /// Bankr locks everything the index's creator holds until this time.
    uint64 public seedUnlockAt;

    event IndexBound(address indexed vault, address indexed rewards, address indexed handoverFrom);
    event Activated(address indexed vault);
    event Reclaimed(address indexed to);
    event SeedClaimed(address indexed to, uint256 shares);
    event Invested(uint256 usdcIn, uint256 sharesOut);
    event InvestmentDeferred(uint256 usdcPending);
    event InvestmentReturned(uint256 shares);
    event FeesClaimed(address indexed token, uint256 amount, uint256 toHolders, uint256 toTreasury);
    event RewardPoolAllocated(uint256 amount);
    event RewardPoolDistributed(uint256 amount);
    event RewardsFunded(address indexed token, uint256 amount);
    event EpochPublished(uint256 indexed epochId, bytes32 root);
    event EpochCancelled(uint256 indexed epochId);
    event RebalanceProposed(uint64 indexed planId);
    event PlanCancelled();
    event ModeRequested(ModeConfig mode);
    event FeeRecipientSet(address indexed to);
    event RebalancerTransferStarted(address indexed to);
    event HolderFeeShareSet(uint16 bps);

    error RebalancerRoleMissing();
    error NothingToDo();
    error InsufficientIdleBalance();
    error DryRunOk();

    constructor(BankrAddresses memory a) {
        FACTORY = IIndexFactory(a.factory);
        REBALANCER = IRebalancer(a.rebalancer);
        FEE_SPLITTER = IFeeSplitter(a.feeSplitter);
        HOOK = IIndexHook(a.hook);
        LENS = IIndexLens(a.lens);
        ROUTER = IUniversalRouter(a.router);
        PERMIT2 = a.permit2;
        USDC = IERC20(a.usdc);
        WETH = a.weth;
        REWARDS_FACTORY = IndexHolderRewardsFactory(a.rewardsFactory);
    }

    function initialize(
        uint256 _id,
        address _dac,
        address _governanceFactory,
        address _agentToken,
        address _mainToken,
        address _proposer,
        address _factory
    ) external initializer {
        __Deal_init(_id, _dac, _governanceFactory, _agentToken, _mainToken, _proposer, _factory);
    }

    /*//////////////////////////////////////////////////////////////
                         KIND-SPECIFIC ENTRY PATH
    //////////////////////////////////////////////////////////////*/

    /// @dev Runs at deal creation. Must set `vault` and `handoverFrom`.
    function _setUpIndex(DealParams calldata params) internal virtual returns (RewardsConfig memory);

    /// @dev Runs when the DAC approves the deal. Must revert unless the deal holds,
    ///      or by the end of the call takes, the roles its terms require.
    function _takeRoles() internal virtual;

    /*//////////////////////////////////////////////////////////////
                               DEAL CREATION
    //////////////////////////////////////////////////////////////*/

    function _beforeInitialize(DealParams calldata params, VotingConfig calldata) internal virtual override {
        // DAC funding is invested into the index, which only its stable quote token can buy.
        require(params.fundingAmount == 0 || params.fundingToken == address(USDC), DACErrorsLib.InvalidToken());
    }

    // Controlled addresses can only be registered once the kernel has listed the
    // deal, which is why all of this runs after initialization, not before.
    function _afterInitialize(DealParams calldata params, VotingConfig calldata) internal override {
        RewardsConfig memory rc = _setUpIndex(params);
        require(
            vault != address(0) && handoverFrom != address(0) && rc.holderFeeShareBps <= MAX_HOLDER_FEE_SHARE_BPS
                && rc.investToleranceBps <= MAX_INVEST_TOLERANCE_BPS,
            DACErrorsLib.ConfigMismatchParams()
        );
        holderFeeShareBps = rc.holderFeeShareBps;
        investToleranceBps = rc.investToleranceBps;

        // The rewards contract checks the challenge window's bounds itself.
        IndexHolderRewards r = IndexHolderRewards(REWARDS_FACTORY.deploy(vault, rc.claimDelay));
        rewards = r;

        managedEntity = vault;
        _registerRelatedContract(vault, bytes32("INDEX_VAULT"), false, true);
        // Controlled: MainToken waiting to be claimed must not count as votable supply.
        _registerRelatedContract(address(r), bytes32("HOLDER_REWARDS"), true, false);

        emit IndexBound(vault, address(r), handoverFrom);
    }

    /*//////////////////////////////////////////////////////////////
                                ACTIVATION
    //////////////////////////////////////////////////////////////*/

    // The kernel creates the approval proposal exactly once. Everything here is
    // therefore deterministic: nothing that depends on prices may revert it.
    function _beforeApprove(uint256 trancheId) internal override {
        if (trancheId != 0) return;
        require(status == Status.PENDING, DACErrorsLib.NotAllowed());

        _takeRoles();
        require(REBALANCER.rebalancerOf(vault) == address(this), RebalancerRoleMissing());
        status = Status.ACTIVE;

        // The DAC manages the basket itself, so the index runs in Manual mode.
        // Bankr applies the change 48 hours after it is requested.
        ModeView memory m = REBALANCER.modeOf(vault);
        if ((m.pendingEffectiveAt != 0 ? m.pending.mode : m.current.mode) != MODE_MANUAL) {
            _setMode(ModeConfig({mode: MODE_MANUAL, rule: 0, driftBps: 0}));
        }

        emit Activated(vault);
    }

    function _afterApprove(uint256 trancheId) internal override {
        // Later tranches stay on the deal until a proposal uses them
        // (FUND_REWARDS, INVEST) or the DAC takes its capital back.
        if (trancheId != 0) return;

        uint256 amount = IDealCell(dealCell).fundingTranche(0).amount;
        if (amount > 0) {
            pendingInvestment = amount;
            _tryInvest();
        }
    }

    /*//////////////////////////////////////////////////////////////
                         BEFORE ACTIVATION: WAY BACK
    //////////////////////////////////////////////////////////////*/

    /// @notice Gives the index back while the deal is not active. The party that
    ///         handed it over can do this at any time before activation; once the
    ///         approval deadline has passed anyone can, since the destination is fixed.
    function reclaim() external nonReentrant {
        require(status == Status.PENDING, DACErrorsLib.NotAllowed());
        address to = handoverFrom;
        require(
            msg.sender == to || block.timestamp > IDealCell(dealCell).approveDeadline(), DACErrorsLib.NotAuthorized()
        );
        status = Status.RECLAIMED;

        // Roles, and the fees that accrued to this deal in the meantime: they
        // were never the DAC's.
        BnkrIndexLib.releaseRoles(REBALANCER, FEE_SPLITTER, vault, to, address(USDC), WETH);

        emit Reclaimed(to);
    }

    /// @notice Sends the creation seed shares to the sponsor that paid for them.
    ///         Bankr refuses the transfer until its 24-hour creator lock has passed.
    function claimSeed() external nonReentrant {
        uint256 shares = seedShares;
        require(shares > 0, NothingToDo());
        seedShares = 0;
        IERC20(vault).safeTransfer(handoverFrom, shares);

        emit SeedClaimed(handoverFrom, shares);
    }

    /*//////////////////////////////////////////////////////////////
                            TREASURY INVESTMENT
    //////////////////////////////////////////////////////////////*/

    /// @notice Buys index shares with DAC funding that is still waiting. Anyone
    ///         may call it: the amount and the price floor are fixed by the deal.
    function invest() external nonReentrant {
        require(status == Status.ACTIVE && pendingInvestment > 0, NothingToDo());
        _invest();
    }

    /// @dev A buy needs live prices. When they are missing the funding simply
    ///      stays pending, so activation and governance execution never depend on them.
    function _tryInvest() internal {
        try this.investFromSelf() {}
        catch {
            emit InvestmentDeferred(pendingInvestment);
        }
    }

    function investFromSelf() external {
        require(msg.sender == address(this), DACErrorsLib.NotAuthorized());
        _invest();
    }

    function _invest() internal {
        uint256 amount = pendingInvestment;
        uint256 bought = BnkrIndexLib.buy(
            BnkrIndexLib.BuyContext({router: ROUTER, permit2: PERMIT2, usdc: USDC, hook: HOOK, lens: LENS}),
            vault,
            amount,
            investToleranceBps
        );

        pendingInvestment = 0;
        investedShares += bought;

        emit Invested(amount, bought);
    }

    function _beforeWithdrawCapital() internal override {
        // Right after this hook the kernel sweeps every funding-token balance
        // back to the DAC, including USDC that was never invested.
        pendingInvestment = 0;

        // The shares the DAC paid for go back in kind. Selling them here would
        // need live prices, and USDC returned through the DealCell would be
        // counted as revenue by a fee-based evaluator.
        uint256 shares = investedShares;
        if (shares > 0 && block.timestamp > seedUnlockAt) {
            investedShares = 0;
            IERC20(vault).forceApprove(dealCell, shares);
            IDealCellAdapter(dealCell).transferCapital(vault, shares);

            emit InvestmentReturned(shares);
        }
    }

    /*//////////////////////////////////////////////////////////////
                                   FEES
    //////////////////////////////////////////////////////////////*/

    /// @notice Collects the index fees owed to this deal. A governed share joins
    ///         the holders' budget; the rest returns to the DAC treasury through
    ///         the DealCell, the only path an evaluator counts as revenue.
    function claimFees() external nonReentrant {
        require(status == Status.ACTIVE, DACErrorsLib.NotAllowed());
        _claimFee(address(USDC));
        _claimFee(WETH);
    }

    function _claimFee(address token) internal {
        if (FEE_SPLITTER.claimable(address(this), token) == 0) return;

        uint256 amount = FEE_SPLITTER.claim(token);
        uint256 toHolders = amount * holderFeeShareBps / BPS;
        if (toHolders > 0) IERC20(token).safeTransfer(address(rewards), toHolders);

        uint256 rest = amount - toHolders;
        IERC20(token).forceApprove(dealCell, rest);
        IDealCellAdapter(dealCell).transferCapital(token, rest);

        emit FeesClaimed(token, amount, toHolders, rest);
    }

    /*//////////////////////////////////////////////////////////////
                    PERFORMANCE REWARDS FOR INDEX HOLDERS
    //////////////////////////////////////////////////////////////*/

    // Runs inside DealManager.evaluateDeal, which is non-reentrant, and so is the
    // claim path. Only record here; `distributeRewardPool` claims separately.
    function _onDealRewardAllocated(uint256 amount) internal override {
        pendingPool += amount;
        emit RewardPoolAllocated(amount);
    }

    /// @notice Claims the deal's share of unlocked rewards into the holders'
    ///         budget. Anyone may call it: the destination is fixed.
    function distributeRewardPool(uint256 evaluatorId) external nonReentrant {
        IDealCell(dealCell).claimMainToken(evaluatorId);
    }

    function _afterClaimMainToken(address grantee, uint256 amount) internal override {
        if (grantee != address(this) || amount == 0) return;

        pendingPool = pendingPool > amount ? pendingPool - amount : 0;
        IERC20(mainTokenAddr).safeTransfer(address(rewards), amount);

        emit RewardPoolDistributed(amount);
    }

    /*//////////////////////////////////////////////////////////////
                          STAKED-AGENT GOVERNANCE
    //////////////////////////////////////////////////////////////*/

    function _isModuleProposal(bytes4 typ) internal pure returns (bool) {
        return typ == BnkrProposalType.PROPOSE_REBALANCE || typ == BnkrProposalType.CANCEL_PLAN
            || typ == BnkrProposalType.SET_MODE || typ == BnkrProposalType.SET_FEE_RECIPIENT
            || typ == BnkrProposalType.TRANSFER_REBALANCER || typ == BnkrProposalType.SET_HOLDER_FEE_SHARE
            || typ == BnkrProposalType.PUBLISH_EPOCH || typ == BnkrProposalType.CANCEL_EPOCH
            || typ == BnkrProposalType.FUND_REWARDS || typ == BnkrProposalType.INVEST;
    }

    function _checkStackedAgentProposalSupported(ProposalParams calldata params) internal pure override returns (bool) {
        return _isModuleProposal(params.typ);
    }

    // Reject what cannot work before anybody votes on it.
    function _beforeCreateProposal(ProposalParams calldata params) internal override {
        bytes4 typ = params.typ;
        if (!_isModuleProposal(typ)) return;
        require(status == Status.ACTIVE, DACErrorsLib.NotAllowed());

        if (typ == BnkrProposalType.PROPOSE_REBALANCE) {
            _dryRunProposePlan(abi.decode(params.data, (Target[])));
        } else if (typ == BnkrProposalType.SET_MODE) {
            abi.decode(params.data, (ModeConfig));
        } else if (typ == BnkrProposalType.SET_FEE_RECIPIENT) {
            require(params.target != address(0), DACErrorsLib.NotAllowed());
        } else if (typ == BnkrProposalType.SET_HOLDER_FEE_SHARE) {
            require(uint256(params.i) <= MAX_HOLDER_FEE_SHARE_BPS, DACErrorsLib.NotAllowed());
        } else if (typ == BnkrProposalType.PUBLISH_EPOCH) {
            (bytes32 root, uint64 toBlock, address[] memory tokens, uint256[] memory totals,) =
                abi.decode(params.data, (bytes32, uint64, address[], uint256[], string));
            rewards.checkEpoch(root, toBlock, tokens, totals);
        } else if (typ == BnkrProposalType.FUND_REWARDS) {
            require(
                uint256(params.i) > 0 && _idleBalance(params.target) >= uint256(params.i), InsufficientIdleBalance()
            );
        } else if (typ == BnkrProposalType.INVEST) {
            require(
                uint256(params.i) > 0 && _idleBalance(address(USDC)) >= uint256(params.i), InsufficientIdleBalance()
            );
        }
    }

    function _executeModuleManagementProposal(DealManagementProposal proposal) internal override {
        bytes4 typ = proposal.typ();
        require(status == Status.ACTIVE, DACErrorsLib.NotAllowed());

        if (typ == BnkrProposalType.PROPOSE_REBALANCE) {
            // The targets are rebuilt from the proposal's own typed fields.
            uint64 planId = REBALANCER.proposePlan(vault, abi.decode(proposal.data(), (Target[])));
            emit RebalanceProposed(planId);
        } else if (typ == BnkrProposalType.CANCEL_PLAN) {
            _cancelPlan();
        } else if (typ == BnkrProposalType.SET_MODE) {
            _setMode(abi.decode(proposal.data(), (ModeConfig)));
        } else if (typ == BnkrProposalType.SET_FEE_RECIPIENT) {
            _setFeeRecipient(proposal.target());
        } else if (typ == BnkrProposalType.TRANSFER_REBALANCER) {
            _transferRebalancer(proposal.target());
        } else if (typ == BnkrProposalType.SET_HOLDER_FEE_SHARE) {
            uint256 bps = uint256(proposal.i());
            require(bps <= MAX_HOLDER_FEE_SHARE_BPS, DACErrorsLib.NotAllowed());
            holderFeeShareBps = uint16(bps);
            emit HolderFeeShareSet(uint16(bps));
        } else if (typ == BnkrProposalType.PUBLISH_EPOCH) {
            (bytes32 root, uint64 toBlock, address[] memory tokens, uint256[] memory totals, string memory uri) =
                abi.decode(proposal.data(), (bytes32, uint64, address[], uint256[], string));
            emit EpochPublished(rewards.publishEpoch(root, toBlock, tokens, totals, uri), root);
        } else if (typ == BnkrProposalType.CANCEL_EPOCH) {
            _cancelEpoch(uint256(proposal.i()));
        } else if (typ == BnkrProposalType.FUND_REWARDS) {
            address token = proposal.target();
            uint256 amount = uint256(proposal.i());
            require(_idleBalance(token) >= amount, InsufficientIdleBalance());
            IERC20(token).safeTransfer(address(rewards), amount);
            emit RewardsFunded(token, amount);
        } else if (typ == BnkrProposalType.INVEST) {
            uint256 amount = uint256(proposal.i());
            require(_idleBalance(address(USDC)) >= amount, InsufficientIdleBalance());
            pendingInvestment += amount;
            _tryInvest();
        } else {
            revert DACErrorsLib.UnsupportedProposal();
        }
    }

    /*//////////////////////////////////////////////////////////////
                            DAC-LEVEL MESSAGES
    //////////////////////////////////////////////////////////////*/

    // Reached through a DAC `DEAL_MESSAGE` proposal. Returning false makes the
    // kernel revert with MessageNotAccepted, so unknown kinds are never silently
    // accepted. Like proposals, each kind is a typed action with a fixed target.
    function _onMessageDeal(bytes4 kind, bytes calldata data) internal override returns (bool) {
        if (status != Status.ACTIVE) return false;

        if (kind == BnkrDealMessage.CANCEL_PLAN) {
            _cancelPlan();
        } else if (kind == BnkrDealMessage.SET_MODE) {
            _setMode(abi.decode(data, (ModeConfig)));
        } else if (kind == BnkrDealMessage.TRANSFER_REBALANCER) {
            _transferRebalancer(abi.decode(data, (address)));
        } else if (kind == BnkrDealMessage.SET_FEE_RECIPIENT) {
            _setFeeRecipient(abi.decode(data, (address)));
        } else if (kind == BnkrDealMessage.CANCEL_EPOCH) {
            _cancelEpoch(abi.decode(data, (uint256)));
        } else {
            return false;
        }
        return true;
    }

    /*//////////////////////////////////////////////////////////////
                               BANKR ACTIONS
    //////////////////////////////////////////////////////////////*/

    function _cancelPlan() internal {
        REBALANCER.cancelPlan(vault);
        emit PlanCancelled();
    }

    function _setMode(ModeConfig memory mode) internal {
        REBALANCER.setMode(vault, mode);
        emit ModeRequested(mode);
    }

    function _setFeeRecipient(address to) internal {
        require(to != address(0), DACErrorsLib.NotAllowed());
        FEE_SPLITTER.setCreatorRecipient(vault, to);
        emit FeeRecipientSet(to);
    }

    /// @dev Only inside the epoch's challenge window; the rewards contract enforces it.
    function _cancelEpoch(uint256 epochId) internal {
        rewards.cancelEpoch(epochId);
        emit EpochCancelled(epochId);
    }

    /// @dev `to` has to accept at Bankr. Zero withdraws a pending offer.
    function _transferRebalancer(address to) internal {
        REBALANCER.transferRebalancer(vault, to);
        emit RebalancerTransferStarted(to);
    }

    /// @dev Runs Bankr's own `proposePlan` checks (mode, plan in progress, listing,
    ///      weights, prices, turnover) without leaving a trace: the inner call
    ///      always reverts, and only Bankr's own failure is passed on.
    function _dryRunProposePlan(Target[] memory targets) internal {
        try this.dryRunProposePlan(targets) {}
        catch (bytes memory err) {
            if (err.length == 4 && bytes4(err) == DryRunOk.selector) return;
            assembly {
                revert(add(err, 0x20), mload(err))
            }
        }
    }

    function dryRunProposePlan(Target[] calldata targets) external {
        require(msg.sender == address(this), DACErrorsLib.NotAuthorized());
        REBALANCER.proposePlan(vault, targets);
        revert DryRunOk();
    }

    /// @dev What a proposal may spend: the balance minus USDC already earmarked
    ///      for investment. Index shares are never spendable this way.
    function _idleBalance(address token) internal view returns (uint256) {
        if (token == vault) return 0;
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (token != address(USDC)) return balance;
        return balance > pendingInvestment ? balance - pendingInvestment : 0;
    }
}
