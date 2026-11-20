// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {IIndexLens} from "../bankr/IBankr.sol";
import {IndexPerformanceConfig} from "../BnkrIndexTypes.sol";
import {IndexPerformanceEvaluator} from "./IndexPerformanceEvaluator.sol";

/// @title IndexPriceEvaluator
/// @notice Pays the agents for the index going up. The level is the index's
///         price (its NAV per share, as Bankr reads it) over its price when the
///         DAC approved the deal.
///
///         That is the market's doing as much as the agents'. It is the simple
///         measure, and it is the one a holder looks at. To pay for management
///         alone, see IndexBasketEvaluator.
contract IndexPriceEvaluator is IndexPerformanceEvaluator {
    /// The index's price at the start: USD per share, 18 decimals.
    uint256 public startPrice;

    event Started(address indexed vault, uint256 price);

    constructor(address dac_, uint256 dealId_, address cell_, IIndexLens lens_, IndexPerformanceConfig memory c)
        IndexPerformanceEvaluator(dac_, dealId_, cell_, lens_, c)
    {
        // An evaluator added to a deal that is already live starts when it is made.
        _tryStart();
    }

    function _takeStart(address v) internal override returns (bool) {
        (bool measured, uint256 price) = _price(v);
        if (!measured) return false;
        startPrice = price;
        emit Started(v, price);
        return true;
    }

    function _level(address v) internal view override returns (bool measured, uint256 value) {
        uint256 price;
        (measured, price) = _price(v);
        if (measured) value = Math.mulDiv(price, MathLib.SCALE, startPrice);
    }
}
