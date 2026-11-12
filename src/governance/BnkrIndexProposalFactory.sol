// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {DealManagementProposalFactory} from "dac-cloud/kernel/governance/factories/DealManagementProposalFactory.sol";
import {BnkrProposalType} from "../BnkrIndexTypes.sol";

/// @notice Quorum rules for the module's staked-agent proposals.
///
///         High quorum: anything that changes who controls the index or how its
///         income is shared. Default quorum: day-to-day management.
///
///         Every type except CANCEL_PLAN is marked challengeable, so on a deal
///         created with `vetoEnabled` the DAC can hold it with a CAST_VETO_DEAL
///         proposal. Cancelling a plan is the safety path and must stay fast.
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
            || typ == BnkrProposalType.TRANSFER_REBALANCER || typ == BnkrProposalType.SET_HOLDER_FEE_SHARE;

        quorum.allowed = quorum.high || typ == BnkrProposalType.PROPOSE_REBALANCE || typ == BnkrProposalType.CANCEL_PLAN
            || typ == BnkrProposalType.START_PROGRAM || typ == BnkrProposalType.CANCEL_PROGRAM
            || typ == BnkrProposalType.ALLOW_REWARD_TOKEN || typ == BnkrProposalType.INVEST;

        quorum.veto = quorum.allowed && typ != BnkrProposalType.CANCEL_PLAN;
    }
}
