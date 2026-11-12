// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IIndexVault} from "../bankr/IBankr.sol";
import {BankrAddresses, RewardsConfig, AttachConfig} from "../BnkrIndexTypes.sol";
import {BnkrIndexLib} from "../libraries/BnkrIndexLib.sol";
import {BnkrIndexDealBase} from "./BnkrIndexDealBase.sol";

/// @title BnkrIndexManagerDeal
/// @notice Takes over a Bankr index that already exists, whoever created it.
///
///         The owner offers the rebalancer role to this deal at Bankr
///         (`transferRebalancer`) and, if the terms ask for it, makes the deal the
///         fee recipient. The deal accepts the role in the same transaction in
///         which the DAC approves it, and only if the live index matches the terms
///         the DAC voted on. Until then the owner keeps the role and can withdraw
///         the offer at Bankr; the deal never holds it without being active.
contract BnkrIndexManagerDeal is BnkrIndexDealBase {
    bool public requireFeeRecipient;
    uint16 public expectedFeeBps;
    uint16 public expectedCreatorShareBps;
    address[] internal _expectedComponents;

    error NotAnIndex();
    error FeeRecipientMissing();
    error IndexTermsMismatch();
    error ComponentsMismatch();

    constructor(BankrAddresses memory a) BnkrIndexDealBase(a) {}

    function expectedComponents() external view returns (address[] memory) {
        return _expectedComponents;
    }

    function _setUpIndex(DealParams calldata params) internal override returns (RewardsConfig memory) {
        AttachConfig memory c = abi.decode(params.dealConfig, (AttachConfig));

        vault = c.vault;
        handoverFrom = c.currentRebalancer;
        requireFeeRecipient = c.requireFeeRecipient;
        expectedFeeBps = c.expectedFeeBps;
        expectedCreatorShareBps = c.expectedCreatorShareBps;
        _expectedComponents = c.expectedComponents;

        return c.rewards;
    }

    function _takeRoles() internal override {
        require(FACTORY.isVault(vault), NotAnIndex());

        // Reverts unless the owner's offer to this deal is still standing.
        if (REBALANCER.rebalancerOf(vault) != address(this)) REBALANCER.acceptRebalancer(vault);

        require(!requireFeeRecipient || FEE_SPLITTER.creatorRecipientOf(vault) == address(this), FeeRecipientMissing());
        require(
            HOOK.feeBpsOf(vault) == expectedFeeBps && FEE_SPLITTER.creatorShareBpsOf(vault) == expectedCreatorShareBps,
            IndexTermsMismatch()
        );

        require(
            _expectedComponents.length == 0
                || BnkrIndexLib.sameSet(IIndexVault(vault).components(), _expectedComponents),
            ComponentsMismatch()
        );
    }
}
