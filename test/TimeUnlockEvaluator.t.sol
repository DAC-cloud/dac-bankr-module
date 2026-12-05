// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {EvaluationResult} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {TimeUnlockEvaluator} from "../src/evaluators/TimeUnlockEvaluator.sol";
import {TimeUnlockConfig, UnlockPoint} from "../src/BnkrIndexTypes.sol";

/// @dev Stands in for the DAC cell (it names the deal manager) and the deal cell
///      (it reports when the DAC approved the deal and how much of the rewards
///      has been converted).
contract KernelStub {
    address public getDealManager;
    uint256 public rewardsConvertedPct;
    uint256 public approvedAt;

    constructor(address manager) {
        getDealManager = manager;
    }

    function setConverted(uint256 pct) external {
        rewardsConvertedPct = pct;
    }

    function approve() external {
        approvedAt = block.timestamp;
    }
}

contract TimeUnlockEvaluatorTest is Test {
    KernelStub kernel;
    address manager = makeAddr("deal-manager");
    uint256 t0;

    function setUp() public {
        vm.warp(1_800_000_000);
        t0 = block.timestamp;
        kernel = new KernelStub(manager);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _point(uint64 elapsed, uint256 share) internal pure returns (UnlockPoint memory) {
        return UnlockPoint({elapsed: elapsed, share: share});
    }

    /// The plain schedule: `share`, evenly, over `duration`.
    function _even(uint64 duration, uint256 share) internal pure returns (UnlockPoint[] memory schedule) {
        schedule = new UnlockPoint[](1);
        schedule[0] = _point(duration, share);
    }

    /// A quarter of everything every 90 days.
    function _quarters() internal pure returns (UnlockPoint[] memory schedule) {
        schedule = new UnlockPoint[](4);
        schedule[0] = _point(90 days, 0.25e18);
        schedule[1] = _point(180 days, 0.5e18);
        schedule[2] = _point(270 days, 0.75e18);
        schedule[3] = _point(360 days, 1e18);
    }

    function _config(uint64 start, uint64 cliff, UnlockPoint[] memory schedule, bool linear, uint64 closeAfter)
        internal
        pure
        returns (TimeUnlockConfig memory)
    {
        return TimeUnlockConfig({
            start: start, cliff: cliff, schedule: schedule, linear: linear, closeAfter: closeAfter
        });
    }

    function _make(TimeUnlockConfig memory c) internal returns (TimeUnlockEvaluator) {
        return new TimeUnlockEvaluator(address(kernel), 1, address(kernel), c);
    }

    /// @dev A deal the DAC approves in the second it is proposed, so that `t0` is
    ///      the start in the tests that are not about the approval.
    function _deploy(TimeUnlockConfig memory c) internal returns (TimeUnlockEvaluator e) {
        e = _make(c);
        kernel.approve();
    }

    /// `share`, evenly, over `duration`, after a cliff; closing the deal at the end if asked.
    function _deployEven(uint64 cliff, uint64 duration, uint256 share, bool closes)
        internal
        returns (TimeUnlockEvaluator)
    {
        return _deploy(_config(0, cliff, _even(duration, share), true, closes ? duration : 0));
    }

    /// Evaluates as the kernel would, and feeds the unlock back like the kernel does.
    function _evaluate(TimeUnlockEvaluator e) internal returns (EvaluationResult[] memory results) {
        vm.prank(manager);
        results = e.evaluateDeal(1, address(kernel), address(0), manager);
        for (uint256 i = 0; i < results.length; i++) {
            if (results[i].action == 1) kernel.setConverted(kernel.rewardsConvertedPct() + results[i].percent);
        }
    }

    function _expectInvalid(TimeUnlockConfig memory c) internal {
        vm.expectRevert(TimeUnlockEvaluator.InvalidConfig.selector);
        new TimeUnlockEvaluator(address(kernel), 1, address(kernel), c);
    }

    /*//////////////////////////////////////////////////////////////
                           THE PLAIN SCHEDULE
    //////////////////////////////////////////////////////////////*/

    function test_unlocksEvenly_andOnlyWhatBecameDueSinceLastTime() public {
        TimeUnlockEvaluator e = _deployEven(0, 100 days, 1e18, false);
        assertEq(e.duration(), 100 days);
        assertEq(e.rewardShare(), 1e18);
        assertTrue(e.linear());

        vm.warp(t0 + 25 days);
        assertEq(_evaluate(e)[0].percent, 0.25e18);

        // Same moment again: nothing new.
        assertEq(_evaluate(e).length, 0);

        vm.warp(t0 + 60 days);
        assertEq(_evaluate(e)[0].percent, 0.35e18);

        vm.warp(t0 + 1_000 days);
        assertEq(_evaluate(e)[0].percent, 0.4e18);
        assertEq(e.unlocked(), 1e18);
    }

    function test_cliffThenEvenly() public {
        TimeUnlockEvaluator e = _deployEven(30 days, 120 days, 0.8e18, false);

        vm.warp(t0 + 29 days);
        assertEq(e.vested(), 0);

        // At the cliff everything accrued since the start becomes due together.
        vm.warp(t0 + 30 days);
        assertEq(_evaluate(e)[0].percent, 0.2e18);

        vm.warp(t0 + 120 days);
        assertEq(_evaluate(e)[0].percent, 0.6e18);
    }

    function test_everythingAtOnce_isOneStep() public {
        // Not evenly: nothing until the point is reached, then all of it.
        TimeUnlockEvaluator e = _deploy(_config(0, 0, _even(30 days, 0.9e18), false, 0));

        vm.warp(t0 + 30 days - 1);
        assertEq(e.vested(), 0);
        assertEq(_evaluate(e).length, 0, "nothing before the time is up");

        vm.warp(t0 + 30 days);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 1, "convert");
        assertEq(results[0].percent, 0.9e18);

        // Nothing more, however often it is called.
        vm.warp(t0 + 400 days);
        assertEq(_evaluate(e).length, 0);
        assertEq(e.unlocked(), 0.9e18);
    }

    /*//////////////////////////////////////////////////////////////
                              MILESTONES
    //////////////////////////////////////////////////////////////*/

    function test_steps_waitForEachPoint_andStepUpThere() public {
        TimeUnlockEvaluator e = _deploy(_config(0, 0, _quarters(), false, 0));
        assertEq(e.schedule().length, 4);
        assertEq(e.duration(), 360 days);
        assertEq(e.rewardShare(), 1e18);

        vm.warp(t0 + 90 days - 1);
        assertEq(e.vested(), 0);
        vm.warp(t0 + 90 days);
        assertEq(e.vested(), 0.25e18);
        vm.warp(t0 + 179 days);
        assertEq(e.vested(), 0.25e18, "nothing between two points");
        assertEq(_evaluate(e)[0].percent, 0.25e18);

        // An evaluation that comes late takes every point it passed at once.
        vm.warp(t0 + 300 days);
        assertEq(_evaluate(e)[0].percent, 0.5e18);
        vm.warp(t0 + 360 days);
        assertEq(_evaluate(e)[0].percent, 0.25e18);
        assertEq(e.unlocked(), 1e18);
    }

    function test_points_readEvenly_makeAScheduleOfSeveralSlopes() public {
        // Slow at first, then fast: a tenth over the first 100 days, the rest over the next 100.
        UnlockPoint[] memory schedule = new UnlockPoint[](2);
        schedule[0] = _point(100 days, 0.1e18);
        schedule[1] = _point(200 days, 1e18);
        TimeUnlockEvaluator e = _deploy(_config(0, 0, schedule, true, 0));

        vm.warp(t0 + 50 days);
        assertEq(e.vested(), 0.05e18);
        vm.warp(t0 + 100 days);
        assertEq(e.vested(), 0.1e18);
        vm.warp(t0 + 150 days);
        assertEq(e.vested(), 0.55e18);
        vm.warp(t0 + 200 days);
        assertEq(e.vested(), 1e18);
    }

    function test_aShareCanStandStill_andAPartCanComeAtTheStart() public {
        // A fifth at the approval itself, nothing for 60 days, then the rest evenly until day 120.
        UnlockPoint[] memory schedule = new UnlockPoint[](3);
        schedule[0] = _point(0, 0.2e18);
        schedule[1] = _point(60 days, 0.2e18);
        schedule[2] = _point(120 days, 1e18);
        TimeUnlockEvaluator e = _deploy(_config(0, 0, schedule, true, 0));

        assertEq(e.vested(), 0.2e18);
        vm.warp(t0 + 59 days);
        assertEq(e.vested(), 0.2e18);
        vm.warp(t0 + 90 days);
        assertEq(e.vested(), 0.6e18);
    }

    function test_theCliffHoldsBackSteps_too() public {
        TimeUnlockEvaluator e = _deploy(_config(0, 200 days, _quarters(), false, 0));

        vm.warp(t0 + 199 days);
        assertEq(e.vested(), 0, "two points passed, the cliff has not");
        vm.warp(t0 + 200 days);
        assertEq(e.vested(), 0.5e18);
    }

    /*//////////////////////////////////////////////////////////////
                               THE CLOCK
    //////////////////////////////////////////////////////////////*/

    function test_fixedStartInTheFuture() public {
        uint64 start = uint64(t0 + 10 days);
        TimeUnlockEvaluator e = _deploy(_config(start, 0, _even(10 days, 1e18), true, 0));

        vm.warp(t0 + 5 days);
        assertEq(e.vested(), 0);
        vm.warp(start + 5 days);
        assertEq(e.vested(), 0.5e18);
    }

    function test_nothingUnlocksBeforeTheDacApprovesTheDeal() public {
        TimeUnlockEvaluator e = _make(_config(0, 0, _even(10 days, 1e18), true, 10 days));

        // However long the DAC takes to vote, and whatever start the terms named.
        vm.warp(t0 + 400 days);
        assertEq(e.start(), 0);
        assertEq(e.cliffAt(), 0);
        assertEq(e.endAt(), 0);
        assertEq(e.closesAt(), 0);
        assertEq(e.vested(), 0);
        assertEq(_evaluate(e).length, 0, "no unlock and no close");
    }

    function test_theClockStartsAtTheApproval_notAtTheProposal() public {
        TimeUnlockEvaluator e = _make(_config(0, 10 days, _even(100 days, 1e18), true, 100 days));

        // The DAC votes for a week. That week earns nothing.
        vm.warp(t0 + 7 days);
        kernel.approve();
        assertEq(e.start(), t0 + 7 days);
        assertEq(e.cliffAt(), t0 + 17 days);
        assertEq(e.endAt(), t0 + 107 days);
        assertEq(e.closesAt(), t0 + 107 days);

        vm.warp(t0 + 7 days + 10 days - 1);
        assertEq(e.vested(), 0, "the cliff counts from the approval too");
        vm.warp(t0 + 7 days + 25 days);
        assertEq(_evaluate(e)[0].percent, 0.25e18);
        vm.warp(t0 + 7 days + 100 days);
        assertEq(_evaluate(e)[0].percent, 0.75e18);
    }

    function test_aStartNamedInTheTerms_isMovedToTheApprovalIfItCameFirst() public {
        // The terms name a start three days out; the DAC approves after seven.
        TimeUnlockEvaluator e = _make(_config(uint64(t0 + 3 days), 0, _even(10 days, 1e18), true, 0));
        vm.warp(t0 + 7 days);
        kernel.approve();

        assertEq(e.start(), t0 + 7 days);
        vm.warp(t0 + 12 days);
        assertEq(e.vested(), 0.5e18);
    }

    function test_anEvaluatorAddedToALiveDeal_startsWhenItIsCreated() public {
        // The deal was approved long ago.
        kernel.approve();
        vm.warp(t0 + 200 days);
        TimeUnlockEvaluator e = _make(_config(0, 0, _even(10 days, 1e18), true, 0));

        assertEq(e.start(), t0 + 200 days, "not at the old approval");
        assertEq(e.vested(), 0);
        vm.warp(t0 + 205 days);
        assertEq(e.vested(), 0.5e18);
    }

    /// Nor do its terms get it there: a start they name in the past is the
    /// evaluator's own creation, or the whole schedule would be due at once.
    function test_anEvaluatorAddedToALiveDeal_cannotNameAStartBeforeItself() public {
        kernel.approve();
        vm.warp(t0 + 200 days);
        TimeUnlockEvaluator e = _make(_config(uint64(t0 + 1), 0, _even(10 days, 1e18), true, 0));

        assertEq(e.start(), t0 + 200 days, "its creation, not the start it named");
        assertEq(e.vested(), 0, "nothing is due for the deal's life so far");
        vm.warp(t0 + 210 days);
        assertEq(e.vested(), 1e18);
    }

    /*//////////////////////////////////////////////////////////////
                           CLOSING THE DEAL
    //////////////////////////////////////////////////////////////*/

    function test_closesTheDealFromTheTimeItIsToldTo() public {
        TimeUnlockEvaluator e = _deployEven(0, 10 days, 0.5e18, true);
        assertEq(e.closeAfter(), 10 days);

        vm.warp(t0 + 5 days);
        assertEq(_evaluate(e).length, 1, "no close while still unlocking");

        // What is still due is converted first, then the deal is closed.
        vm.warp(t0 + 10 days);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 2);
        assertEq(results[0].action, 1, "convert");
        assertEq(results[0].percent, 0.25e18);
        assertEq(results[1].action, 3, "close");
    }

    function test_withoutACloseTime_itNeverClosesTheDeal() public {
        // Everything, for all of the deal's rewards, and still no word about the
        // deal's end: that is left to another evaluator, or to the kernel once
        // every reward has in fact been converted.
        TimeUnlockEvaluator e = _deployEven(0, 10 days, 1e18, false);
        assertEq(e.closeAfter(), 0);
        assertEq(e.closesAt(), 0);

        vm.warp(t0 + 10 days);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 1, "convert, and nothing else");

        vm.warp(t0 + 10_000 days);
        assertEq(_evaluate(e).length, 0);
    }

    function test_itClosesTheDeal_whateverTheKernelCountsAsConverted() public {
        TimeUnlockEvaluator e = _deployEven(0, 10 days, 1e18, true);

        vm.warp(t0 + 5 days);
        assertEq(_evaluate(e)[0].percent, 0.5e18);

        // A tranche adds rewards: the kernel rescales what was converted to the
        // larger total. This evaluator hands over the half it has left, and the
        // kernel never gets to all of it.
        kernel.setConverted(0.25e18);
        vm.warp(t0 + 10 days);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results[0].percent, 0.5e18);
        assertEq(kernel.rewardsConvertedPct(), 0.75e18, "short of all, for good");

        // The deal is closed all the same: that was this evaluator's to say.
        assertEq(results.length, 2);
        assertEq(results[1].action, 3, "close");
    }

    function test_theDealCanBeClosedLaterThanTheScheduleEnds() public {
        TimeUnlockEvaluator e = _deploy(_config(0, 0, _even(10 days, 0.5e18), true, 30 days));

        vm.warp(t0 + 10 days);
        assertEq(_evaluate(e).length, 1, "everything unlocked, the deal runs on");
        vm.warp(t0 + 30 days - 1);
        assertEq(_evaluate(e).length, 0);

        vm.warp(t0 + 30 days);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 3, "close");
    }

    function test_withNoSchedule_itOnlyClosesTheDeal() public {
        // Rewards unlock by another evaluator; this one gives the deal its end.
        TimeUnlockEvaluator e = _deploy(_config(0, 0, new UnlockPoint[](0), false, 90 days));
        assertEq(e.rewardShare(), 0);
        assertEq(e.duration(), 0);

        vm.warp(t0 + 90 days - 1);
        assertEq(e.vested(), 0);
        assertEq(_evaluate(e).length, 0);

        vm.warp(t0 + 90 days);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 3, "close");
    }

    /*//////////////////////////////////////////////////////////////
                             THE KERNEL'S SIDE
    //////////////////////////////////////////////////////////////*/

    function test_neverAsksForMoreThanTheDealCanStillConvert() public {
        TimeUnlockEvaluator e = _deployEven(0, 10 days, 1e18, false);

        // Another evaluator already converted 70% of the deal's rewards.
        kernel.setConverted(0.7e18);
        vm.warp(t0 + 10 days);
        assertEq(_evaluate(e)[0].percent, 0.3e18);
        assertEq(_evaluate(e).length, 0);
    }

    function test_onlyTheKernelEvaluates() public {
        TimeUnlockEvaluator e = _deployEven(0, 10 days, 1e18, false);
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        e.evaluateDeal(1, address(kernel), address(0), manager);
        assertTrue(e.permitMint(address(0), address(0), 0));
    }

    /*//////////////////////////////////////////////////////////////
                           TERMS THAT ARE REFUSED
    //////////////////////////////////////////////////////////////*/

    function test_rejectsTermsThatCannotWork() public {
        // Over the moment it starts: a unit mistake.
        _expectInvalid(_config(0, 0, _even(0, 1e18), true, 0));
        // A cliff past the end of the schedule.
        _expectInvalid(_config(0, 11 days, _even(10 days, 1e18), true, 0));
        // More than all of the rewards.
        _expectInvalid(_config(0, 0, _even(10 days, 1e18 + 1), true, 0));
        // Nothing to unlock and nothing to close: no evaluator at all.
        _expectInvalid(_config(0, 0, new UnlockPoint[](0), false, 0));
        // Closing the deal while something is still to unlock.
        _expectInvalid(_config(0, 0, _even(10 days, 1e18), true, 10 days - 1));

        // Points out of order, or a share that falls.
        UnlockPoint[] memory schedule = new UnlockPoint[](2);
        schedule[0] = _point(20 days, 0.5e18);
        schedule[1] = _point(20 days, 1e18);
        _expectInvalid(_config(0, 0, schedule, false, 0));
        schedule[1] = _point(10 days, 1e18);
        _expectInvalid(_config(0, 0, schedule, false, 0));
        schedule[1] = _point(30 days, 0.4e18);
        _expectInvalid(_config(0, 0, schedule, false, 0));

        // More points than an evaluation should have to read.
        UnlockPoint[] memory many = new UnlockPoint[](25);
        for (uint256 i = 0; i < many.length; i++) {
            many[i] = _point(uint64((i + 1) * 1 days), (i + 1) * 0.04e18);
        }
        _expectInvalid(_config(0, 0, many, false, 0));
    }

    /*//////////////////////////////////////////////////////////////
                                  FUZZ
    //////////////////////////////////////////////////////////////*/

    /// Whatever the schedule and however it is read, what is due never falls
    /// with time, never exceeds the evaluator's share, and is all there at the end.
    function testFuzz_whatIsDueOnlyGrows_andEndsAtTheShare(
        uint256 seed,
        bool linear,
        uint64 cliff,
        uint64 early,
        uint64 late
    ) public {
        uint256 n = 1 + seed % 6;
        UnlockPoint[] memory schedule = new UnlockPoint[](n);
        uint64 elapsed;
        uint256 share;
        for (uint256 i = 0; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            elapsed += uint64(1 + seed % 90 days);
            share += (seed >> 64) % (1e18 / n);
            schedule[i] = _point(elapsed, share);
        }
        cliff = uint64(bound(cliff, 0, elapsed));
        TimeUnlockEvaluator e = _deploy(_config(0, cliff, schedule, linear, 0));

        early = uint64(bound(early, 0, uint256(elapsed) + 1 days));
        late = uint64(bound(late, early, uint256(elapsed) + 2 days));

        vm.warp(t0 + early);
        uint256 dueEarly = e.vested();
        vm.warp(t0 + late);
        uint256 dueLate = e.vested();
        assertLe(dueEarly, dueLate, "never falls");
        assertLe(dueLate, share, "never above the share");
        if (early < cliff) assertEq(dueEarly, 0, "nothing before the cliff");

        vm.warp(t0 + elapsed);
        assertEq(e.vested(), share, "all of it once the schedule has run");
    }
}
