// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IEvaluator, IEvaluatorActivation} from "dac-cloud/interfaces/IEvaluator.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IDACCell} from "dac-cloud/interfaces/IDACCell.sol";
import {EvaluationResult} from "dac-cloud/interfaces/Structs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IIndexLens, IIndexVault} from "../bankr/IBankr.sol";
import {IndexPerformanceConfig} from "../BnkrIndexTypes.sol";

/// The one thing these evaluators ask of the deal: which index it manages.
interface IIndexDeal {
    function vault() external view returns (address);
}

/// @title IndexPerformanceEvaluator
/// @notice What the module's two index evaluators share. Each measures a level
///         against a start (1e18 = where it started) and unlocks the deal's
///         rewards along a curve between a hurdle and a target.
///
///         The level is read at the moment of an evaluation, and it only ever
///         adds: what a good moment unlocked stays unlocked. Whoever may ask
///         the kernel for an evaluation picks that moment. Until the deal's
///         evaluation deadline that is its stakers; after it, anybody in the
///         DAC. This is on purpose, and the curve is what keeps it honest: a
///         good moment unlocks much only if it was a good level.
///
///         The start is taken when the DAC approves the deal, through the
///         kernel's activation hook. Where the hook could not take it (the
///         index had no complete price in that block), the first complete
///         reading afterwards is the start, and anyone can ask for it.
///
///         Prices are Bankr's own, read through its lens: the ones the index
///         mints and redeems at. An evaluator adds no oracle to those, and is
///         worth exactly as much as they are.
abstract contract IndexPerformanceEvaluator is IEvaluator, IEvaluatorActivation {
    uint8 internal constant ACTION_CONVERT = 1;
    uint8 internal constant ACTION_CLOSE = 3;

    uint256 internal constant MAX_CURVE_TERMS = 8;
    /// Far above any curve that means something, far below what could overflow.
    int256 internal constant MAX_COEFFICIENT = 1e24;

    address public immutable dac;
    uint256 public immutable dealId;
    address public immutable cell;
    IIndexLens public immutable lens;

    /// Level at which unlocking begins, and at which everything is unlocked.
    uint256 public immutable hurdle;
    uint256 public immutable target;
    /// Share of the deal's rewards this evaluator unlocks in total (1e18 = all).
    uint256 public immutable rewardShare;
    /// Seconds after the DAC's approval from which an evaluation closes the deal. 0 = never.
    uint64 public immutable closeAfter;
    uint64 public immutable createdAt;

    int256[] internal _curve;

    /// The index the deal manages. Read from the deal when the start is taken.
    address public vault;
    /// When the start was taken. Zero until then.
    uint64 public startedAt;
    /// Share already handed to the kernel for unlocking.
    uint256 public unlocked;

    error InvalidConfig();
    error CannotStartNow();
    error IndexUnsettled();

    constructor(address dac_, uint256 dealId_, address cell_, IIndexLens lens_, IndexPerformanceConfig memory c) {
        require(
            c.hurdle > 0 && c.target > c.hurdle && c.rewardShare <= MathLib.SCALE && c.curve.length > 0
                && c.curve.length <= MAX_CURVE_TERMS,
            InvalidConfig()
        );
        for (uint256 i = 0; i < c.curve.length; i++) {
            require(c.curve[i] >= -MAX_COEFFICIENT && c.curve[i] <= MAX_COEFFICIENT, InvalidConfig());
        }

        dac = dac_;
        dealId = dealId_;
        cell = cell_;
        lens = lens_;
        hurdle = c.hurdle;
        target = c.target;
        rewardShare = c.rewardShare;
        closeAfter = c.closeAfter;
        createdAt = uint64(block.timestamp);
        _curve = c.curve;
    }

    /*//////////////////////////////////////////////////////////////
                               THE START
    //////////////////////////////////////////////////////////////*/

    /// @notice The kernel's call when the DAC approves the deal: the start is
    ///         taken here, with all the gas the approval carries. If it cannot
    ///         be (the index has no complete price in this block), the call
    ///         fails, the kernel reports it (`EvaluatorActivationSkipped`) and
    ///         approves the deal all the same; the start is then taken by
    ///         `start`. A start that failed for want of gas reverts the whole
    ///         approval instead: the kernel sees to that, and `_enoughGas` to
    ///         the calls made from here.
    function onDealActivated() external {
        require(msg.sender == IDACCell(dac).getDealManager(), DACErrorsLib.NotAuthorized());
        require(_tryStart(), CannotStartNow());
    }

    /// @notice Takes the start, where the approval could not: the index had no
    ///         complete price in that block. Anyone can call it once the deal
    ///         is approved: the first complete reading counts, whoever asks.
    function start() external {
        require(_tryStart(), CannotStartNow());
    }

    /// @dev Also run from the constructors of the evaluators themselves, for one
    ///      added to a deal that is already live.
    function _tryStart() internal returns (bool) {
        if (startedAt != 0 || IDealCell(cell).approvedAt() == 0) return false;
        // Read now, not when the evaluator is made: the kernel makes it before
        // the deal has finished setting itself up.
        address v = IIndexDeal(address(IDealCell(cell).deal())).vault();
        _requireSettled(v);
        uint256 inHand = gasleft();
        if (!_takeStart(v)) {
            _enoughGas(inHand);
            return false;
        }
        vault = v;
        startedAt = uint64(block.timestamp);
        return true;
    }

    /// @dev A reading that failed counts as "no price" only if gas was not what
    ///      it lacked. The readings below catch the failures of the calls they
    ///      make, Bankr's lens catches some of its own, and whoever sends the
    ///      transaction chooses its gas: with too little, a price would look
    ///      missing that is there, the start would be left open, or a deal
    ///      closed without its last reading. A call that runs out of gas leaves
    ///      its caller a 64th of what it had, however deep it happened; any
    ///      other failure leaves nearly all of it. So a reading that failed and
    ///      left less than an eighth of the gas in hand reverts, and the
    ///      transaction takes more gas. The kernel applies the same rule to the
    ///      activation hook.
    function _enoughGas(uint256 inHand) internal view {
        require(gasleft() > inHand / 8, DACErrorsLib.InsufficientGas());
    }

    /// @dev Bankr reports no value for an index that this very transaction is
    ///      in the middle of trading: sold or redeemed inside a Uniswap unlock
    ///      that is still open. Whoever sends a transaction can put it there
    ///      for the price of one unit of the index, so that is never read as
    ///      "no price": the start is not left open by it, and a deal is not
    ///      closed without its last reading. The transaction reverts instead.
    function _requireSettled(address v) internal view {
        require(!IIndexVault(v).isLocked() && IIndexVault(v).pendingSold() == 0, IndexUnsettled());
    }

    /// @dev Records what the level is measured against. False if it cannot be read now.
    function _takeStart(address v) internal virtual returns (bool);

    /// @dev The level now, against the start. Never reverts: `measured` is false
    ///      when a price it needs is missing.
    function _level(address v) internal view virtual returns (bool measured, uint256 level);

    /// @dev The index's price: its NAV per share, in USD with 18 decimals. Not
    ///      measured while any of its assets has no fresh price.
    function _price(address v) internal view returns (bool measured, uint256 price) {
        try lens.navUsdE18(v) returns (uint256, uint256, uint256 navPerShare, bool complete) {
            return (complete && navPerShare > 0, navPerShare);
        } catch {
            return (false, 0);
        }
    }

    /*//////////////////////////////////////////////////////////////
                             LEVEL AND CURVE
    //////////////////////////////////////////////////////////////*/

    /// @notice The level right now (1e18 = the start), if it can be measured.
    function level() public view returns (bool measured, uint256 value) {
        if (startedAt == 0) return (false, 0);
        return _level(vault);
    }

    /// @notice The share of the deal's rewards a given level unlocks in total.
    function unlockedAt(uint256 value) public view returns (uint256) {
        if (value < hurdle) return 0;
        uint256 x = value >= target ? MathLib.SCALE : Math.mulDiv(value - hurdle, MathLib.SCALE, target - hurdle);

        // Horner, as the kernel's revenue evaluator does it.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 progress = int256(x);
        int256 y = _curve[_curve.length - 1];
        for (uint256 i = _curve.length - 1; i > 0; i--) {
            y = MathLib.mulDivSigned(y, progress, MathLib.SCALE) + _curve[i - 1];
        }
        if (y <= 0) return 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        return MathLib.mul(rewardShare, MathLib.capAt100(uint256(y)));
    }

    /// @notice The curve's coefficients, lowest power first.
    function curve() external view returns (int256[] memory) {
        return _curve;
    }

    /// @notice From when an evaluation closes the deal. Zero if never, or not approved yet.
    function closesAt() public view returns (uint256) {
        uint256 approvedAt = IDealCell(cell).approvedAt();
        if (closeAfter == 0 || approvedAt == 0) return 0;
        return (approvedAt > createdAt ? approvedAt : createdAt) + closeAfter;
    }

    /*//////////////////////////////////////////////////////////////
                               EVALUATION
    //////////////////////////////////////////////////////////////*/

    function permitMint(address, address, uint256) external pure returns (bool) {
        return true;
    }

    function evaluateDeal(uint256, address, address, address) external returns (EvaluationResult[] memory results) {
        // State changes here must be seen by the kernel, so only the kernel may call.
        require(msg.sender == IDACCell(dac).getDealManager(), DACErrorsLib.NotAuthorized());

        uint256 delta;
        if (startedAt == 0) {
            // Nothing to compare with yet: this evaluation is the start, if it can be.
            _tryStart();
        } else {
            uint256 inHand = gasleft();
            (bool measured, uint256 value) = _level(vault);
            if (!measured) {
                _enoughGas(inHand);
                _requireSettled(vault);
            }
            uint256 due = measured ? unlockedAt(value) : 0;
            if (due > unlocked) {
                delta = due - unlocked;
                // Never ask for more than the deal can still convert.
                uint256 remaining = MathLib.SCALE - MathLib.capAt100(IDealCell(cell).rewardsConvertedPct());
                if (delta > remaining) delta = remaining;
            }
        }

        // The deal's end does not wait for a price: whoever wanted a last
        // reading could have asked for one at any moment before.
        uint256 end = closesAt();
        bool close = end != 0 && block.timestamp >= end;

        results = new EvaluationResult[]((delta > 0 ? 1 : 0) + (close ? 1 : 0));
        uint256 n;
        if (delta > 0) {
            unlocked += delta;
            results[n++] = EvaluationResult({action: ACTION_CONVERT, percent: delta, extendTo: 0});
        }
        if (close) {
            results[n] = EvaluationResult({action: ACTION_CLOSE, percent: 0, extendTo: 0});
        }
    }
}
