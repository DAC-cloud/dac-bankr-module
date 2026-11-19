// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IEvaluator} from "dac-cloud/interfaces/IEvaluator.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IDACCell} from "dac-cloud/interfaces/IDACCell.sol";
import {EvaluationResult} from "dac-cloud/interfaces/Structs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {TimeUnlockConfig} from "../BnkrIndexTypes.sol";

/// @title TimeUnlockEvaluator
/// @notice The simplest evaluator there is: rewards unlock with time and nothing
///         else. It never slashes and judges no outcome.
///
///         The clock starts when the DAC approves the deal, or at the configured
///         start if that is later: a deal is voted on for days, and that time
///         earns nothing. Nothing unlocks before `start + cliff`. From then on
///         the unlocked share grows linearly, measured from `start`, and
///         reaches `rewardShare` at `start + duration`. With `cliff == duration`
///         everything unlocks at once, at the end.
///
///         Each evaluation unlocks what has become due since the last one, so it
///         does not matter how often anybody calls it.
contract TimeUnlockEvaluator is IEvaluator {
    uint8 internal constant ACTION_CONVERT = 1;
    uint8 internal constant ACTION_CLOSE = 3;

    address public immutable dac;
    uint256 public immutable dealId;
    address public immutable cell;

    /// The start the terms name, or the evaluator's creation if they name none.
    uint64 public immutable configuredStart;
    uint64 public immutable cliff;
    uint64 public immutable duration;
    /// Share of the deal's rewards this evaluator unlocks in total (1e18 = all).
    uint256 public immutable rewardShare;
    bool public immutable closeWhenDone;

    /// Share already handed to the kernel for unlocking.
    uint256 public unlocked;

    error InvalidConfig();

    constructor(address dac_, uint256 dealId_, address cell_, TimeUnlockConfig memory c) {
        require(c.duration > 0 && c.cliff <= c.duration && c.rewardShare <= MathLib.SCALE, InvalidConfig());

        dac = dac_;
        dealId = dealId_;
        cell = cell_;

        configuredStart = c.start == 0 ? uint64(block.timestamp) : c.start;
        cliff = c.cliff;
        duration = c.duration;
        rewardShare = c.rewardShare;
        closeWhenDone = c.closeWhenDone;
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

    /// @notice When the first share unlocks: zero until the deal is approved.
    function cliffAt() external view returns (uint64) {
        uint64 from = start();
        return from == 0 ? 0 : from + cliff;
    }

    /// @notice When everything has unlocked: zero until the deal is approved.
    function endAt() public view returns (uint64) {
        uint64 from = start();
        return from == 0 ? 0 : from + duration;
    }

    /// @notice Share of the deal's rewards due by now.
    function vested() public view returns (uint256) {
        uint64 from = start();
        if (from == 0 || block.timestamp < uint256(from) + cliff) return 0;
        if (block.timestamp >= uint256(from) + duration) return rewardShare;
        return rewardShare * (block.timestamp - from) / duration;
    }

    function permitMint(address, address, uint256) external pure returns (bool) {
        return true;
    }

    function evaluateDeal(uint256, address, address, address) external returns (EvaluationResult[] memory results) {
        // State changes here must be seen by the kernel, so only the kernel may call.
        require(msg.sender == IDACCell(dac).getDealManager(), DACErrorsLib.NotAuthorized());

        uint256 due = vested();
        uint256 delta = due - unlocked;

        // Never ask for more than the deal can still convert.
        uint256 remaining = MathLib.SCALE - MathLib.capAt100(IDealCell(cell).rewardsConvertedPct());
        if (delta > remaining) delta = remaining;

        bool close = closeWhenDone && due == rewardShare && block.timestamp >= endAt();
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
