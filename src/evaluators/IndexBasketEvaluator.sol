// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {IIndexLens, IPriceModule} from "../bankr/IBankr.sol";
import {IndexPerformanceConfig} from "../BnkrIndexTypes.sol";
import {IndexPerformanceEvaluator} from "./IndexPerformanceEvaluator.sol";

/// @title IndexBasketEvaluator
/// @notice Pays the agents for what their management added. At the start it
///         writes down the basket one share of the index stood for. The level
///         is the index's price over what that basket is worth at the same
///         moment, at the same prices: above 1e18, a holder is better off than
///         if nobody had touched the index since the DAC approved the deal.
///
///         A market that rises or falls moves both sides alike and pays
///         nothing. What moves the level is what the agents changed, the costs
///         of changing it, and the fees the index passes to its holders.
///
///         Every asset of the starting basket has to have a fresh price for a
///         reading to count, including one the index has long sold. A missing
///         price is never taken for zero: with the moment of a reading open to
///         choice, an asset without a price for an hour would otherwise look
///         like a gain. The cost is that an asset which loses its price for
///         good stops this evaluator from unlocking anything more.
contract IndexBasketEvaluator is IndexPerformanceEvaluator {
    /// The starting basket is the one a single share redeems for.
    uint256 internal constant ONE_SHARE = 1e18;

    struct Holding {
        address token;
        uint256 amount;
    }

    /// Bankr's price module, the one the lens values the index with.
    IPriceModule public immutable priceModule;

    Holding[] internal _basket;

    event Started(address indexed vault, uint256 assets);

    constructor(
        address dac_,
        uint256 dealId_,
        address cell_,
        IIndexLens lens_,
        IPriceModule priceModule_,
        IndexPerformanceConfig memory c
    ) IndexPerformanceEvaluator(dac_, dealId_, cell_, lens_, c) {
        priceModule = priceModule_;
        // An evaluator added to a deal that is already live starts when it is made.
        _tryStart();
    }

    /// @notice What one share of the index stood for at the start.
    function basket() external view returns (Holding[] memory) {
        return _basket;
    }

    function _takeStart(address v) internal override returns (bool) {
        try lens.previewRedeem(v, ONE_SHARE) returns (address[] memory tokens, uint256[] memory amounts) {
            if (tokens.length != amounts.length) return false;
            for (uint256 i = 0; i < tokens.length; i++) {
                // The lens previews a balance it could not read as the largest number there is.
                if (amounts[i] == type(uint256).max) return false;
            }
            for (uint256 i = 0; i < tokens.length; i++) {
                if (amounts[i] > 0) _basket.push(Holding({token: tokens[i], amount: amounts[i]}));
            }
        } catch {
            return false;
        }
        if (_basket.length == 0) return false;
        emit Started(v, _basket.length);
        return true;
    }

    function _level(address v) internal view override returns (bool measured, uint256 value) {
        uint256 price;
        (measured, price) = _price(v);
        if (!measured) return (false, 0);

        uint256 worth;
        uint256 n = _basket.length;
        for (uint256 i = 0; i < n; i++) {
            Holding storage h = _basket[i];
            try priceModule.valueUsd(h.token, h.amount, false) returns (uint256 usd, uint8) {
                worth += usd;
            } catch {
                return (false, 0);
            }
        }
        if (worth == 0) return (false, 0);
        value = Math.mulDiv(price, MathLib.SCALE, worth);
    }
}
