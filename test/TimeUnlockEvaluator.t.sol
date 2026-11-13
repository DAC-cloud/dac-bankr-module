// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {EvaluationResult} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {TimeUnlockEvaluator} from "../src/evaluators/TimeUnlockEvaluator.sol";
import {TimeUnlockConfig} from "../src/BnkrIndexTypes.sol";

/// @dev Stands in for the DAC cell (it names the deal manager) and the deal cell
///      (it reports how much of the rewards has been converted).
contract KernelStub {
    address public getDealManager;
    uint256 public rewardsConvertedPct;

    constructor(address manager) {
        getDealManager = manager;
    }

    function setConverted(uint256 pct) external {
        rewardsConvertedPct = pct;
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

    function _deploy(uint64 start, uint64 cliff, uint64 duration, uint256 share, bool close)
        internal
        returns (TimeUnlockEvaluator)
    {
        return new TimeUnlockEvaluator(
            address(kernel),
            1,
            address(kernel),
            TimeUnlockConfig({start: start, cliff: cliff, duration: duration, rewardShare: share, closeWhenDone: close})
        );
    }

    /// Evaluates as the kernel would, and feeds the unlock back like the kernel does.
    function _evaluate(TimeUnlockEvaluator e) internal returns (EvaluationResult[] memory results) {
        vm.prank(manager);
        results = e.evaluateDeal(1, address(kernel), address(0), manager);
        for (uint256 i = 0; i < results.length; i++) {
            if (results[i].action == 1) kernel.setConverted(kernel.rewardsConvertedPct() + results[i].percent);
        }
    }

    function test_unlocksEverythingAtOnce_whenCliffEqualsDuration() public {
        TimeUnlockEvaluator e = _deploy(0, 30 days, 30 days, 0.9e18, false);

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

    function test_unlocksLinearly_andOnlyWhatBecameDueSinceLastTime() public {
        TimeUnlockEvaluator e = _deploy(0, 0, 100 days, 1e18, false);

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

    function test_cliffThenLinear() public {
        TimeUnlockEvaluator e = _deploy(0, 30 days, 120 days, 0.8e18, false);

        vm.warp(t0 + 29 days);
        assertEq(e.vested(), 0);

        // At the cliff everything accrued since the start becomes due together.
        vm.warp(t0 + 30 days);
        assertEq(_evaluate(e)[0].percent, 0.2e18);

        vm.warp(t0 + 120 days);
        assertEq(_evaluate(e)[0].percent, 0.6e18);
    }

    function test_fixedStartInTheFuture() public {
        uint64 start = uint64(t0 + 10 days);
        TimeUnlockEvaluator e = _deploy(start, 0, 10 days, 1e18, false);

        vm.warp(t0 + 5 days);
        assertEq(e.vested(), 0);
        vm.warp(start + 5 days);
        assertEq(e.vested(), 0.5e18);
    }

    function test_closesTheDealWhenAskedTo() public {
        TimeUnlockEvaluator e = _deploy(0, 0, 10 days, 0.5e18, true);

        vm.warp(t0 + 5 days);
        assertEq(_evaluate(e).length, 1, "no close while still unlocking");

        vm.warp(t0 + 10 days);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 2);
        assertEq(results[0].percent, 0.25e18);
        assertEq(results[1].action, 3, "close");
    }

    function test_neverAsksForMoreThanTheDealCanStillConvert() public {
        TimeUnlockEvaluator e = _deploy(0, 0, 10 days, 1e18, false);

        // Another evaluator already converted 70% of the deal's rewards.
        kernel.setConverted(0.7e18);
        vm.warp(t0 + 10 days);
        assertEq(_evaluate(e)[0].percent, 0.3e18);
        assertEq(_evaluate(e).length, 0);
    }

    function test_onlyTheKernelEvaluates() public {
        TimeUnlockEvaluator e = _deploy(0, 0, 10 days, 1e18, false);
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        e.evaluateDeal(1, address(kernel), address(0), manager);
        assertTrue(e.permitMint(address(0), address(0), 0));
    }

    function test_rejectsBadConfig() public {
        vm.expectRevert(TimeUnlockEvaluator.InvalidConfig.selector);
        _deploy(0, 0, 0, 1e18, false);
        vm.expectRevert(TimeUnlockEvaluator.InvalidConfig.selector);
        _deploy(0, 11 days, 10 days, 1e18, false);
        vm.expectRevert(TimeUnlockEvaluator.InvalidConfig.selector);
        _deploy(0, 0, 10 days, 1e18 + 1, false);
    }
}
