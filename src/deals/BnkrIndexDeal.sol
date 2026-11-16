// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {CreateParams, ModeConfig, IIndexVault} from "../bankr/IBankr.sol";
import {BankrAddresses, RewardsConfig, GovernanceTerms, CreateConfig} from "../BnkrIndexTypes.sol";
import {BnkrIndexDealBase} from "./BnkrIndexDealBase.sol";

/// @title BnkrIndexDeal
/// @notice Creates a new Bankr index and governs it from birth.
///
///         The index is created inside `createDealProposal`, not when the DAC
///         approves: its name and ticker become public with the proposal, Bankr
///         tickers are unique, and waiting for a vote would let anybody take the
///         ticker first. Creation is paid by a sponsor, whose USDC the module
///         factory hands to this deal before initialization (see
///         BnkrIndexModuleFactory). The seed shares stay the sponsor's.
///
///         The deal is the index's rebalancer and fee recipient from the first
///         block, but it can only use them once the DAC has approved it. If the
///         DAC never does, `reclaim` hands both roles to the sponsor.
contract BnkrIndexDeal is BnkrIndexDealBase {
    using SafeERC20 for IERC20;

    uint64 internal constant SEED_LOCK = 24 hours;

    event IndexCreated(address indexed vault, address indexed sponsor, uint256 seedShares);

    error FeeRecipientMissing();

    constructor(BankrAddresses memory a) BnkrIndexDealBase(a) {}

    function _setUpIndex(DealParams calldata params)
        internal
        override
        returns (RewardsConfig memory, GovernanceTerms memory)
    {
        CreateConfig memory c = abi.decode(params.dealConfig, (CreateConfig));
        require(c.sponsor != address(0), DACErrorsLib.ConfigMismatchParams());

        uint256 cost = c.deadMintAmount + c.creatorBuyAmount;
        USDC.forceApprove(address(FACTORY), cost);
        address created = FACTORY.createIndex(
            CreateParams({
                name: c.name,
                symbol: c.symbol,
                components: c.components,
                weightsBps: c.weightsBps,
                rebalance: ModeConfig({mode: MODE_MANUAL, rule: 0, driftBps: 0}),
                rebalancer: address(this),
                feeRecipient: address(this),
                payToken: address(USDC),
                deadMintAmount: c.deadMintAmount,
                creatorBuyAmount: c.creatorBuyAmount,
                creatorBuyMinShares: c.creatorBuyMinShares,
                salt: c.salt,
                feeBps: c.feeBps,
                holderShareBps: c.holderShareBps
            })
        );

        vault = created;
        handoverFrom = c.sponsor;
        seedShares = IERC20(created).balanceOf(address(this));
        seedUnlockAt = IIndexVault(created).createdAt() + SEED_LOCK;

        emit IndexCreated(created, c.sponsor, seedShares);
        return (c.rewards, c.governance);
    }

    // The rebalancer role is checked by the base. The fee recipient can only have
    // changed if this deal changed it, which it cannot do before activation.
    function _takeRoles() internal view override {
        require(FEE_SPLITTER.creatorRecipientOf(vault) == address(this), FeeRecipientMissing());
    }
}
