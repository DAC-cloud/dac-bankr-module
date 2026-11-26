// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {BnkrIndexLib} from "../src/libraries/BnkrIndexLib.sol";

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
}
