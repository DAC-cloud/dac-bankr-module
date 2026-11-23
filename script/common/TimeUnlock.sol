// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TimeUnlockConfig, UnlockPoint} from "../../src/BnkrIndexTypes.sol";

/// @notice The plain terms of a TIME_UNLOCK evaluator: `share` of the deal's
///         rewards, evenly over `duration`, counted from the DAC's approval, with
///         nothing before `cliff`. With `closes` the evaluator closes the deal
///         once the schedule has run; without, it leaves the deal's end to others.
function evenUnlock(uint64 cliff, uint64 duration, uint256 share, bool closes)
    pure
    returns (TimeUnlockConfig memory c)
{
    c.cliff = cliff;
    c.schedule = new UnlockPoint[](1);
    c.schedule[0] = UnlockPoint({elapsed: duration, share: share});
    c.linear = true;
    c.closeAfter = closes ? duration : 0;
}
