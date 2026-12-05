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
import {IBankrLaunchFactory, IBankrFeeLedger, IBankrVestingEscrow, BankrBuckets} from "../bankr/IBankrLaunch.sol";

/// @title BnkrFeeProxy
/// @notice Stands in for a DAC that does not exist yet when a token launches.
///
///         A Bankr launch names the address that earns the creator's trading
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
///              the DAC approves it, and becomes the owner. From then on the
///              proxy moves only as that deal's terms allow: handed on by
///              governance, or, for a deal that cannot hand it on, released
///              back to the previous owner when the deal ends.
///
///         For a token that was launched to somebody's own account, the fee
///         rights can be moved here (`updateBeneficiary`, on Doppler's fee
///         contract or on Bankr's fee ledger), and the vested tokens can be
///         passed on by a token allowance: see `pullVested`.
///
///         Bankr has launched through two sets of contracts, and one proxy
///         serves a token of either: Doppler's, until the end of November
///         2026, and Bankr's own ("Launch v4", IBankrLaunch.sol) since. Which
///         one a token belongs to is read from the chain, token by token.
contract BnkrFeeProxy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// The overload of a Doppler token's `computeAvailableVestedAmount` that takes a schedule id.
    bytes4 internal constant AVAILABLE_VESTED = bytes4(keccak256("computeAvailableVestedAmount(address,uint256)"));
    /// Gas for asking a token whether it is a Doppler token with vesting. A
    /// Doppler token answers in a few thousand. Any other contract is asked
    /// too (a pool's quote, a token sent to the proxy), and a failed static
    /// call spends everything it was given: WETH's fallback, which deposits,
    /// would otherwise burn nearly the whole transaction's gas.
    uint256 internal constant VESTING_PROBE_GAS = 50_000;

    IDopplerFees public immutable FEES;
    /// Bankr's own launch factory, and its fee ledger. Zero on a chain without them.
    IBankrLaunchFactory public immutable LAUNCHES;
    IBankrFeeLedger public immutable LEDGER;
    /// The module factory that created this proxy. Only its deals may attach.
    address public immutable MODULE;

    /// Receives everything this proxy earns.
    address public owner;
    /// Who owned the proxy before the present owner: where a deal sends it back.
    address public previousOwner;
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
    event Released(address indexed to);
    event Collected(address indexed token, address indexed quote, uint256 quoteFees, uint256 tokenFees, uint256 vested);
    event FeesCollected(address indexed token, address indexed quote, uint256 quoteFees);
    event TokenCollected(address indexed token, uint256 tokenFees, uint256 vested);
    event VestedPulled(address indexed token, address indexed recipient, uint256 amount);
    event FeesNotCollected(address indexed token);

    error NotOwner();
    error AlreadyAttached();
    error NotADealOfTheAllowedDac();
    error ZeroAddress();
    error UnknownToken();
    error AllowanceTooLarge();
    error PaymentFailed();
    error InvalidOwner();

    constructor(IDopplerFees fees, IBankrLaunchFactory launches, address creator) {
        require(creator != address(0), ZeroAddress());
        FEES = fees;
        MODULE = msg.sender;
        owner = creator;
        emit OwnershipTransferred(address(0), creator);

        IBankrFeeLedger ledger;
        if (address(launches).code.length != 0) {
            ledger = IBankrFeeLedger(launches.ledger());
            // Bankr names a contract as a launch's fee recipient only once it
            // has restricted its claims: then nobody but the proxy itself has
            // its fees paid out, which is how a deal wants it anyway (see
            // `ownerOnceAttached`). The proxy collects for itself, so it never
            // needs a claim operator.
            ledger.setClaimRestricted(true);
        } else {
            launches = IBankrLaunchFactory(address(0));
        }
        LAUNCHES = launches;
        LEDGER = ledger;
    }

    /// Fees of a pool quoted in ETH are paid as plain ETH.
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
    function attach(uint256 dealId) external nonReentrant {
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
    /// @dev Not the way to hand the proxy to a DAC: use `allow`. A deal that was
    ///      given the proxy without attaching refuses to activate with it.
    function transferOwnership(address to) external onlyOwner {
        // An offer the previous owner made is not the new owner's offer.
        if (!attached && allowedDac != address(0)) {
            allowedDac = address(0);
            emit DacAllowed(address(0));
        }
        _handTo(to);
    }

    /// @notice Hands the proxy to `to` free of the takeover: the new owner can
    ///         name a DAC again, and anyone can trigger its payouts. This is how
    ///         a deal gives the proxy back when it ends.
    function release(address to) external onlyOwner {
        attached = false;
        allowedDac = address(0);
        emit Released(to);
        _handTo(to);
    }

    function _handTo(address to) internal {
        require(to != address(0), ZeroAddress());
        // Owned by itself the proxy would pay itself, for good.
        require(to != address(this), InvalidOwner());
        _setOwner(to);
    }

    function _setOwner(address to) internal {
        emit OwnershipTransferred(owner, to);
        previousOwner = owner;
        owner = to;
    }

    /*//////////////////////////////////////////////////////////////
                                 INCOME
    //////////////////////////////////////////////////////////////*/

    /// @notice Claims this proxy's share of `token`'s trading fees and whatever
    ///         has vested to it, and forwards all of it to the owner.
    /// @dev All or nothing. Where one of the two cannot be paid on (a quote
    ///      whose issuer has stopped it, say), `collectFees` and `collectToken`
    ///      do each alone.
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
        (quote, quoteFees) = _passOnFees(token);
        (tokenFees, vested) = _payOut(token);
        emit Collected(token, quote, quoteFees, tokenFees, vested);
    }

    /// @notice The fees alone: has the launch pay this proxy its share, and
    ///         forwards what it then holds of the quote currency to the owner.
    ///         A Doppler pool pays the token's side of its fees too; that stays
    ///         here until the token is passed on (`collectToken`).
    function collectFees(address token)
        external
        nonReentrant
        ownerOnceAttached
        returns (address quote, uint256 quoteFees)
    {
        (quote, quoteFees) = _passOnFees(token);
        emit FeesCollected(token, quote, quoteFees);
    }

    /// @notice The token alone: releases what has vested to this proxy and
    ///         forwards all it holds of the token to the owner. Nothing here
    ///         touches the quote currency or the launch's fee contracts.
    /// @return tokenFees what was forwarded beyond the vested part
    /// @return vested vested tokens released and forwarded
    function collectToken(address token)
        external
        nonReentrant
        ownerOnceAttached
        returns (uint256 tokenFees, uint256 vested)
    {
        (tokenFees, vested) = _payOut(token);
        emit TokenCollected(token, tokenFees, vested);
    }

    function _passOnFees(address token) internal returns (address quote, uint256 quoteFees) {
        quote = _collectFees(token);
        // The quote can itself be a launched token with an allocation vesting
        // here. It leaves by the same door, so its own count stays right; the
        // caller is told about `token`'s vesting only.
        (uint256 quoteOther, uint256 quoteVested) = _payOut(quote);
        quoteFees = quoteOther + quoteVested;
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
        // A Doppler token releases to the recipient at anybody's call. Bankr's
        // escrow lets only the recipient release its own: until it does, its
        // vested tokens stay where they are, and nothing here can move them.
        if (address(_escrowOf(token)) == address(0)) {
            (,, uint256 available) = vestingOf(token, recipient);
            if (available > 0) IDopplerToken(token).releaseFor(recipient, 0, 0);
        }

        (, uint256 allowance, uint256 pullable) = vestingCover(token, recipient);
        // More than the whole allocation was never committed; refuse rather than
        // reach into the account's other holdings.
        (uint256 total,,) = vestingOf(token, recipient);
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
        (uint256 total, uint256 released,) = vestingOf(token, recipient);
        locked = total - released;
        allowance = IERC20(token).allowance(recipient, address(this));
        if (allowance > locked) {
            pullable = allowance - locked;
            uint256 held = IERC20(token).balanceOf(recipient);
            if (held < pullable) pullable = held;
        }
    }

    /*//////////////////////////////////////////////////////////////
                        WHICH LAUNCH A TOKEN IS OF
    //////////////////////////////////////////////////////////////*/

    /// Launch kinds, as `launchOf` reports them.
    uint8 public constant LAUNCH_NONE = 0;
    uint8 public constant LAUNCH_DOPPLER = 1;
    uint8 public constant LAUNCH_BANKR = 2;

    /// @notice Where `token` was launched: Doppler or Bankr's own contracts,
    ///         and its pool.
    function launchOf(address token) public view returns (uint8 kind, bytes32 poolId, PoolKey memory key) {
        (,,,,, key,) = FEES.getState(token);
        if (key.hooks != address(0)) return (LAUNCH_DOPPLER, DopplerPool.id(key), key);
        if (address(LAUNCHES) != address(0)) {
            (poolId, key) = LAUNCHES.poolOf(token);
            if (key.hooks != address(0)) return (LAUNCH_BANKR, poolId, key);
        }
        return (LAUNCH_NONE, bytes32(0), key);
    }

    /// @notice The share of `token`'s creator fees this proxy holds; 1e18 is all
    ///         of them. On Doppler that is the share of the pool fee (a Bankr
    ///         creator's was 0.95e18); on Bankr's ledger it is the share of the
    ///         creators' bucket, which the launch splits between its fee
    ///         recipients, its launchpad's payees, its holders and auto-LP.
    function feeShareOf(address token) external view returns (uint256) {
        (uint8 kind, bytes32 poolId,) = launchOf(token);
        if (kind == LAUNCH_DOPPLER) return FEES.getShares(poolId, address(this));
        if (kind == LAUNCH_BANKR) return LEDGER.getShares(BankrBuckets.creatorId(poolId), address(this));
        return 0;
    }

    /// @notice A holder's vested allocation of `token`, wherever the launch keeps it.
    /// @return total all of it
    /// @return released what has left the vesting already
    /// @return available what has vested and could be released now
    function vestingOf(address token, address holder)
        public
        view
        returns (uint256 total, uint256 released, uint256 available)
    {
        IBankrVestingEscrow escrow = _escrowOf(token);
        if (address(escrow) != address(0)) {
            uint256[] memory ids = escrow.getScheduleIdsOf(holder);
            for (uint256 i = 0; i < ids.length; i++) {
                (, uint256 t, uint256 r,,, bool push) = escrow.scheduleOf(ids[i]);
                // A push schedule pays out by itself, at anybody's call: never a creator's.
                if (push) continue;
                total += t;
                released += r;
            }
            available = escrow.computeAvailableVestedAmount(holder);
            return (total, released, available);
        }
        // A Doppler token keeps its one schedule (id 0) itself. A token that
        // knows nothing of vesting has none, and cannot fail the call: neither
        // by not answering, nor by answering the first question by accident
        // (a fallback that returns a word) and not the second.
        (bool ok, bytes memory answer) =
            token.staticcall{gas: VESTING_PROBE_GAS}(abi.encodeWithSelector(AVAILABLE_VESTED, holder, uint256(0)));
        if (!ok || answer.length != 32) return (0, 0, 0);
        available = abi.decode(answer, (uint256));
        (ok, answer) = token.staticcall{gas: VESTING_PROBE_GAS}(abi.encodeCall(IDopplerToken.vestingOf, (holder, 0)));
        if (!ok || answer.length != 64) return (0, 0, 0);
        (total, released) = abi.decode(answer, (uint256, uint256));
    }

    function _escrowOf(address token) internal view returns (IBankrVestingEscrow) {
        if (address(LAUNCHES) == address(0)) return IBankrVestingEscrow(address(0));
        return IBankrVestingEscrow(LAUNCHES.vestingEscrowOf(token));
    }

    /// @dev Has the launch pay this proxy its fees, and returns the pool's other
    ///      currency. A payment that fails reverts: nothing is passed over in
    ///      silence. Whoever sends a transaction can make any payment fail
    ///      (Uniswap refuses one from inside an open unlock, for a start), and a
    ///      collection that went on without its fees would leave them here for
    ///      whoever owns the proxy next. The one thing that is no failure is a
    ///      Doppler pool that has left the locked state: Doppler pays such a
    ///      pool nothing more, for good, and there is nothing to ask for.
    function _collectFees(address token) internal returns (address quote) {
        (uint8 kind, bytes32 poolId, PoolKey memory key) = launchOf(token);
        require(kind != LAUNCH_NONE, UnknownToken());
        quote = key.currency0 == token ? key.currency1 : key.currency0;

        if (kind == LAUNCH_DOPPLER) {
            (,,,, uint8 poolStatus,,) = FEES.getState(token);
            if (poolStatus == DopplerPool.STATUS_LOCKED) FEES.collectFees(poolId);
            else emit FeesNotCollected(token);
            return quote;
        }

        // The creators' bucket, and the early-trading surplus where the
        // launchpad splits it: each only if this proxy has a share in it.
        _collectBucket(BankrBuckets.creatorId(poolId));
        _collectBucket(BankrBuckets.decayId(poolId));
        // What the ledger credited outside a bucket waits as a balance.
        address[] memory currencies = new address[](2);
        (currencies[0], currencies[1]) = (key.currency0, key.currency1);
        if (LEDGER.balances(address(this), currencies[0]) | LEDGER.balances(address(this), currencies[1]) != 0) {
            LEDGER.withdraw(new bytes32[](0), currencies);
        }
    }

    function _collectBucket(bytes32 bucketId) internal {
        if (LEDGER.getShares(bucketId, address(this)) != 0) LEDGER.collectFees(bucketId);
    }

    /// @dev The only way anything leaves this proxy: all it holds of `currency`
    ///      goes to the owner, and the vested part is told from the rest.
    ///      Because every exit passes through here, a token's vesting count
    ///      holds whichever pool's collection moves the tokens out.
    /// @return other what was sent beyond the vested part: fees, and anything
    ///         else that was sent to the proxy
    /// @return vested vested tokens sent
    function _payOut(address currency) internal returns (uint256 other, uint256 vested) {
        if (currency != address(0)) vested = _releaseVested(currency);
        uint256 sent = _forward(currency);
        // Never report more than was sent, whatever a token's ledger says.
        if (vested > sent) vested = sent;
        other = sent - vested;
    }

    /// @dev Anybody can make a Doppler token release to this proxy at any
    ///      moment, so "vested" is read from the launch's own ledger, never from
    ///      what happens to be releasable during this call.
    function _releaseVested(address token) internal returns (uint256 vested) {
        // A quote can be any token, and most know nothing of vesting: it has
        // none here, and cannot fail the collection.
        (uint256 total, uint256 released, uint256 available) = vestingOf(token, address(this));
        if (total == 0) return 0;
        if (available > 0) {
            IBankrVestingEscrow escrow = _escrowOf(token);
            if (address(escrow) != address(0)) escrow.release(available);
            else IDopplerToken(token).releaseFor(address(this), 0, 0);
            released += available;
        }
        uint256 forwarded = vestedForwarded[token];
        if (released > forwarded) {
            vested = released - forwarded;
            vestedForwarded[token] = released;
        }
    }

    function _forward(address currency) internal returns (uint256 amount) {
        address to = owner;
        if (currency == address(0)) {
            amount = address(this).balance;
            if (amount > 0) {
                (bool ok,) = to.call{value: amount}("");
                require(ok, PaymentFailed());
            }
        } else {
            amount = IERC20(currency).balanceOf(address(this));
            if (amount > 0) IERC20(currency).safeTransfer(to, amount);
        }
    }
}
