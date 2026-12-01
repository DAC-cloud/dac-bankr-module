// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {DealManagementProposal} from "dac-cloud/kernel/governance/DealManagementProposal.sol";
import {DealParams, ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {BnkrFeeProxy} from "../token/BnkrFeeProxy.sol";
import {GovernanceTerms, BnkrProposalType, BnkrDealMessage} from "../BnkrIndexTypes.sol";
import {BnkrRewardsDealBase} from "./BnkrRewardsDealBase.sol";

interface IFeeProxyRegistry {
    function isFeeProxy(address proxy) external view returns (bool);
}

interface IWrappedMainToken {
    function underlying() external view returns (address);
    function wrap(uint256 amount) external returns (uint256 wrappedAmount);
}

/// @title BnkrTokenDealBase
/// @notice Brings a Bankr token's creator income under DAC governance: the
///         creator's share of the trading fees, and the vested allocation.
///
///         The income sits behind a fee proxy (`BnkrFeeProxy`) whose owner named
///         this DAC. The deal takes the proxy over in the same transaction in
///         which the DAC approves it, and only if the proxy then holds what the
///         terms promised. Before that nothing has moved, so a deal the DAC
///         turns down leaves nothing to undo.
///
///         What the deal earns:
///           trading fees   paid in the token and in the currency its pool is
///                          quoted in. A governed share goes to the token's
///                          holders; the rest goes to the DAC treasury.
///           vested tokens  all of them go to the DAC treasury.
///
///         When the DAC's main token wraps this token (a DAC created on the
///         token itself), the treasury's part of the token is wrapped first: in
///         such a DAC the wrapped token is what agent rewards are paid from.
///
///         How the proxy leaves again. The DAC can hand it on, to a deal that
///         follows or to anybody, and so can the deal's agents, whose proposal
///         waits the deal's execution delay first. A deal created with
///         `lockRoles` cannot: it keeps the proxy for as long as it runs, and
///         once the kernel has closed it the proxy goes back to whoever held
///         it before (`reclaim`): to its creator as good as new, or to the
///         earlier deal the DAC took it from, still taken over. A deal that was
///         given the proxy and never approved gives it back the same way.
///
///         Bankr has launched tokens through two sets of contracts: Doppler's
///         (`BnkrTokenDeal`) and its own (`BnkrTokenV4Deal`). Everything above
///         is the same for both; what differs is which tokens a deal takes and
///         how it tells, which each kind says in `_bindLaunch` and
///         `_requireLaunch`. The proxy reads the fees and the vesting of
///         either kind.
abstract contract BnkrTokenDealBase is BnkrRewardsDealBase {
    using SafeERC20 for IERC20;

    /// PENDING and ACTIVE as for any deal. RECLAIMED: handed the proxy without
    /// being approved, and gave it back; it can never activate. ENDED: created
    /// with `lockRoles`, closed by the kernel, and the proxy released to whoever
    /// held it before. An ended deal earns nothing more, but still answers for
    /// the holders' rewards: what it earned to the last has to be paid out, and
    /// an epoch must stay cancellable through its challenge window.
    enum Status {
        PENDING,
        ACTIVE,
        RECLAIMED,
        ENDED
    }

    uint256 internal constant WAD = 1e18;

    /// What every token deal's terms say, whatever kind of launch the token is of.
    struct TokenTerms {
        address token;
        address proxy;
        uint256 feeShare;
        address vestingRecipient;
        uint256 vestingLocked;
        uint16 holderFeeShareBps;
        uint64 claimDelay;
        GovernanceTerms governance;
    }

    /// The token whose creator income this deal takes. Its holders are the ones `rewards` pays.
    address public token;
    BnkrFeeProxy public proxy;
    /// Least share of the token's creator fees the proxy must hold (1e18 = all).
    uint256 public feeShare;
    address public vestingRecipient;
    uint256 public vestingLocked;
    /// True when the DAC's main token is this token, wrapped.
    bool public mainTokenWrapsToken;
    Status public status;
    /// Who held the proxy before this deal took it. A deal with locked roles
    /// gives it back there when it ends.
    address public handoverFrom;
    /// True when this deal took the proxy over itself, from an owner who had
    /// named the DAC. False when the DAC handed it a proxy that an earlier deal
    /// had taken over already.
    bool public tookOver;

    event TokenBound(address indexed token, address indexed proxy, address indexed rewards);
    event Activated(address indexed token, address indexed proxy);
    event VestedClaimed(uint256 amount);
    event VestedPullFailed(address indexed vestingRecipient);
    event ProxyTransferred(address indexed to);
    event Reclaimed(address indexed to);

    error NotAFeeProxy();
    error PairMismatch();
    error TakeoverAllowed();
    error FeeShareMissing();
    error VestingMissing();
    error VestingNotCovered();
    error ProxyNotOwned();
    error ProxyNotAttached();

    constructor(address rewardsFactory) BnkrRewardsDealBase(rewardsFactory) {}

    /// @notice The DAC's main token when it is this token, wrapped; zero
    ///         otherwise. Whoever works out holder rewards counts a balance of
    ///         it as a balance of the token: wrapping to vote must not cost a
    ///         holder their rewards.
    function wrappedToken() external view returns (address) {
        return mainTokenWrapsToken ? mainTokenAddr : address(0);
    }

    /*//////////////////////////////////////////////////////////////
                               DEAL CREATION
    //////////////////////////////////////////////////////////////*/

    function _beforeInitialize(DealParams calldata params, VotingConfig calldata) internal pure override {
        // The deal brings income in; it has no use for DAC capital.
        require(params.fundingAmount == 0, DACErrorsLib.ConfigMismatchParams());
    }

    function _afterInitialize(DealParams calldata params, VotingConfig calldata voting) internal override {
        // The kind of launch decodes its own terms and checks the token is one of its.
        TokenTerms memory c = _bindLaunch(params.dealConfig);
        _setUpGovernance(c.governance, voting, params.vetoEnabled);

        // Only a proxy this module made: its code is what guarantees that the
        // previous owner keeps no way back in.
        require(IFeeProxyRegistry(moduleFactory).isFeeProxy(c.proxy), NotAFeeProxy());
        require(c.feeShare > 0 && c.feeShare <= WAD, DACErrorsLib.ConfigMismatchParams());

        token = c.token;
        proxy = BnkrFeeProxy(payable(c.proxy));
        feeShare = c.feeShare;
        vestingRecipient = c.vestingRecipient;
        vestingLocked = c.vestingLocked;
        // Terms that cannot be met, or a token without this vesting ledger, must
        // fail here, before anybody votes.
        _requireUnvested();

        // A native DAC's main token has no `underlying`, hence the try.
        try IWrappedMainToken(mainTokenAddr).underlying() returns (address underlying) {
            mainTokenWrapsToken = underlying == c.token;
        } catch {}

        address r = address(_setUpRewards(c.token, c.holderFeeShareBps, c.claimDelay));

        managedEntity = c.token;
        _registerRelatedContract(c.token, bytes32("TOKEN"), false, true);
        _registerRelatedContract(c.proxy, bytes32("FEE_PROXY"), false, true);
        // Controlled: main token passing through here on its way to the treasury
        // must not count as votable supply, nor be delegated.
        _registerRelatedContract(address(this), bytes32("TOKEN_DEAL"), true, false);

        emit TokenBound(c.token, c.proxy, r);
    }

    /// @dev Decodes the deal's terms, which each kind of launch states in a
    ///      struct of its own, keeps what is its own of them, and reverts unless
    ///      the token is a launch of its kind that the terms describe.
    function _bindLaunch(bytes calldata dealConfig) internal virtual returns (TokenTerms memory);

    /// @dev Reverts unless the token is still a launch the deal takes. Checked
    ///      again at activation: the DAC votes for days.
    function _requireLaunch() internal view virtual;

    /*//////////////////////////////////////////////////////////////
                                ACTIVATION
    //////////////////////////////////////////////////////////////*/

    // The kernel creates the approval proposal exactly once, so everything here
    // is a plain state check: nothing that depends on prices can revert it.
    function _beforeApprove(uint256 trancheId) internal override {
        if (trancheId != 0) return;
        require(status == Status.PENDING, DACErrorsLib.NotAllowed());
        status = Status.ACTIVE;

        // Reverts unless the proxy's owner named this DAC. A deal that follows
        // an earlier one is handed the proxy by the DAC and owns it already.
        if (proxy.owner() != address(this)) {
            proxy.attach(id);
            tookOver = true;
        }
        // Attached, the proxy pays out only when this deal asks. One that was
        // handed over without attaching would let anybody push income here
        // outside `claim`, past the split.
        require(proxy.attached(), ProxyNotAttached());
        handoverFrom = proxy.previousOwner();

        _requireLaunch();
        require(proxy.feeShareOf(token) >= feeShare, FeeShareMissing());

        (address holder, uint256 total) = _requireUnvested();
        if (holder != address(0) && holder != address(proxy)) {
            // The account still holds the vesting; its allowance to the proxy has
            // to cover all that is unreleased, and no more than was ever allocated.
            (uint256 locked, uint256 allowance,) = proxy.vestingCover(token, holder);
            require(allowance >= locked && allowance <= total, VestingNotCovered());
        }

        emit Activated(token, address(proxy));
    }

    /// @dev Reverts unless at least `vestingLocked` of the allocation has not
    ///      vested yet. That amount depends on time alone. Anybody can release
    ///      what has vested, so counting what is merely unreleased would let
    ///      anybody fail the check for the DAC.
    /// @return holder whose allocation the terms are about: the proxy, or the
    ///         account on the allowance route; zero when the terms are about
    ///         the fees alone, which any token can meet
    /// @return total the size of that allocation
    function _requireUnvested() internal view returns (address holder, uint256 total) {
        address recipient = vestingRecipient;
        if (vestingLocked == 0 && recipient == address(0)) return (address(0), 0);

        holder = recipient == address(0) ? address(proxy) : recipient;
        // The proxy reads the vesting wherever the launch keeps it.
        (uint256 t, uint256 released, uint256 available) = proxy.vestingOf(token, holder);
        total = t;
        uint256 unvested = total - released - available;
        require(unvested >= vestingLocked, VestingMissing());
    }

    /*//////////////////////////////////////////////////////////////
                                  INCOME
    //////////////////////////////////////////////////////////////*/

    /// @notice Collects the trading fees and the vested tokens the proxy is owed
    ///         and passes them on. Anyone may call it: every destination is fixed.
    function claim() external nonReentrant {
        require(status == Status.ACTIVE, DACErrorsLib.NotAllowed());
        BnkrFeeProxy p = proxy;
        // Once the DAC has handed the proxy on, its income is no longer this deal's.
        require(p.owner() == address(this), ProxyNotOwned());
        _claim(p);
    }

    function _claim(BnkrFeeProxy p) internal {
        (address quote, uint256 quoteFees, uint256 tokenFees, uint256 vested) = p.collect(token);

        address recipient = vestingRecipient;
        if (recipient != address(0)) {
            // That account keeps its keys. Whatever it does to its allowance or
            // its tokens can hold back the vested tokens, never the fees.
            try p.pullVested(token, recipient) returns (uint256 pulled) {
                vested += pulled;
            } catch {
                emit VestedPullFailed(recipient);
            }
        }

        _distribute(quote, quoteFees, 0);
        _distribute(token, tokenFees, vested);
        if (vested > 0) emit VestedClaimed(vested);
    }

    /// @dev `fees` are shared with the holders; `vested` goes to the treasury whole.
    function _distribute(address currency, uint256 fees, uint256 vested) internal {
        if (fees == 0 && vested == 0) return;

        uint256 feesToTreasury = _shareWithHolders(currency, fees);
        uint256 toTreasury = feesToTreasury + vested;
        if (currency == token && mainTokenWrapsToken && toTreasury > 0) {
            IERC20(currency).forceApprove(mainTokenAddr, toTreasury);
            _returnToTreasury(mainTokenAddr, IWrappedMainToken(mainTokenAddr).wrap(toTreasury));
        } else {
            _returnToTreasury(currency, toTreasury);
        }

        if (fees > 0) emit FeesClaimed(currency, fees, fees - feesToTreasury, feesToTreasury);
    }

    /*//////////////////////////////////////////////////////////////
                               THE WAY BACK
    //////////////////////////////////////////////////////////////*/

    /// @notice Gives the proxy back to whoever held it before. The destination
    ///         is fixed, so anyone may trigger it when the time has come.
    ///
    ///         A deal that was handed the proxy and is not active: the party
    ///         that handed it over, at any time; anyone, once the approval
    ///         deadline has passed. Such a deal can never activate afterwards.
    ///
    ///         A deal created with `lockRoles`: anyone, once the kernel has
    ///         closed it. Such a deal cannot hand the proxy to anybody else, so
    ///         this is where it goes when the deal ends.
    function reclaim() external nonReentrant {
        BnkrFeeProxy p = proxy;
        require(p.owner() == address(this), ProxyNotOwned());

        address to;
        if (status == Status.PENDING) {
            to = p.previousOwner();
            require(
                msg.sender == to || block.timestamp > IDealCell(dealCell).approveDeadline(),
                DACErrorsLib.NotAuthorized()
            );
            status = Status.RECLAIMED;
            p.transferOwnership(to);
        } else {
            require(status == Status.ACTIVE && rolesLocked && IDealCell(dealCell).isClosed(), DACErrorsLib.NotAllowed());
            to = handoverFrom;
            // What the token earned while the deal ran is the DAC's and its holders'.
            _claim(p);
            status = Status.ENDED;
            if (tookOver) {
                // Free of the takeover: its owner can name another DAC, as with a new proxy.
                p.release(to);
            } else {
                // It came from an earlier deal and goes back as it came, taken
                // over: that deal collects through its own `claim` again. Freed,
                // the proxy would pay out to it at anybody's call, past the
                // split, and no deal could ever take it over again.
                p.transferOwnership(to);
            }
        }
        emit Reclaimed(to);
    }

    /// @dev Handing the proxy on takes an active deal. The holders' rewards are
    ///      still run by one that has ended.
    function _requireOpenFor(bool rewards) internal view {
        require(status == Status.ACTIVE || (rewards && status == Status.ENDED), DACErrorsLib.NotAllowed());
    }

    /*//////////////////////////////////////////////////////////////
                          STAKED-AGENT GOVERNANCE
    //////////////////////////////////////////////////////////////*/

    function _isModuleProposal(bytes4 typ) internal view returns (bool) {
        // A deal with locked roles has no proposal that moves the proxy out.
        if (typ == BnkrProposalType.TRANSFER_PROXY) return !rolesLocked;
        return _isRewardsProposal(typ);
    }

    function _checkStackedAgentProposalSupported(ProposalParams calldata params) internal view override returns (bool) {
        return _isModuleProposal(params.typ);
    }

    function _beforeCreateProposal(ProposalParams calldata params) internal view override {
        _requireNotClosed();
        if (!_isModuleProposal(params.typ)) return;
        _requireOpenFor(_isRewardsProposal(params.typ));

        if (params.typ == BnkrProposalType.TRANSFER_PROXY) {
            require(params.target != address(0), DACErrorsLib.NotAllowed());
        } else {
            _checkRewardsProposal(params);
        }
    }

    function _executeModuleManagementProposal(DealManagementProposal proposal) internal override {
        bytes4 typ = proposal.typ();
        _requireOpenFor(_isRewardsProposal(typ));
        _requireWaited(proposal, typ);

        if (typ == BnkrProposalType.TRANSFER_PROXY) {
            _transferProxy(proposal.target());
        } else {
            require(_executeRewardsProposal(typ, proposal), DACErrorsLib.UnsupportedProposal());
        }
    }

    /*//////////////////////////////////////////////////////////////
                            DAC-LEVEL MESSAGES
    //////////////////////////////////////////////////////////////*/

    // Reached through a DAC `DEAL_MESSAGE` proposal; see BnkrIndexDealBase for
    // the pattern. Returning false makes the kernel reject the message.
    function _onMessageDeal(bytes4 kind, bytes calldata data) internal override returns (bool) {
        // A deal that has ended holds no proxy, but its holders' rewards go on.
        if (status == Status.ENDED) return _onRewardsMessage(kind, data);
        if (status != Status.ACTIVE) return false;

        if (kind == BnkrDealMessage.TRANSFER_PROXY) {
            // With locked roles not even the DAC moves the proxy out.
            if (rolesLocked) return false;
            _transferProxy(abi.decode(data, (address)));
            return true;
        }
        return _onRewardsMessage(kind, data);
    }

    /// @dev Hands the proxy, and with it all future income, to `to`: a deal that
    ///      follows this one, or anybody the DAC chooses.
    function _transferProxy(address to) internal {
        proxy.transferOwnership(to);
        emit ProxyTransferred(to);
    }
}
