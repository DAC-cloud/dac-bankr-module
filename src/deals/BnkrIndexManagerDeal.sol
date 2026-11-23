// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {BankrAddresses, RewardsConfig, GovernanceTerms, AttachConfig} from "../BnkrIndexTypes.sol";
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
///         the offer at Bankr. What the deal may hold before it is active, the
///         fee-recipient role and the fees paid to it meanwhile, `reclaim` gives
///         back to whoever held that role when the deal was made.
contract BnkrIndexManagerDeal is BnkrIndexDealBase {
    bool public requireFeeRecipient;
    uint16 public expectedFeeBps;
    uint16 public expectedCreatorShareBps;
    address[] internal _expectedComponents;

    error NotAnIndex();
    error FeeRecipientMissing();
    // Raised for the deal by BnkrIndexLib.checkTerms, and declared here too so
    // that the deal's own ABI names them.
    error IndexTermsMismatch();
    error ComponentsMismatch();
    error NotTheRebalancer();

    constructor(BankrAddresses memory a) BnkrIndexDealBase(a) {}

    function expectedComponents() external view returns (address[] memory) {
        return _expectedComponents;
    }

    function _setUpIndex(DealParams calldata params)
        internal
        override
        returns (RewardsConfig memory, GovernanceTerms memory)
    {
        AttachConfig memory c = abi.decode(params.dealConfig, (AttachConfig));

        // Whoever proposes the deal writes this field, and `reclaim` pays the
        // index's fees to it. For an index that exists it has to be the party
        // that really holds the index.
        require(
            !FACTORY.isVault(c.vault) || REBALANCER.rebalancerOf(c.vault) == c.currentRebalancer, NotTheRebalancer()
        );

        vault = c.vault;
        handoverFrom = c.currentRebalancer;
        noteFeeRecipient();
        requireFeeRecipient = c.requireFeeRecipient;
        expectedFeeBps = c.expectedFeeBps;
        expectedCreatorShareBps = c.expectedCreatorShareBps;
        _expectedComponents = c.expectedComponents;

        return (c.rewards, c.governance);
    }

    // This deal takes the rebalancer role only when it activates. Until then
    // whoever holds that role holds the index, and is the one to give the rest
    // back to. The terms' `currentRebalancer` stands in only for an index that
    // does not exist, or one created with this deal as its rebalancer.
    function _reclaimTo() internal view override returns (address) {
        address live = REBALANCER.rebalancerOf(vault);
        return live == address(0) || live == address(this) ? handoverFrom : live;
    }

    /// @notice Notes who holds the index's fee-recipient role, while that is not
    ///         this deal: the party the role goes back to, with the fees paid
    ///         here before the deal is active, should the deal be given it.
    /// @dev Bankr keeps the fee recipient apart from the rebalancer and moves
    ///      it in one step, so the deal cannot see who handed it over once it
    ///      holds it. It reads the holder when the deal is made and when it
    ///      activates, and here for anybody who asks: a holder that took the
    ///      role over in between has this called before passing it on. Nothing
    ///      but Bankr's own record is ever noted. Zero for an index that does
    ///      not exist yet: the role then goes with the index.
    function noteFeeRecipient() public returns (address recipient) {
        recipient = FEE_SPLITTER.creatorRecipientOf(vault);
        if (recipient != address(this)) feeFrom = recipient;
    }

    function _takeRoles() internal override {
        require(FACTORY.isVault(vault), NotAnIndex());

        address live = REBALANCER.rebalancerOf(vault);
        if (live != address(this)) {
            // Whoever holds the index now is the one handing it over, and the one
            // it goes back to: the index may have changed hands since the deal
            // was proposed.
            handoverFrom = live;
            // Reverts unless that party's offer to this deal is still standing.
            REBALANCER.acceptRebalancer(vault);
        }

        // The same for the fee role, which may have changed hands too: noted
        // whether or not the terms ask for it, since the deal may be given it later.
        address recipient = noteFeeRecipient();
        require(!requireFeeRecipient || recipient == address(this), FeeRecipientMissing());
        // Reverts with IndexTermsMismatch or ComponentsMismatch.
        BnkrIndexLib.checkTerms(HOOK, FEE_SPLITTER, vault, expectedFeeBps, expectedCreatorShareBps, _expectedComponents);
    }
}
