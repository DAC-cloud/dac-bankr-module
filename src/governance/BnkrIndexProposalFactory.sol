// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {DealManagementProposalFactory} from "dac-cloud/kernel/governance/factories/DealManagementProposalFactory.sol";
import {BnkrProposalType} from "../BnkrIndexTypes.sol";

/// @notice Quorum rules for the module's staked-agent proposals.
///
///         High quorum: anything that changes who controls the index or a
///         token's income, or how income is shared. Default quorum: day-to-day
///         management.
///
///         Every type except the two cancellations is marked challengeable, so on a
///         deal created with `vetoEnabled` the DAC can hold it with a
///         CAST_VETO_DEAL proposal. Cancelling a rebalance plan or a rewards epoch
///         is the safety path and must stay fast.
contract BnkrIndexProposalFactory is DealManagementProposalFactory {
    function moduleManagementProposalQuorum(
        uint256,
        ProposalParams memory params,
        address,
        address,
        address,
        VotingConfig memory
    ) internal pure override returns (QuorumConfig memory quorum) {
        bytes4 typ = params.typ;

        quorum.high = typ == BnkrProposalType.SET_MODE || typ == BnkrProposalType.SET_FEE_RECIPIENT
            || typ == BnkrProposalType.TRANSFER_REBALANCER || typ == BnkrProposalType.SET_HOLDER_FEE_SHARE
            || typ == BnkrProposalType.TRANSFER_PROXY;

        bool cancellation = typ == BnkrProposalType.CANCEL_PLAN || typ == BnkrProposalType.CANCEL_EPOCH;

        quorum.allowed = quorum.high || cancellation || typ == BnkrProposalType.PROPOSE_REBALANCE
            || typ == BnkrProposalType.PUBLISH_EPOCH || typ == BnkrProposalType.FUND_REWARDS
            || typ == BnkrProposalType.INVEST;

        quorum.veto = quorum.allowed && !cancellation;
    }
}
