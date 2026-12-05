// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DealManagementProposal} from "dac-cloud/kernel/governance/DealManagementProposal.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IDealCellAdapter} from "dac-cloud/kernel/interfaces/IDealCellAdapter.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IndexHolderRewards, IndexHolderRewardsFactory} from "../rewards/IndexHolderRewards.sol";
import {BnkrProposalType, BnkrDealMessage, GovernanceTerms} from "../BnkrIndexTypes.sol";

/// @title BnkrRewardsDealBase
/// @notice What every deal of this module does with the money it earns.
///
///         Income is split in two. A governed share goes to the holders of the
///         token the deal is about (an index, or a token paired with one),
///         through a Merkle rewards contract this deal owns. The rest returns to
///         the DAC treasury through the DealCell, which is the only path an
///         evaluator counts as revenue.
///
///         The deal's share of unlocked rewards (the kernel's deal reward pool)
///         also goes to the holders.
///
///         It also holds what keeps a deal's staked agents from giving the
///         deal's roles away. A proposal that hands one to somebody else waits
///         `executionDelay` before it can be executed, which is the time the DAC
///         has to veto it; and a deal created with `lockRoles` has no such
///         proposal at all. Everything else the agents pass is executable at
///         once.
///
///         And it ends the agents' say when the deal ends. The kernel lets every
///         staker leave a closed deal with its stake, so whoever stayed, with
///         whatever stake, would be the whole quorum. A deal the kernel has
///         closed takes no new proposal, until the DAC appoints a liquidator
///         (the kernel's RECOVER_DEAL): the DAC's own messages are what runs it
///         in between.
abstract contract BnkrRewardsDealBase is Deal {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;
    uint16 public constant MAX_HOLDER_FEE_SHARE_BPS = 5_000;

    IndexHolderRewardsFactory public immutable REWARDS_FACTORY;

    /// The module factory that created this deal.
    address public moduleFactory;
    /// Merkle rewards for the holders. Whatever this deal sends there can only
    /// leave as holder claims; this deal publishes the epochs.
    IndexHolderRewards public rewards;
    /// Share of the deal's fee income that goes to the holders, in bps.
    uint16 public holderFeeShareBps;
    /// MainToken the evaluator credited to this deal and nobody has moved to the
    /// holders' budget yet.
    uint256 public pendingPool;
    /// Seconds a proposal that hands a role to somebody else waits after the vote that passed it.
    uint64 public executionDelay;
    /// True when neither the agents nor the DAC can move the deal's roles out.
    bool public rolesLocked;
    /// True once the DAC has appointed a liquidator for the closed deal.
    bool public recovering;

    event FeesClaimed(address indexed token, uint256 amount, uint256 toHolders, uint256 toTreasury);
    event RewardPoolAllocated(uint256 amount);
    event RewardPoolDistributed(uint256 amount);
    event RewardsFunded(address indexed token, uint256 amount);
    event EpochPublished(uint256 indexed epochId, bytes32 root);
    event EpochCancelled(uint256 indexed epochId);
    event HolderFeeShareSet(uint16 bps);

    error NothingToDo();
    error InsufficientIdleBalance();
    error InvalidExecutionDelay();
    error VetoRequired();
    error ExecutionWindowTooShort();
    error ExecutionDelayNotPassed(uint256 executableAt);
    error Vetoed();

    constructor(address rewardsFactory) {
        REWARDS_FACTORY = IndexHolderRewardsFactory(rewardsFactory);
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
        moduleFactory = _factory;
    }

    /// @notice The DAC this deal says it belongs to. A deal is what it claims to
    ///         be only if that DAC's DealManager lists it under `dealId`: check
    ///         that before handing anything to a deal.
    function dac() external view returns (address) {
        return dacCell;
    }

    /// @notice The deal's number in its DAC.
    function dealId() external view returns (uint256) {
        return id;
    }

    /*//////////////////////////////////////////////////////////////
                                  SETUP
    //////////////////////////////////////////////////////////////*/

    /// @dev Call from `_afterInitialize`: controlled addresses can only be
    ///      registered once the kernel has listed the deal.
    function _setUpRewards(address heldToken, uint16 feeShareBps, uint64 claimDelay)
        internal
        returns (IndexHolderRewards r)
    {
        require(feeShareBps <= MAX_HOLDER_FEE_SHARE_BPS, DACErrorsLib.ConfigMismatchParams());
        holderFeeShareBps = feeShareBps;

        // The rewards contract checks the challenge window's bounds itself.
        r = IndexHolderRewards(REWARDS_FACTORY.deploy(heldToken, claimDelay));
        rewards = r;
        // Controlled: MainToken waiting to be claimed must not count as votable supply.
        _registerRelatedContract(address(r), bytes32("HOLDER_REWARDS"), true, false);
    }

    /// @dev Call from `_afterInitialize`, with the voting config the kernel passes there.
    function _setUpGovernance(GovernanceTerms memory terms, VotingConfig calldata voting, bool vetoEnabled) internal {
        // The wait is the DAC's time to veto a handover, and the kernel lets the
        // DAC veto only in a deal created with `vetoEnabled`. Without it the
        // wait would protect nothing, so such a deal has to lock its roles.
        require(terms.lockRoles || vetoEnabled, VetoRequired());
        // The kernel lets a passed proposal be executed for a limited time. The
        // wait has to fit well inside it, or proposals would expire unexecuted.
        // With locked roles no proposal waits, and the term says nothing.
        require(
            terms.lockRoles
                || (terms.executionDelay > 0 && uint256(terms.executionDelay) * 2 <= voting.executionValidityDuration),
            InvalidExecutionDelay()
        );
        executionDelay = terms.executionDelay;
        rolesLocked = terms.lockRoles;
    }

    /*//////////////////////////////////////////////////////////////
                        WHO PROPOSES, AND UNTIL WHEN
    //////////////////////////////////////////////////////////////*/

    /// @dev Call first in `_beforeCreateProposal`, which the kernel runs for
    ///      every proposal, its own kinds included. Proposals made before the
    ///      close keep their electorate, the stake as it stood when they were
    ///      made, and stay executable; only new ones are refused.
    function _requireNotClosed() internal view {
        require(recovering || !IDealCell(dealCell).isClosed(), DACErrorsLib.DealIsClosed());
    }

    // The kernel's call when the DAC puts a liquidator in charge of a closed
    // deal: from here on there is somebody to answer for its proposals again.
    function _beforeRecovery(address, uint256) internal override {
        recovering = true;
    }

    /*//////////////////////////////////////////////////////////////
                              THE DAC'S VETO
    //////////////////////////////////////////////////////////////*/

    // A challenge the DAC voted through stops the proposal for good. The kernel
    // holds a challenged proposal only until the challenge is executed, or
    // until the time to execute it has run out: left unexecuted for that long,
    // an approved veto would lapse and the proposal go through after all, with
    // its one challenge spent. Here the DAC's vote is what counts, whether or
    // not anybody went on to execute it. The kernel runs this for a proposal
    // of any kind, its own included, once it has found it executable.
    function _beforeExecuteProposal(uint256 proposalId) internal override {
        address challenge = DealManagementProposal(getProposal(proposalId)).dacChallengeProposal();
        require(challenge == address(0) || !IVoting(challenge).outcome(), Vetoed());
    }

    /*//////////////////////////////////////////////////////////////
                          THE WAIT BEFORE EXECUTION
    //////////////////////////////////////////////////////////////*/

    /// @dev Only what cannot be undone waits: handing a role, or the fee proxy,
    ///      to somebody else. Managing the index and the rewards is executable
    ///      as soon as it has passed, as the kernel has it; a later proposal or
    ///      the DAC can put any of that right.
    function _waits(bytes4 typ) internal pure returns (bool) {
        return typ == BnkrProposalType.SET_FEE_RECIPIENT || typ == BnkrProposalType.TRANSFER_REBALANCER
            || typ == BnkrProposalType.TRANSFER_PROXY;
    }

    // The agents can change the deal's voting config, and with it how long a
    // passed proposal stays executable. A proposal that would expire before its
    // wait is over is refused when it is made, not left to die after the vote.
    function _afterCreateProposal(uint256 proposalId, ProposalParams calldata params) internal override {
        if (!_waits(params.typ)) return;
        require(
            DealManagementProposal(getProposal(proposalId)).executionValidityDuration() >= uint256(executionDelay) * 2,
            ExecutionWindowTooShort()
        );
    }

    /// @dev Call first in `_executeModuleManagementProposal`. The kernel has
    ///      already checked that the proposal passed; a revert here undoes that
    ///      bookkeeping too, so the proposal stays executable once its time comes.
    ///      The wait runs from the vote that passed the proposal, which is when
    ///      the kernel resolves it.
    function _requireWaited(DealManagementProposal proposal, bytes4 typ) internal view {
        if (!_waits(typ)) return;
        uint256 executableAt = proposal.resolutionTime() + executionDelay;
        require(block.timestamp >= executableAt, ExecutionDelayNotPassed(executableAt));
    }

    /*//////////////////////////////////////////////////////////////
                                  INCOME
    //////////////////////////////////////////////////////////////*/

    /// @dev Sends the holders their share of `amount` and returns what is left.
    function _shareWithHolders(address token, uint256 amount) internal returns (uint256 rest) {
        uint256 toHolders = amount * holderFeeShareBps / BPS;
        if (toHolders > 0) IERC20(token).safeTransfer(address(rewards), toHolders);
        return amount - toHolders;
    }

    function _returnToTreasury(address token, uint256 amount) internal {
        if (amount == 0) return;
        IERC20(token).forceApprove(dealCell, amount);
        IDealCellAdapter(dealCell).transferCapital(token, amount);
    }

    /*//////////////////////////////////////////////////////////////
                      PERFORMANCE REWARDS FOR HOLDERS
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
                      PROPOSAL TYPES EVERY DEAL SHARES
    //////////////////////////////////////////////////////////////*/

    function _isRewardsProposal(bytes4 typ) internal pure returns (bool) {
        return typ == BnkrProposalType.SET_HOLDER_FEE_SHARE || typ == BnkrProposalType.PUBLISH_EPOCH
            || typ == BnkrProposalType.CANCEL_EPOCH || typ == BnkrProposalType.FUND_REWARDS;
    }

    /// @dev Rejects what cannot work before anybody votes on it.
    function _checkRewardsProposal(ProposalParams calldata params) internal view {
        bytes4 typ = params.typ;
        if (typ == BnkrProposalType.SET_HOLDER_FEE_SHARE) {
            require(uint256(params.i) <= MAX_HOLDER_FEE_SHARE_BPS, DACErrorsLib.NotAllowed());
        } else if (typ == BnkrProposalType.PUBLISH_EPOCH) {
            (bytes32 root, uint64 fromBlock, uint64 toBlock, address[] memory tokens, uint256[] memory totals,) =
                abi.decode(params.data, (bytes32, uint64, uint64, address[], uint256[], string));
            rewards.checkEpoch(root, fromBlock, toBlock, tokens, totals);
        } else if (typ == BnkrProposalType.FUND_REWARDS) {
            require(
                uint256(params.i) > 0 && _idleBalance(params.target) >= uint256(params.i), InsufficientIdleBalance()
            );
        }
    }

    /// @return handled false when `typ` is not one of the shared types
    function _executeRewardsProposal(bytes4 typ, DealManagementProposal proposal) internal returns (bool handled) {
        if (typ == BnkrProposalType.SET_HOLDER_FEE_SHARE) {
            uint256 bps = uint256(proposal.i());
            require(bps <= MAX_HOLDER_FEE_SHARE_BPS, DACErrorsLib.NotAllowed());
            holderFeeShareBps = uint16(bps);
            emit HolderFeeShareSet(uint16(bps));
        } else if (typ == BnkrProposalType.PUBLISH_EPOCH) {
            _publishEpoch(proposal.data());
        } else if (typ == BnkrProposalType.CANCEL_EPOCH) {
            _cancelEpoch(uint256(proposal.i()));
        } else if (typ == BnkrProposalType.FUND_REWARDS) {
            address token = proposal.target();
            uint256 amount = uint256(proposal.i());
            require(_idleBalance(token) >= amount, InsufficientIdleBalance());
            IERC20(token).safeTransfer(address(rewards), amount);
            emit RewardsFunded(token, amount);
        } else {
            return false;
        }
        return true;
    }

    /// @dev The DAC's own levers over holder rewards, for `_onMessageDeal`.
    ///      Publishing this way needs no staked agent: once the kernel has
    ///      closed a deal its agents may all leave, while its income, and with
    ///      it the holders' budget, keeps coming.
    /// @return handled false when `kind` is not one of the shared kinds
    function _onRewardsMessage(bytes4 kind, bytes calldata data) internal returns (bool handled) {
        if (kind == BnkrDealMessage.CANCEL_EPOCH) {
            _cancelEpoch(abi.decode(data, (uint256)));
        } else if (kind == BnkrDealMessage.PUBLISH_EPOCH) {
            _publishEpoch(data);
        } else {
            return false;
        }
        return true;
    }

    /// @dev `data` is what a PUBLISH_EPOCH proposal carries.
    function _publishEpoch(bytes memory data) internal {
        (
            bytes32 root,
            uint64 fromBlock,
            uint64 toBlock,
            address[] memory tokens,
            uint256[] memory totals,
            string memory uri
        ) = abi.decode(data, (bytes32, uint64, uint64, address[], uint256[], string));
        emit EpochPublished(rewards.publishEpoch(root, fromBlock, toBlock, tokens, totals, uri), root);
    }

    /// @dev Only inside the epoch's challenge window; the rewards contract enforces it.
    function _cancelEpoch(uint256 epochId) internal {
        rewards.cancelEpoch(epochId);
        emit EpochCancelled(epochId);
    }

    /// @dev What a FUND_REWARDS proposal may spend of `token`.
    function _idleBalance(address token) internal view virtual returns (uint256) {
        return IERC20(token).balanceOf(address(this));
    }
}
