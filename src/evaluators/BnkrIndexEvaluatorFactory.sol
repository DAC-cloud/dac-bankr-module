// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IIndexLens, IPriceModule} from "../bankr/IBankr.sol";
import {BnkrEvaluatorType, TimeUnlockConfig, IndexPerformanceConfig} from "../BnkrIndexTypes.sol";
import {TimeUnlockEvaluator} from "./TimeUnlockEvaluator.sol";
import {IndexPriceEvaluator} from "./IndexPriceEvaluator.sol";
import {IndexBasketEvaluator} from "./IndexBasketEvaluator.sol";

/// @notice Makes the time unlock, for BnkrIndexEvaluatorFactory: the three
///         evaluators' code does not fit into one contract.
contract TimeUnlockEvaluatorFactory {
    function deploy(address dac, uint256 dealId, address cell, TimeUnlockConfig calldata config)
        external
        returns (address)
    {
        return address(new TimeUnlockEvaluator(dac, dealId, cell, config));
    }
}

/// @title BnkrIndexEvaluatorFactory
/// @notice Makes the module's evaluators. A contract of its own because their
///         code would not fit into the module factory beside everything else.
///
///         Anyone can call it. An evaluator is worth something only once a
///         DAC's kernel has registered it for a deal, which the kernel does for
///         the one the module factory returns to it; and each evaluator takes
///         its orders from that DAC's DealManager alone.
contract BnkrIndexEvaluatorFactory {
    /// Bankr's lens, and the price module that lens itself values an index with.
    IIndexLens public immutable lens;
    IPriceModule public immutable priceModule;
    TimeUnlockEvaluatorFactory public immutable timeUnlockFactory;

    error EvaluatorKindNotSupported(bytes4 evaluatorKind);

    constructor(address lens_) {
        lens = IIndexLens(lens_);
        priceModule = IPriceModule(IIndexLens(lens_).priceModule());
        timeUnlockFactory = new TimeUnlockEvaluatorFactory();
    }

    function deploy(bytes4 kind, address dac, uint256 dealId, address cell, bytes calldata config)
        external
        returns (address)
    {
        if (kind == BnkrEvaluatorType.TIME_UNLOCK) {
            return timeUnlockFactory.deploy(dac, dealId, cell, abi.decode(config, (TimeUnlockConfig)));
        }
        if (kind == BnkrEvaluatorType.INDEX_PRICE) {
            return
                address(new IndexPriceEvaluator(dac, dealId, cell, lens, abi.decode(config, (IndexPerformanceConfig))));
        }
        if (kind == BnkrEvaluatorType.INDEX_BASKET) {
            return address(
                new IndexBasketEvaluator(
                    dac, dealId, cell, lens, priceModule, abi.decode(config, (IndexPerformanceConfig))
                )
            );
        }
        revert EvaluatorKindNotSupported(kind);
    }
}
