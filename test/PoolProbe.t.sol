// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {PoolProbe} from "../src/tooling/PoolProbe.sol";

contract PairStub {
    address public token0;
    address public token1;

    constructor(address a, address b) {
        token0 = a;
        token1 = b;
    }
}

/// Spends everything it is given, whatever it is asked.
contract GasBurner {
    fallback() external {
        while (true) {}
    }
}

/// Fails as old contracts do: the invalid opcode, which takes all the gas with it.
contract Invalid {
    fallback() external {
        assembly {
            invalid()
        }
    }
}

/// Answers with as much return data as its gas pays for.
contract ReturnBomb {
    fallback() external {
        assembly {
            return(0, 200000)
        }
    }
}

/// Reverts with a reason whose first word reads like an address.
contract RevertsWithWord {
    address internal immutable WORD;

    constructor(address word) {
        WORD = word;
    }

    fallback() external {
        address w = WORD;
        assembly {
            mstore(0, w)
            revert(0, 0x20)
        }
    }
}

/// Answers with less than a word.
contract ShortAnswer {
    fallback() external {
        assembly {
            mstore(0, not(0))
            return(0, 0x1f)
        }
    }
}

/// A pool made as a clone: the answer comes through a delegatecall, from the clone's own storage.
contract ClonedPair {
    address public token0;
    address public token1;

    function initialize(address a, address b) external {
        token0 = a;
        token1 = b;
    }
}

/// The tooling's probe (src/tooling/PoolProbe.sol): what it is run for is that
/// no account's answer depends on another account, or on the node's gas.
contract PoolProbeTest is Test {
    address internal constant TOKEN = address(0x7070);
    address internal constant OTHER = address(0x0707);
    PoolProbe internal probe;

    function setUp() public {
        probe = new PoolProbe();
    }

    function _accounts() internal returns (address[] memory accounts) {
        accounts = new address[](9);
        accounts[0] = address(new GasBurner());
        accounts[1] = address(new PairStub(TOKEN, OTHER));
        accounts[2] = address(new ReturnBomb());
        accounts[3] = address(new PairStub(OTHER, TOKEN));
        accounts[4] = address(new Invalid());
        accounts[5] = makeAddr("a holder");
        accounts[6] = address(new RevertsWithWord(TOKEN));
        accounts[7] = address(new ShortAnswer());
        accounts[8] = address(new PairStub(OTHER, OTHER));
    }

    function _word(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function test_EveryAccountAnswersForItselfAlone() public {
        address[] memory accounts = _accounts();
        (bytes32[] memory token0, bytes32[] memory token1) = probe.ask(accounts);

        // The pools, between accounts that burn the gas, bury the answer or fail outright.
        assertEq(token0[1], _word(TOKEN));
        assertEq(token1[1], _word(OTHER));
        assertEq(token0[3], _word(OTHER));
        assertEq(token1[3], _word(TOKEN));
        assertEq(token0[8], _word(OTHER));
        assertEq(token1[8], _word(OTHER));

        // No answer is nothing: a call that failed, also one that failed with a word; a wallet; a short answer.
        uint256[5] memory silent = [uint256(0), 4, 5, 6, 7];
        for (uint256 i; i < silent.length; ++i) {
            assertEq(token0[silent[i]], bytes32(0));
            assertEq(token1[silent[i]], bytes32(0));
        }
        // An answer of megabytes is its first word: zeroes here, since the account returned empty memory.
        assertEq(token0[2], bytes32(0));
    }

    /// The same answers whatever the caller's gas, as long as it is enough;
    /// and with too little, no answer at all rather than a wrong one.
    function test_TheSameAnswersOnEveryNode_OrNone() public {
        address[] memory accounts = _accounts();
        bytes memory call = abi.encodeCall(PoolProbe.ask, (accounts));
        (bool ok, bytes memory full) = address(probe).staticcall{gas: 30_000_000}(call);
        assertTrue(ok);

        // Eighteen questions of 100,000 each: 2.5M is enough for all of them...
        (ok,) = address(probe).staticcall{gas: 2_500_000}(call);
        assertTrue(ok);
        bytes memory less;
        (ok, less) = address(probe).staticcall{gas: 2_500_000}(call);
        assertEq(keccak256(less), keccak256(full));

        // ...and with gas for a few only, the call fails as a whole: the pool
        // after the burners is never read as "did not answer".
        for (uint256 gas = 60_000; gas < 1_200_000; gas += 57_000) {
            bytes memory out;
            (ok, out) = address(probe).staticcall{gas: gas}(call);
            if (ok) assertEq(keccak256(out), keccak256(full));
        }
        (ok,) = address(probe).staticcall{gas: 400_000}(call);
        assertFalse(ok);
    }

    function test_AClonedPoolAnswers() public {
        address clone = Clones.clone(address(new ClonedPair()));
        ClonedPair(clone).initialize(TOKEN, OTHER);
        address[] memory accounts = new address[](1);
        accounts[0] = clone;
        (bytes32[] memory token0, bytes32[] memory token1) = probe.ask(accounts);
        assertEq(token0[0], _word(TOKEN));
        assertEq(token1[0], _word(OTHER));
    }

    /// What one question can cost the caller, at the most: the allowance and a little.
    function test_CostOfTheWorstAccounts() public {
        address[] memory accounts = new address[](32);
        for (uint256 i; i < accounts.length; ++i) {
            accounts[i] = i % 2 == 0 ? address(new GasBurner()) : address(new ReturnBomb());
        }
        uint256 before = gasleft();
        probe.ask(accounts);
        uint256 spent = before - gasleft();
        // 64 questions: under 105,000 each.
        assertLt(spent, 64 * 105_000);
    }
}
