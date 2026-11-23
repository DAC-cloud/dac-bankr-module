// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {DealState} from "dac-cloud/kernel/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {BnkrIndexLib} from "../src/libraries/BnkrIndexLib.sol";

/// @dev Stands in for the deal cell and the deal manager: it names itself as
///      the manager and lists a deal's evaluators.
contract EvaluatorList {
    address[] internal _evaluators;

    function add(address evaluator) external {
        _evaluators.push(evaluator);
    }

    function manager() external view returns (address) {
        return address(this);
    }

    function state(address) external view returns (DealState memory s) {
        s.evaluators = _evaluators;
    }
}

/// An evaluator whose start costs real gas, like reading an index of many assets.
contract HungryEvaluator {
    uint256 public startedAt;
    mapping(uint256 => uint256) internal _work;

    function start() external {
        // Twenty fresh storage slots: some 450,000 gas.
        for (uint256 i = 0; i < 20; i++) {
            _work[i] = block.timestamp;
        }
        startedAt = block.timestamp;
    }
}

/// An evaluator that cannot start now, and says so after doing its reading.
contract UnreadyEvaluator {
    mapping(uint256 => uint256) internal _work;

    error CannotStartNow();

    function start() external {
        for (uint256 i = 0; i < 20; i++) {
            _work[i] = block.timestamp;
        }
        revert CannotStartNow();
    }
}

/// An evaluator with no start at all, like the core module's.
contract PlainEvaluator {
    function evaluate() external pure returns (bool) {
        return true;
    }
}

/// @dev Calls the library the way a deal does: by delegatecall, from a contract of its own.
contract StartHarness {
    function startEvaluators(address dealCell) external {
        BnkrIndexLib.startEvaluators(dealCell);
    }
}

contract BnkrIndexLibTest is Test {
    address constant A = address(0xA);
    address constant B = address(0xB);
    address constant C = address(0xC);

    function _list(address x, address y) internal pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = x;
        list[1] = y;
    }

    function test_sameSet_ignoresOrder() public pure {
        assertTrue(BnkrIndexLib.sameSet(_list(A, B), _list(B, A)));
        assertTrue(BnkrIndexLib.sameSet(new address[](0), new address[](0)));
    }

    function test_sameSet_seesADifferentMember() public pure {
        assertFalse(BnkrIndexLib.sameSet(_list(A, B), _list(A, C)));
        address[] memory one = new address[](1);
        one[0] = A;
        assertFalse(BnkrIndexLib.sameSet(_list(A, B), one));
    }

    function test_sameSet_aRepeatedAddressDoesNotStandInForAMissingOne() public pure {
        // Terms that list [A, A] must not pass for a live basket [A, B].
        assertFalse(BnkrIndexLib.sameSet(_list(A, B), _list(A, A)));
        assertFalse(BnkrIndexLib.sameSet(_list(A, A), _list(A, B)));
    }

    /*//////////////////////////////////////////////////////////////
                         STARTING A DEAL'S EVALUATORS
    //////////////////////////////////////////////////////////////*/

    function _setUpStart(address evaluator) internal returns (StartHarness harness, EvaluatorList list) {
        harness = new StartHarness();
        list = new EvaluatorList();
        list.add(address(new PlainEvaluator()));
        list.add(makeAddr("no code at all"));
        list.add(evaluator);
    }

    function test_start_isTaken_andAnEvaluatorWithoutOneIsPassedOver() public {
        HungryEvaluator hungry = new HungryEvaluator();
        (StartHarness harness, EvaluatorList list) = _setUpStart(address(hungry));

        harness.startEvaluators(address(list));
        assertEq(hungry.startedAt(), block.timestamp);
    }

    function test_start_anEvaluatorThatCannotStartNow_holdsNothingUp() public {
        (StartHarness harness, EvaluatorList list) = _setUpStart(address(new UnreadyEvaluator()));

        // It did its reading and refused: an ordinary failure, with gas to spare.
        harness.startEvaluators{gas: 2_000_000}(address(list));
    }

    /// Whoever executes the DAC's approval chooses how much gas it carries.
    /// With too little, the start would run out of gas, the failure would be
    /// passed over like any other, and the start would be open for somebody to
    /// pick later. So a start that failed for want of gas fails the call.
    function test_start_cannotBeSkippedBySendingTooLittleGas() public {
        HungryEvaluator hungry = new HungryEvaluator();
        (StartHarness harness, EvaluatorList list) = _setUpStart(address(hungry));

        // Enough for everything but the start itself, at several sizes.
        uint256[4] memory tooLittle = [uint256(100_000), 200_000, 300_000, 400_000];
        for (uint256 i = 0; i < tooLittle.length; i++) {
            vm.expectRevert(DACErrorsLib.InsufficientGas.selector);
            harness.startEvaluators{gas: tooLittle[i]}(address(list));
            assertEq(hungry.startedAt(), 0);
        }

        // With enough, it is taken.
        harness.startEvaluators{gas: 700_000}(address(list));
        assertEq(hungry.startedAt(), block.timestamp);
    }

    /// The same for an evaluator that would have refused anyway: the sender
    /// cannot tell it from here, so too little gas is refused all the same.
    function test_start_tooLittleGasIsRefused_whateverTheEvaluatorWouldHaveSaid() public {
        (StartHarness harness, EvaluatorList list) = _setUpStart(address(new UnreadyEvaluator()));

        vm.expectRevert(DACErrorsLib.InsufficientGas.selector);
        harness.startEvaluators{gas: 300_000}(address(list));
    }

    /// Whatever gas the sender picks, the call either takes the start or fails:
    /// it never returns with the start skipped.
    function testFuzz_start_isNeverSkippedSilently(uint256 gas) public {
        HungryEvaluator hungry = new HungryEvaluator();
        (StartHarness harness, EvaluatorList list) = _setUpStart(address(hungry));
        gas = bound(gas, 30_000, 1_500_000);

        try harness.startEvaluators{gas: gas}(address(list)) {
            assertEq(hungry.startedAt(), block.timestamp, "returned without the start");
        } catch {
            assertEq(hungry.startedAt(), 0);
        }
    }
}
