// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {BaseFork} from "./BaseFork.sol";
import {DacFixture} from "../base/DacFixture.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {CoreDealType, CoreEvaluatorType} from "dac-cloud/modules/core/CoreModuleDeals.sol";
import {TreasuryDeal} from "dac-cloud/modules/core/deals/TreasuryDeal.sol";
import {RevenueBasedEvaluator} from "dac-cloud/modules/core/evaluators/RevenueBasedEvaluator.sol";
import {RevenueSchedule} from "dac-cloud/modules/core/interfaces/Structs.sol";

/// @notice The DAC kernel is not deployed on Base mainnet yet. This checks that
///         it deploys and runs on the fork, with real USDC as the treasury token.
contract KernelOnBaseForkTest is BaseFork, DacFixture {
    address agent = makeAddr("agent");

    function setUp() public {
        forkBase();
        fundUsdc(founder, FOUNDER_COMMITMENT);
        deployDac(address(USDC), PERMIT2);
        onboardAgent(agent, 100_000);
    }

    function test_coreTreasuryDeal_fundedWithRealUsdc() public {
        RevenueSchedule memory schedule = RevenueSchedule({
            token: address(USDC),
            duration: 30 days,
            revenueProjectionMode: 0,
            revenueProjection: 100e6,
            curveCoeffs: new int256[](2),
            requirementCurveCoeffs: new int256[](1),
            maxCycleUnlockPercent: MathLib.atScale(10),
            minCycleRevenuePercent: 0,
            graceCycles: 0,
            penaltyPerMiss: 0,
            evaluationStart: 0,
            autoClose: false,
            excludePrincipal: false
        });
        schedule.curveCoeffs[1] = 1e18;
        schedule.requirementCurveCoeffs[0] = 1e18;

        DealHandle memory h = createDeal(
            DealParams({
                dealKind: CoreDealType.PERMIT2_TREASURY,
                name: "Fork treasury deal",
                description: "",
                linkHash: "",
                moduleFactory: address(coreModule),
                governanceFactory: address(coreDealGovernanceFactory),
                dealTarget: address(0),
                proposer: agent,
                vetoEnabled: false,
                fundingToken: address(USDC),
                fundingAmount: 1_000e6,
                rewardsLimit: 1_000_000e18,
                dealRewardPoolPercent: 0,
                approveDeadline: block.timestamp + 7 days,
                evaluationDeadline: block.timestamp + 60 days,
                dealDeadline: block.timestamp + 365 days,
                dealConfig: "",
                evaluatorSelector: CoreEvaluatorType.REVENUE_EVALUATOR,
                evaluatorConfig: abi.encode(
                    RevenueBasedEvaluator.Config({rewardShare: MathLib.atScale(90), schedule: schedule})
                ),
                evaluatorModuleFactory: address(0),
                agentsLimit: 0,
                minimalStake: 0
            })
        );

        stakeToDeal(agent, h.dealCell, 10_000);
        voteAndExecuteDacProposal(h.approvalProposalId);

        assertTrue(IDealCell(h.dealCell).isApproved());
        assertEq(USDC.balanceOf(TreasuryDeal(h.dealAddr).managedEntity()), 1_000e6, "funding reached the deal treasury");
        assertEq(IDealCell(h.dealCell).getInvestedCapital(address(USDC)), 1_000e6);
    }
}
