// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IIndexLens, IIndexVault, IPriceModule} from "../bankr/IBankr.sol";
import {IndexPerformanceConfig} from "../BnkrIndexTypes.sol";
import {IndexPerformanceEvaluator} from "./IndexPerformanceEvaluator.sol";

/// @title IndexBasketEvaluator
/// @notice Pays the agents for what their management added. At the start it
///         writes down the basket the index's shares stood for. The level is
///         the index's price over what that basket is worth, share for share,
///         at the same moment and the same prices: above 1e18, a holder is
///         better off than if nobody had touched the index since the DAC
///         approved the deal.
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
    /// The one share Bankr burns when an index is created. It is never redeemed.
    uint256 internal constant DEAD_SHARES = 1e18;

    struct Holding {
        address token;
        uint256 amount;
    }

    /// Bankr's price module, the one the lens values the index with.
    IPriceModule public immutable priceModule;

    Holding[] internal _basket;
    /// The shares the starting basket was written down for: every share that
    /// could be redeemed then. Written for all of them, not for one, the
    /// basket loses nothing to rounding whatever a share is worth, and the
    /// start does not depend on a whole share being out.
    uint256 public basketShares;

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

    /// @notice What `basketShares` shares of the index stood for at the start.
    function basket() external view returns (Holding[] memory) {
        return _basket;
    }

    function _takeStart(address v) internal override returns (bool) {
        // Everything a holder could redeem: the supply but the burned share
        // and what Bankr is still streaming to the holders.
        uint256 shares;
        try IIndexVault(v).circulatingSupply() returns (uint256 supply) {
            try IIndexVault(v).unvested() returns (uint256 streaming) {
                if (supply <= streaming + DEAD_SHARES) return false;
                shares = supply - streaming - DEAD_SHARES;
            } catch {
                return false;
            }
        } catch {
            return false;
        }

        try lens.previewRedeem(v, shares) returns (address[] memory tokens, uint256[] memory amounts) {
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
        basketShares = shares;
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
        // The price is for one share; `worth` is for `basketShares` of them.
        value = Math.mulDiv(price, basketShares, worth);
    }
}
