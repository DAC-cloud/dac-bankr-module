// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DealManagementProposal} from "dac-cloud/kernel/governance/DealManagementProposal.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IDealCellAdapter} from "dac-cloud/kernel/interfaces/IDealCellAdapter.sol";
import {ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IndexHolderRewards, IndexHolderRewardsFactory} from "../rewards/IndexHolderRewards.sol";
import {BnkrProposalType, BnkrDealMessage} from "../BnkrIndexTypes.sol";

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

    event FeesClaimed(address indexed token, uint256 amount, uint256 toHolders, uint256 toTreasury);
    event RewardPoolAllocated(uint256 amount);
    event RewardPoolDistributed(uint256 amount);
    event RewardsFunded(address indexed token, uint256 amount);
    event EpochPublished(uint256 indexed epochId, bytes32 root);
    event EpochCancelled(uint256 indexed epochId);
    event HolderFeeShareSet(uint16 bps);

    error NothingToDo();
    error InsufficientIdleBalance();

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

    /// @notice The DAC this deal belongs to.
    function dac() external view returns (address) {
        return dacCell;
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
