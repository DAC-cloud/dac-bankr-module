// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IDACCell} from "dac-cloud/interfaces/IDACCell.sol";
import {IDealManager} from "dac-cloud/interfaces/IDealManager.sol";
import {IDealManagerAdapter} from "dac-cloud/kernel/interfaces/IDealManagerAdapter.sol";
import {DealState} from "dac-cloud/kernel/interfaces/Structs.sol";
import {PoolKey} from "../bankr/IBankr.sol";
import {IDopplerFees, IDopplerToken, DopplerPool} from "../bankr/IDoppler.sol";

/// @title BnkrFeeProxy
/// @notice Stands in for a DAC that does not exist yet when a token launches.
///
///         A Bankr launch names one address that earns the creator's trading
///         fees and receives the vested allocation, and the vesting can never
///         be moved to another address afterwards. A community's DAC, however,
///         is created on a token that is already live. So the creator deploys
///         this proxy first and launches the token with the proxy as the fee
///         recipient. The proxy keeps nothing: whatever it earns it passes to
///         its owner, and it tells fees from vested tokens, because a deal
///         treats the two differently.
///
///           1. The creator owns the proxy and is paid everything.
///           2. The creator names a DAC with `allow`.
///           3. A deal of that DAC, made by this module, calls `attach` while
///              the DAC approves it, and becomes the owner for good.
///
///         For a token that was launched to somebody's own account, the fee
///         rights can be moved here (Doppler's `updateBeneficiary`), and the
///         vested tokens can be passed on by a token allowance: see `pullVested`.
contract BnkrFeeProxy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    IDopplerFees public immutable FEES;
    /// The module factory that created this proxy. Only its deals may attach.
    address public immutable MODULE;

    /// Receives everything this proxy earns.
    address public owner;
    /// The DAC the owner agreed to hand the proxy to. Zero when none.
    address public allowedDac;
    /// True once a deal has taken the proxy over.
    bool public attached;
    /// token => vested tokens already passed on, by the token's own count of
    /// what it released to this proxy.
    mapping(address => uint256) public vestedForwarded;

    event OwnershipTransferred(address indexed from, address indexed to);
    event DacAllowed(address indexed dac);
    event Attached(address indexed dac, uint256 indexed dealId, address indexed deal);
    event Collected(address indexed token, address indexed quote, uint256 quoteFees, uint256 tokenFees, uint256 vested);
    event VestedPulled(address indexed token, address indexed recipient, uint256 amount);

    error NotOwner();
    error AlreadyAttached();
    error NotADealOfTheAllowedDac();
    error ZeroAddress();
    error UnknownToken();
    error AllowanceTooLarge();

    constructor(IDopplerFees fees, address creator) {
        require(creator != address(0), ZeroAddress());
        FEES = fees;
        MODULE = msg.sender;
        owner = creator;
        emit OwnershipTransferred(address(0), creator);
    }

    /// Doppler pays fees of a pool quoted in ETH as plain ETH.
    receive() external payable {}

    modifier onlyOwner() {
        require(msg.sender == owner, NotOwner());
        _;
    }

    /// While the creator owns the proxy anybody may trigger a payout. A deal
    /// has to do it itself: it splits what arrives during its own call, and
    /// money pushed to it at any other time would bypass that split.
    modifier ownerOnceAttached() {
        require(!attached || msg.sender == owner, NotOwner());
        _;
    }

    /*//////////////////////////////////////////////////////////////
                               OWNERSHIP
    //////////////////////////////////////////////////////////////*/

    /// @notice Names the DAC that may take this proxy over. Zero withdraws the
    ///         offer. Nothing changes hands until a deal of that DAC attaches.
    function allow(address dac) external onlyOwner {
        require(!attached, AlreadyAttached());
        allowedDac = dac;
        emit DacAllowed(dac);
    }

    /// @notice Makes the calling deal the owner. The deal must be listed in the
    ///         allowed DAC and must have been created by this proxy's module.
    /// @dev A DAC's DealManager lists only deals of modules the DAC approved, so
    ///      both facts come from the DAC's own records. This module's deals call
    ///      this from inside the DAC's approval and nowhere else, so a deal that
    ///      the DAC has not approved never owns the proxy.
    function attach(uint256 dealId) external {
        require(!attached, AlreadyAttached());
        address dac = allowedDac;
        require(dac != address(0), NotADealOfTheAllowedDac());

        address dealManager = IDACCell(dac).getDealManager();
        address cell = IDealManager(dealManager).deals(dealId);
        require(cell != address(0), NotADealOfTheAllowedDac());
        DealState memory s = IDealManagerAdapter(dealManager).state(cell);
        require(s.deal == msg.sender && address(s.module) == MODULE, NotADealOfTheAllowedDac());

        attached = true;
        emit Attached(dac, dealId, msg.sender);
        _setOwner(msg.sender);
    }

    /// @notice Hands the proxy to another address. Before a DAC attaches this is
    ///         the creator's to use; afterwards only the owning deal can, by
    ///         governance.
    function transferOwnership(address to) external onlyOwner {
        require(to != address(0), ZeroAddress());
        _setOwner(to);
    }

    function _setOwner(address to) internal {
        emit OwnershipTransferred(owner, to);
        owner = to;
    }

    /*//////////////////////////////////////////////////////////////
                                 INCOME
    //////////////////////////////////////////////////////////////*/

    /// @notice Claims this proxy's share of `token`'s trading fees and whatever
    ///         has vested to it, and forwards all of it to the owner.
    /// @return quote the token's pool is quoted in this currency (zero for ETH)
    /// @return quoteFees fees forwarded in the quote currency
    /// @return tokenFees fees forwarded in the token itself
    /// @return vested vested tokens released and forwarded
    function collect(address token)
        external
        nonReentrant
        ownerOnceAttached
        returns (address quote, uint256 quoteFees, uint256 tokenFees, uint256 vested)
    {
        (,,,,, PoolKey memory key,) = FEES.getState(token);
        require(key.hooks != address(0), UnknownToken());
        quote = key.currency0 == token ? key.currency1 : key.currency0;

        // Pays this proxy its share; Doppler pays nobody but the caller.
        FEES.collectFees(DopplerPool.id(key));

        vested = _releaseVested(token);

        // Whatever else the proxy holds of the token is fees.
        tokenFees = _forward(token) - vested;
        quoteFees = _forward(quote);

        emit Collected(token, quote, quoteFees, tokenFees, vested);
    }

    /// @notice For a token launched to somebody's own account. Releases that
    ///         account's vested tokens and moves them to the owner with the
    ///         allowance the account gave this proxy.
    ///
    ///         The account approves this proxy for exactly what is still locked.
    ///         From then on the allowance is the ledger: what it exceeds the
    ///         locked amount by has been released and not yet passed on. The
    ///         account can withdraw the allowance at any time; `vestingCover`
    ///         shows what is left uncovered.
    function pullVested(address token, address recipient)
        external
        nonReentrant
        ownerOnceAttached
        returns (uint256 amount)
    {
        IDopplerToken t = IDopplerToken(token);
        if (t.computeAvailableVestedAmount(recipient, 0) > 0) t.releaseFor(recipient, 0, 0);

        (, uint256 allowance, uint256 pullable) = vestingCover(token, recipient);
        // More than the whole allocation was never committed; refuse rather than
        // reach into the account's other holdings.
        (uint256 total,) = t.vestingOf(recipient, 0);
        require(allowance <= total, AllowanceTooLarge());

        amount = pullable;
        if (amount > 0) {
            IERC20(token).safeTransferFrom(recipient, owner, amount);
            emit VestedPulled(token, recipient, amount);
        }
    }

    /// @notice Where a recipient's allowance stands.
    /// @return locked vested allocation not released yet
    /// @return allowance what the recipient lets this proxy move
    /// @return pullable released tokens this proxy can move right now
    function vestingCover(address token, address recipient)
        public
        view
        returns (uint256 locked, uint256 allowance, uint256 pullable)
    {
        (uint256 total, uint256 released) = IDopplerToken(token).vestingOf(recipient, 0);
        locked = total - released;
        allowance = IERC20(token).allowance(recipient, address(this));
        if (allowance > locked) {
            pullable = allowance - locked;
            uint256 held = IERC20(token).balanceOf(recipient);
            if (held < pullable) pullable = held;
        }
    }

    /// @dev Anybody can make the token release to this proxy at any moment, so
    ///      "vested" is read from the token's own ledger, never from what
    ///      happens to be releasable during this call.
    function _releaseVested(address token) internal returns (uint256 vested) {
        IDopplerToken t = IDopplerToken(token);
        // Not every token has a vested allocation, or this way of releasing it.
        try t.computeAvailableVestedAmount(address(this), 0) returns (uint256 available) {
            if (available > 0) t.releaseFor(address(this), 0, 0);
            (, uint256 released) = t.vestingOf(address(this), 0);
            vested = released - vestedForwarded[token];
            vestedForwarded[token] = released;
        } catch {}
    }

    function _forward(address currency) internal returns (uint256 amount) {
        address to = owner;
        if (currency == address(0)) {
            amount = address(this).balance;
            if (amount > 0) {
                (bool ok,) = to.call{value: amount}("");
                require(ok);
            }
        } else {
            amount = IERC20(currency).balanceOf(address(this));
            if (amount > 0) IERC20(currency).safeTransfer(to, amount);
        }
    }
}
