// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {DealManagementProposal} from "dac-cloud/kernel/governance/DealManagementProposal.sol";
import {AbstractDealManagementType} from "dac-cloud/kernel/governance/AbstractDealManagementProposals.sol";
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
import {IndexHolderRewards} from "../rewards/IndexHolderRewards.sol";
import {BnkrRewardsDealBase} from "./BnkrRewardsDealBase.sol";
import {BankrAddresses, RewardsConfig, GovernanceTerms, BnkrProposalType, BnkrDealMessage} from "../BnkrIndexTypes.sol";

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
///                      deal can never activate. Should a role reach it all the
///                      same afterwards, `reclaim` sends that back too.
///           ENDED      a deal created with `lockRoles`, once the kernel has
///                      closed it and the roles have gone back the same way. It
///                      manages the index no more, but still answers for the
///                      holders' rewards: what it earned to the last has to be
///                      paid out, and an epoch must stay cancellable through
///                      its challenge window.
///
///         A deal without `lockRoles` stays ACTIVE when the kernel closes it:
///         it holds the index until the DAC moves it on. Its agents' proposals
///         stop there (see BnkrRewardsDealBase); the DAC's messages do not.
///
///         What the two kinds differ in is only how the index gets here:
///         `_setUpIndex` (at deal creation) and `_takeRoles` (at activation).
abstract contract BnkrIndexDealBase is BnkrRewardsDealBase {
    using SafeERC20 for IERC20;

    enum Status {
        PENDING,
        ACTIVE,
        RECLAIMED,
        ENDED
    }

    uint8 internal constant MODE_MANUAL = 1;

    uint16 internal constant MAX_INVEST_TOLERANCE_BPS = 1_000;

    // Bankr's and Uniswap's contracts, the same for every deal of the module.
    // The three a deal answers to are readable here; the rest, which only its
    // trades pass through, are in the implementation's constructor arguments.
    IIndexFactory public immutable FACTORY;
    IRebalancer public immutable REBALANCER;
    IFeeSplitter public immutable FEE_SPLITTER;
    IIndexHook internal immutable HOOK;
    IIndexLens internal immutable LENS;
    IUniversalRouter internal immutable ROUTER;
    address internal immutable PERMIT2;
    IERC20 internal immutable USDC;
    address internal immutable WETH;

    /// The index this deal governs. Its holders are the ones `rewards` pays.
    address public vault;
    /// Who handed the index over: the previous owner, or the sponsor that paid
    /// for its creation. Roles go back here if the deal never activates.
    address public handoverFrom;
    /// Who the fee-recipient role goes back to, where that is somebody else:
    /// Bankr keeps the two roles apart. Zero: the party above.
    address public feeFrom;
    Status public status;

    uint16 public investToleranceBps;

    /// Index shares bought with DAC funding. They are DAC capital and go back to
    /// the treasury in kind when capital is withdrawn.
    uint256 public investedShares;
    /// USDC funding still waiting to be put into the index.
    uint256 public pendingInvestment;
    /// Seed shares from index creation. They belong to the sponsor.
    uint256 public seedShares;
    /// Bankr locks everything the index's creator holds until this time.
    uint64 public seedUnlockAt;

    event IndexBound(address indexed vault, address indexed rewards, address indexed handoverFrom);
    event Activated(address indexed vault);
    event Reclaimed(address indexed to);
    event TakenBack(address indexed vault);
    event SeedClaimed(address indexed to, uint256 shares);
    event Invested(uint256 usdcIn, uint256 sharesOut);
    event InvestmentDeferred(uint256 usdcPending);
    event InvestmentReturned(uint256 shares);
    event InvestmentReturnFailed(uint256 shares);
    event RebalanceProposed(uint64 indexed planId);
    event PlanCancelled();
    event ModeRequested(ModeConfig mode);
    event FeeRecipientSet(address indexed to);
    event RebalancerTransferStarted(address indexed to);
    event FeesNotClaimed(address indexed token);

    error RebalancerRoleMissing();
    error DryRunOk();

    constructor(BankrAddresses memory a) BnkrRewardsDealBase(a.rewardsFactory) {
        FACTORY = IIndexFactory(a.factory);
        REBALANCER = IRebalancer(a.rebalancer);
        FEE_SPLITTER = IFeeSplitter(a.feeSplitter);
        HOOK = IIndexHook(a.hook);
        LENS = IIndexLens(a.lens);
        ROUTER = IUniversalRouter(a.router);
        PERMIT2 = a.permit2;
        USDC = IERC20(a.usdc);
        WETH = a.weth;
    }

    /*//////////////////////////////////////////////////////////////
                         KIND-SPECIFIC ENTRY PATH
    //////////////////////////////////////////////////////////////*/

    /// @dev Runs at deal creation. Must set `vault` and `handoverFrom`.
    function _setUpIndex(DealParams calldata params)
        internal
        virtual
        returns (RewardsConfig memory, GovernanceTerms memory);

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
    function _afterInitialize(DealParams calldata params, VotingConfig calldata voting) internal override {
        (RewardsConfig memory rc, GovernanceTerms memory terms) = _setUpIndex(params);
        require(
            vault != address(0) && handoverFrom != address(0) && rc.investToleranceBps <= MAX_INVEST_TOLERANCE_BPS,
            DACErrorsLib.ConfigMismatchParams()
        );
        investToleranceBps = rc.investToleranceBps;
        _setUpGovernance(terms, voting, params.vetoEnabled);

        IndexHolderRewards r = _setUpRewards(vault, rc.holderFeeShareBps, rc.claimDelay);

        managedEntity = vault;
        _registerRelatedContract(vault, bytes32("INDEX_VAULT"), false, true);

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
        // Anyone may execute the DAC's approval, and Bankr reports no value for
        // an index that the same transaction is in the middle of trading. The
        // approval invests the DAC's funding and starts the evaluators at that
        // value: it does not run in such a transaction.
        BnkrIndexLib.requireSettled(vault);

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
        // The kernel tells the deal's evaluators next: one that pays for the
        // index measures it from here, the DAC's own investment made.
    }

    /*//////////////////////////////////////////////////////////////
                              THE WAY BACK
    //////////////////////////////////////////////////////////////*/

    /// @notice Gives the index back to where it came from. The destinations are
    ///         fixed, so anyone may trigger it when the time has come.
    ///
    ///         While the deal is not active: whoever holds the index, or whoever
    ///         made the deal its fee recipient, at any time; anyone, once the
    ///         approval deadline has passed. A deal given back this way can
    ///         never activate; anyone can call this again for a role or fees
    ///         that reach it afterwards.
    ///
    ///         A deal created with `lockRoles`: anyone, once the kernel has
    ///         closed it. Such a deal cannot hand its roles to anybody else, so
    ///         this is where they go when it ends. Bankr's rebalancer handover
    ///         is an offer the other side accepts; calling this again repeats it.
    ///
    ///         The rebalancer role goes to whoever handed the index over, the
    ///         fee-recipient role to whoever held that one (`feeFrom`).
    function reclaim() external nonReentrant {
        address to = _reclaimTo();
        address feeTo = feeFrom == address(0) ? to : feeFrom;
        // What accrued to a deal that never ran was never the DAC's: it goes
        // back with the fee role. What a deal earned while it ran is the DAC's
        // and its holders', and stays claimable for them (`claimFees`).
        bool ran;
        if (status == Status.PENDING) {
            // The fee side only once it has handed its role over: before that
            // it has nothing here to take back, and no say in the deal.
            require(
                msg.sender == to || (msg.sender == feeTo && FEE_SPLITTER.creatorRecipientOf(vault) == address(this))
                    || block.timestamp > IDealCell(dealCell).approveDeadline(),
                DACErrorsLib.NotAuthorized()
            );
            status = Status.RECLAIMED;
        } else if (status != Status.RECLAIMED) {
            require(rolesLocked && IDealCell(dealCell).isClosed(), DACErrorsLib.NotAllowed());
            ran = true;
            _claimFee(address(USDC));
            _claimFee(WETH);
            status = Status.ENDED;
        }

        BnkrIndexLib.releaseRoles(REBALANCER, FEE_SPLITTER, vault, to, feeTo, address(USDC), WETH, !ran);

        emit Reclaimed(to);
    }

    /// @notice Takes the rebalancer role again when whoever holds the index now
    ///         offers it to this deal: a deal that handed its index on can be
    ///         handed it back, by the next holder's choice or by a deal with
    ///         locked roles that has ended and returns it. Anyone may trigger it.
    /// @dev Bankr lets only the index's rebalancer make the offer, and this only
    ///      accepts it for an active deal: one the DAC approved, for this very
    ///      index. A deal that is waiting for the DAC's approval still takes the
    ///      role inside that approval alone, against the terms voted on.
    function takeBack() external nonReentrant {
        require(status == Status.ACTIVE, DACErrorsLib.NotAllowed());
        REBALANCER.acceptRebalancer(vault);
        emit TakenBack(vault);
    }

    /// @dev Who gets the index back.
    function _reclaimTo() internal view virtual returns (address) {
        return handoverFrom;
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
            // The kernel returns every funding token in a call of its own, so
            // that one which cannot move does not hold the others. The same
            // goes for the shares: if they cannot move now they stay counted,
            // and go back the next time capital is withdrawn.
            try IDealCellAdapter(dealCell).transferCapital(vault, shares) {
                emit InvestmentReturned(shares);
            } catch {
                investedShares = shares;
                emit InvestmentReturnFailed(shares);
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                                   FEES
    //////////////////////////////////////////////////////////////*/

    /// @notice Collects the index fees owed to this deal. A governed share joins
    ///         the holders' budget; the rest returns to the DAC treasury through
    ///         the DealCell, the only path an evaluator counts as revenue.
    ///         Anyone may call it: every destination is fixed. A deal that has
    ///         ended still passes on what it earned to the last.
    function claimFees() external nonReentrant {
        _requireOpenFor(true);
        _claimFee(address(USDC));
        _claimFee(WETH);
    }

    /// @dev Each currency in a call of its own. One that cannot move just now
    ///      keeps its fees at Bankr, owed to this deal, for a later call: it
    ///      holds up neither the other currency nor, in `reclaim`, the index.
    function _claimFee(address token) internal {
        try BnkrIndexLib.claimFee(FEE_SPLITTER, token, address(rewards), holderFeeShareBps, dealCell) {}
        catch {
            emit FeesNotClaimed(token);
        }
    }

    /*//////////////////////////////////////////////////////////////
                          STAKED-AGENT GOVERNANCE
    //////////////////////////////////////////////////////////////*/

    /// @dev Managing the index takes an active deal. The holders' rewards are
    ///      still run by one that has ended: its last income has to be paid
    ///      out, and an epoch must stay cancellable through its window.
    function _requireOpenFor(bool rewards) internal view {
        require(status == Status.ACTIVE || (rewards && status == Status.ENDED), DACErrorsLib.NotAllowed());
    }

    function _isModuleProposal(bytes4 typ) internal view returns (bool) {
        // A deal with locked roles has no proposal that moves one out.
        if (typ == BnkrProposalType.SET_FEE_RECIPIENT || typ == BnkrProposalType.TRANSFER_REBALANCER) {
            return !rolesLocked;
        }
        return typ == BnkrProposalType.PROPOSE_REBALANCE || typ == BnkrProposalType.CANCEL_PLAN
            || typ == BnkrProposalType.SET_MODE || typ == BnkrProposalType.INVEST || _isRewardsProposal(typ);
    }

    function _checkStackedAgentProposalSupported(ProposalParams calldata params) internal view override returns (bool) {
        return _isModuleProposal(params.typ);
    }

    // Reject what cannot work before anybody votes on it.
    function _beforeCreateProposal(ProposalParams calldata params) internal override {
        _requireNotClosed();
        bytes4 typ = params.typ;
        // The index's own shares are never DAC funding. As a funding token of
        // the deal they would be swept by the kernel's capital return, and the
        // sponsor's seed, which the deal holds until it is claimed, with them.
        require(
            typ != AbstractDealManagementType.REQUEST_TRANCHE || params.target != vault, DACErrorsLib.InvalidToken()
        );
        if (!_isModuleProposal(typ)) return;
        _requireOpenFor(_isRewardsProposal(typ));

        if (typ == BnkrProposalType.PROPOSE_REBALANCE) {
            _dryRunProposePlan(abi.decode(params.data, (Target[])));
        } else if (typ == BnkrProposalType.SET_MODE) {
            abi.decode(params.data, (ModeConfig));
        } else if (typ == BnkrProposalType.SET_FEE_RECIPIENT) {
            require(params.target != address(0), DACErrorsLib.NotAllowed());
        } else if (typ == BnkrProposalType.INVEST) {
            require(
                uint256(params.i) > 0 && _idleBalance(address(USDC)) >= uint256(params.i), InsufficientIdleBalance()
            );
        } else {
            _checkRewardsProposal(params);
        }
    }

    function _executeModuleManagementProposal(DealManagementProposal proposal) internal override {
        bytes4 typ = proposal.typ();
        _requireOpenFor(_isRewardsProposal(typ));
        _requireWaited(proposal, typ);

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
        } else if (typ == BnkrProposalType.INVEST) {
            uint256 amount = uint256(proposal.i());
            require(_idleBalance(address(USDC)) >= amount, InsufficientIdleBalance());
            pendingInvestment += amount;
            _tryInvest();
        } else {
            require(_executeRewardsProposal(typ, proposal), DACErrorsLib.UnsupportedProposal());
        }
    }

    /*//////////////////////////////////////////////////////////////
                            DAC-LEVEL MESSAGES
    //////////////////////////////////////////////////////////////*/

    // Reached through a DAC `DEAL_MESSAGE` proposal. Returning false makes the
    // kernel revert with MessageNotAccepted, so unknown kinds are never silently
    // accepted. Like proposals, each kind is a typed action with a fixed target.
    function _onMessageDeal(bytes4 kind, bytes calldata data) internal override returns (bool) {
        // A deal that has ended manages nothing, but its holders' rewards go on.
        if (status == Status.ENDED) return _onRewardsMessage(kind, data);
        if (status != Status.ACTIVE) return false;

        if (kind == BnkrDealMessage.CANCEL_PLAN) {
            _cancelPlan();
        } else if (kind == BnkrDealMessage.SET_MODE) {
            _setMode(abi.decode(data, (ModeConfig)));
        } else if (kind == BnkrDealMessage.TRANSFER_REBALANCER) {
            // With locked roles not even the DAC moves one out.
            if (rolesLocked) return false;
            _transferRebalancer(abi.decode(data, (address)));
        } else if (kind == BnkrDealMessage.SET_FEE_RECIPIENT) {
            if (rolesLocked) return false;
            _setFeeRecipient(abi.decode(data, (address)));
        } else {
            return _onRewardsMessage(kind, data);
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
    function _idleBalance(address token) internal view override returns (uint256) {
        if (token == vault) return 0;
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (token != address(USDC)) return balance;
        return balance > pendingInvestment ? balance - pendingInvestment : 0;
    }
}
