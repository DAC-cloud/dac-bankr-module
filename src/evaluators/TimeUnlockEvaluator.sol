// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IEvaluator} from "dac-cloud/interfaces/IEvaluator.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IDACCell} from "dac-cloud/interfaces/IDACCell.sol";
import {EvaluationResult} from "dac-cloud/interfaces/Structs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {TimeUnlockConfig, UnlockPoint} from "../BnkrIndexTypes.sol";

/// @title TimeUnlockEvaluator
/// @notice The simplest evaluator there is: rewards unlock with time and nothing
///         else. It never slashes and judges no outcome.
///
///         The schedule is a list of points, each a time after the start and the
///         share of the deal's rewards unlocked by then. Read `linear`, the share
///         grows evenly from point to point: one point makes the plain schedule,
///         everything over so many days. Read as steps, it waits for each point:
///         milestones by the calendar. A cliff holds everything back until it has
///         passed, whichever way the schedule is read.
///
///         The clock starts when the DAC approves the deal, or at the configured
///         start if that is later: a deal is voted on for days, and that time
///         earns nothing.
///
///         Each evaluation unlocks what has become due since the last one, so it
///         does not matter how often anybody calls it.
///
///         Closing the deal is a term of its own. With `closeAfter` an evaluation
///         from that time on closes it; without, this evaluator never does, and
///         leaves the deal's end to another one. It does not count on the kernel
///         to close a deal whose rewards are all converted: a tranche that adds
///         rewards after some have unlocked leaves the kernel's count short of
///         all for good, since what this evaluator handed over before is a
///         smaller share of the larger total, and it hands over no share twice.
contract TimeUnlockEvaluator is IEvaluator {
    uint8 internal constant ACTION_CONVERT = 1;
    uint8 internal constant ACTION_CLOSE = 3;

    uint256 public constant MAX_POINTS = 24;

    address public immutable dac;
    uint256 public immutable dealId;
    address public immutable cell;

    /// The start the terms name, or the evaluator's creation if they name none or an earlier one.
    uint64 public immutable configuredStart;
    uint64 public immutable cliff;
    /// True when the share grows evenly between points; false when it steps up at each.
    bool public immutable linear;
    /// Seconds after the start from which an evaluation closes the deal. 0 = never.
    uint64 public immutable closeAfter;
    /// Seconds after the start by which the whole schedule has run. 0 = no schedule.
    uint64 public immutable duration;
    /// Share of the deal's rewards this evaluator unlocks in total (1e18 = all).
    uint256 public immutable rewardShare;

    UnlockPoint[] internal _schedule;

    /// Share already handed to the kernel for unlocking.
    uint256 public unlocked;

    error InvalidConfig();

    constructor(address dac_, uint256 dealId_, address cell_, TimeUnlockConfig memory c) {
        uint256 n = c.schedule.length;
        // With nothing to unlock, closing the deal is all there is to do.
        require(n <= MAX_POINTS && (n > 0 || c.closeAfter > 0), InvalidConfig());

        uint64 end;
        uint256 share;
        for (uint256 i = 0; i < n; i++) {
            UnlockPoint memory p = c.schedule[i];
            require((i == 0 || p.elapsed > end) && p.share >= share, InvalidConfig());
            (end, share) = (p.elapsed, p.share);
            _schedule.push(p);
        }
        // A schedule that is over the moment it starts is a unit mistake, not a schedule.
        require((n == 0 || end > 0) && share <= MathLib.SCALE && c.cliff <= end, InvalidConfig());
        // The deal is never closed while this evaluator still has something to unlock.
        require(c.closeAfter == 0 || c.closeAfter >= end, InvalidConfig());

        dac = dac_;
        dealId = dealId_;
        cell = cell_;

        // Never before the evaluator itself: one added to a running deal with a
        // start in the past would count the deal's whole life as already run.
        configuredStart = c.start > block.timestamp ? c.start : uint64(block.timestamp);
        cliff = c.cliff;
        linear = c.linear;
        closeAfter = c.closeAfter;
        duration = end;
        rewardShare = share;
    }

    /// @notice The schedule's points: seconds since the start, and the share unlocked by then.
    function schedule() external view returns (UnlockPoint[] memory) {
        return _schedule;
    }

    /// @notice When the clock starts: zero until the DAC has approved the deal.
    /// @dev Read from the kernel at each call, not taken once in a hook: an
    ///      evaluator added to a deal that is already live starts the same way,
    ///      at its own creation or its configured start.
    function start() public view returns (uint64) {
        uint256 approvedAt = IDealCell(cell).approvedAt();
        if (approvedAt == 0) return 0;
        return approvedAt > configuredStart ? uint64(approvedAt) : configuredStart;
    }

    /// @notice When the first share can unlock: zero until the deal is approved.
    function cliffAt() external view returns (uint256) {
        uint256 from = start();
        return from == 0 ? 0 : from + cliff;
    }

    /// @notice When everything has unlocked: zero until the deal is approved.
    function endAt() external view returns (uint256) {
        uint256 from = start();
        return from == 0 ? 0 : from + duration;
    }

    /// @notice From when an evaluation closes the deal. Zero if never, or not approved yet.
    function closesAt() public view returns (uint256) {
        uint256 from = start();
        return closeAfter == 0 || from == 0 ? 0 : from + closeAfter;
    }

    /// @notice Share of the deal's rewards due by now.
    function vested() public view returns (uint256) {
        uint256 from = start();
        if (from == 0 || block.timestamp < from + cliff) return 0;
        uint256 elapsed = block.timestamp - from;

        // The point last passed, and from there towards the next one.
        uint256 passedAt;
        uint256 passedShare;
        uint256 n = _schedule.length;
        for (uint256 i = 0; i < n; i++) {
            UnlockPoint memory p = _schedule[i];
            if (elapsed < p.elapsed) {
                if (!linear) break;
                return passedShare + (p.share - passedShare) * (elapsed - passedAt) / (p.elapsed - passedAt);
            }
            (passedAt, passedShare) = (p.elapsed, p.share);
        }
        return passedShare;
    }

    function permitMint(address, address, uint256) external pure returns (bool) {
        return true;
    }

    function evaluateDeal(uint256, address, address, address) external returns (EvaluationResult[] memory results) {
        // State changes here must be seen by the kernel, so only the kernel may call.
        require(msg.sender == IDACCell(dac).getDealManager(), DACErrorsLib.NotAuthorized());

        uint256 delta = vested() - unlocked;

        // Never ask for more than the deal can still convert.
        uint256 remaining = MathLib.SCALE - MathLib.capAt100(IDealCell(cell).rewardsConvertedPct());
        if (delta > remaining) delta = remaining;

        // By then the schedule has run, so whatever was due is in `delta` and is
        // converted before the deal is closed.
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
