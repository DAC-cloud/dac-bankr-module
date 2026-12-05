// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Merkle} from "../base/Merkle.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DealManagementProposal} from "dac-cloud/kernel/governance/DealManagementProposal.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {AbstractDealManagementType} from "dac-cloud/kernel/governance/AbstractDealManagementProposals.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {AttachConfig, BnkrDealType, BnkrProposalType, BnkrDealMessage} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {BnkrRewardsDealBase} from "../../src/deals/BnkrRewardsDealBase.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";

/// @notice Where the DAC and a deal's agents meet, and who has the last word.
///         Nothing here is a fault to be fixed: it is how the two sides are
///         balanced, written down so that both know it (see SECURITY.md).
///
///         The veto. A proposal that hands a role on waits after the agents'
///         vote, and the DAC can challenge it. The kernel gives a proposal one
///         challenge, which can be opened from the moment the proposal exists.
///         That challenge is the DAC's vote on the proposal: approved, it stops
///         the proposal for good, whatever the agents vote afterwards and
///         whether or not anybody goes on to execute the challenge (the kernel
///         alone would let an approved one lapse unexecuted; the module does
///         not); let run out, it does not come again.
///
///         The holders' rewards. Either side can publish an epoch and either
///         side can cancel the other's inside its challenge window, and no veto
///         holds a cancellation up: it has to be faster than the claim it stops.
///         The agents are the ones whose stake is at risk, so the DAC has no
///         lane of its own here that they cannot contest. A cancelled epoch's
///         budget is back for the next one; nothing is lost but time.
contract DacAndAgentsTest is BnkrFixture {
    address indexOwner = makeAddr("index-owner");
    address holder = makeAddr("holder");
    address accomplice = makeAddr("accomplice");
    address thief = makeAddr("thief");
    address vault;

    DealHandle h;
    BnkrIndexManagerDeal deal_;
    IndexHolderRewards rewards;

    function setUp() public {
        setUpModule();
        vault = createStockIndexAs(indexOwner, "DACXW");

        (address[] memory components,) = stockBasket();
        AttachConfig memory c = AttachConfig({
            vault: vault,
            currentRebalancer: indexOwner,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 6000,
            expectedComponents: components,
            rewards: defaultRewards(), // a one-day challenge window for an epoch
            governance: defaultGovernance() // unlocked roles, a one hour wait, the DAC's veto on
        });
        h = createDeal(dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0));
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);

        vm.startPrank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(deal_));
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        vm.stopPrank();
        voteAndExecuteDacProposal(h.approvalProposalId);

        // Somebody on the agents' side holds 0.2% of the DAC's votes.
        vm.prank(founder);
        mainToken.transfer(accomplice, FOUNDER_ALLOCATION / 500);
        vm.prank(accomplice);
        mainToken.delegate(accomplice);
        vm.warp(block.timestamp + 1);
    }

    /*//////////////////////////////////////////////////////////////
                                 THE VETO
    //////////////////////////////////////////////////////////////*/

    function _veto(address who, uint256 proposalId) internal returns (uint256) {
        vm.prank(who);
        return dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.CAST_VETO_DEAL,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, proposalId)
            })
        );
    }

    function _handoverToTheThief() internal returns (uint256 proposalId, DealManagementProposal proposal) {
        vm.prank(agent);
        proposalId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.TRANSFER_REBALANCER, target: thief, i: 0, data: ""})
            );
        proposal = DealManagementProposal(Deal(h.dealAddr).getProposal(proposalId));
    }

    /// A challenge opened before the agents have even voted is as good as any:
    /// the DAC approves it, and the proposal is stopped for good.
    function test_veto_openedBeforeTheAgentsVote_andApproved_stopsTheProposalForGood() public {
        (uint256 proposalId, DealManagementProposal proposal) = _handoverToTheThief();

        // Any holder with a tenth of a percent opens it, the moment the proposal exists.
        uint256 challengeId = _veto(accomplice, proposalId);
        voteAndExecuteDacProposal(challengeId);

        // The agents pass their proposal all the same, and wait the hour out.
        vm.prank(agent);
        IVoting(address(proposal)).vote(true);
        vm.warp(block.timestamp + deal_.executionDelay() + 1);
        vm.expectRevert();
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);

        vm.warp(block.timestamp + 30 days);
        vm.expectRevert();
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_), "the index stays with the DAC's deal");
    }

    /// The DAC votes the challenge through and nobody executes it. The kernel
    /// holds the proposal only while the challenge can still be executed, a day
    /// by default; after that it would let the handover through, its one
    /// challenge spent. The DAC's vote is what counts here: the proposal stays
    /// stopped.
    function test_veto_votedThroughButNeverExecuted_stillStopsTheProposalForGood() public {
        (uint256 proposalId, DealManagementProposal proposal) = _handoverToTheThief();
        uint256 challengeId = _veto(accomplice, proposalId);

        voteDacProposal(challengeId, true); // approved; nobody executes it
        vm.prank(agent);
        IVoting(address(proposal)).vote(true);

        // Held by the kernel while the challenge can still be executed...
        vm.warp(vm.getBlockTimestamp() + deal_.executionDelay() + 1);
        vm.expectRevert(DACErrorsLib.ProposalNotExecutable.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);

        // ...and by the deal once it no longer can.
        vm.warp(vm.getBlockTimestamp() + dac.getVotingConfig().executionValidityDuration);
        vm.expectRevert();
        dac.executeDACProposal(challengeId);
        vm.expectRevert(BnkrRewardsDealBase.Vetoed.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);

        assertEq(REBALANCER.pendingRebalancerOf(vault), address(0), "nothing was offered to anybody");
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_));
    }

    /// The same for a proposal of the kernel's own kinds: here, the agents
    /// changing how long their proposals stay executable.
    function test_veto_votedThroughButNeverExecuted_stopsAKernelProposalToo() public {
        VotingConfig memory config = Deal(h.dealAddr).votingConfig();
        config.executionValidityDuration = 30 days;
        vm.prank(agent);
        uint256 proposalId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: AbstractDealManagementType.UPDATE_VOTING_CONFIG,
                    target: address(0),
                    i: 0,
                    data: abi.encode(config)
                })
            );
        DealManagementProposal proposal = DealManagementProposal(Deal(h.dealAddr).getProposal(proposalId));
        uint256 challengeId = _veto(accomplice, proposalId);
        voteDacProposal(challengeId, true);
        vm.prank(agent);
        IVoting(address(proposal)).vote(true);

        vm.warp(vm.getBlockTimestamp() + dac.getVotingConfig().executionValidityDuration + 1);
        vm.expectRevert(BnkrRewardsDealBase.Vetoed.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(
            Deal(h.dealAddr).votingConfig().executionValidityDuration, dac.getVotingConfig().executionValidityDuration
        );
    }

    function test_veto_thereIsOnePerProposal_ifTheDacLetsItRunOutNothingButTheWaitIsLeft() public {
        // The agents propose to hand the index's rebalancer role to an address of their own...
        vm.prank(agent);
        uint256 proposalId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.TRANSFER_REBALANCER, target: thief, i: 0, data: ""})
            );
        DealManagementProposal proposal = DealManagementProposal(Deal(h.dealAddr).getProposal(proposalId));

        // ...and somebody opens the DAC's challenge to it at once, while nobody has voted.
        // That challenge is the DAC's vote on this proposal, and the DAC lets it pass by.
        uint256 challengeId = _veto(accomplice, proposalId);
        address challenge = dac.getProposalVoting(challengeId);

        // The proposal has not passed and sits there for the whole voting period.
        // The agents vote in its last second.
        vm.warp(proposal.endTime());
        vm.prank(agent);
        IVoting(address(proposal)).vote(true);
        assertEq(proposal.resolutionTime(), block.timestamp, "passed now");

        // The wait starts here: one hour "the DAC has to veto it".
        // One block later the DAC's majority holder tries. The only challenge slot is taken...
        vm.warp(block.timestamp + 2);
        vm.prank(founder);
        vm.expectRevert(DACErrorsLib.ProposalAlreadyChallenged.selector);
        dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.CAST_VETO_DEAL,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, proposalId)
            })
        );
        // ...and the challenge that holds it has just run out.
        vm.prank(founder);
        vm.expectRevert(DACErrorsLib.VotingEnded.selector);
        IVoting(challenge).vote(true);

        // Nothing holds the proposal but the module's own wait.
        vm.expectPartialRevert(BnkrRewardsDealBase.ExecutionDelayNotPassed.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);

        // When the hour is over the handover goes through, unvetoed and for good.
        vm.warp(proposal.resolutionTime() + deal_.executionDelay());
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(REBALANCER.pendingRebalancerOf(vault), thief);
        vm.prank(thief);
        REBALANCER.acceptRebalancer(vault);
        assertEq(REBALANCER.rebalancerOf(vault), thief, "the index has left the DAC");
    }

    /*//////////////////////////////////////////////////////////////
                           THE HOLDERS' REWARDS
    //////////////////////////////////////////////////////////////*/

    function test_cancellation_theAgentsCancelAnEpochTheDacPublished_andNoVetoHoldsThatUp() public {
        fundUsdc(address(rewards), 100e6);
        skipBlocks(100);

        // The DAC publishes the holders' epoch itself, by message.
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(holder, address(USDC), 100e6);
        bytes memory epoch = publishEpochParams(rewards, Merkle.root(leaves), address(USDC), 100e6).data;
        sendDacMessage(h.dealId, BnkrDealMessage.PUBLISH_EPOCH, epoch);
        assertEq(rewards.epochCount(), 1);
        assertEq(rewards.budget(address(USDC)), 0, "set aside for the holders");

        // One staker undoes it.
        vm.prank(agent);
        uint256 cancelId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.CANCEL_EPOCH, target: address(0), i: bytes32(uint256(1)), data: ""
                })
            );
        // The DAC cannot challenge a cancellation.
        vm.prank(founder);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.CAST_VETO_DEAL,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, cancelId)
            })
        );
        vm.warp(block.timestamp + 1);
        address cancellation = Deal(h.dealAddr).getProposal(cancelId);
        vm.prank(agent);
        IVoting(cancellation).vote(true);
        Deal(h.dealAddr).executeStakedAgentProposal(cancelId);

        assertTrue(rewards.epoch(1).cancelled, "the DAC's epoch is gone");
        assertEq(rewards.budget(address(USDC)), 100e6, "the budget is back, for the next epoch: nothing is lost");

        // The claim the DAC meant to open never opens.
        vm.warp(block.timestamp + 1 days);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(1, holder, address(USDC), 100e6, new bytes32[](0));
        vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        rewards.claim(claims);
    }

    function test_cancellation_passedAheadOfItsEpoch_worksOnWhateverEpochGetsThatNumber() public {
        fundUsdc(address(rewards), 100e6);
        skipBlocks(100);
        assertEq(rewards.epochCount(), 0, "no epoch exists");

        // The agents pass the cancellation of epoch 1, which does not exist.
        vm.prank(agent);
        uint256 cancelId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.CANCEL_EPOCH, target: address(0), i: bytes32(uint256(1)), data: ""
                })
            );
        vm.warp(vm.getBlockTimestamp() + 1);
        address cancellation = Deal(h.dealAddr).getProposal(cancelId);
        vm.prank(agent);
        IVoting(cancellation).vote(true);

        // Now it only fails, and failing leaves it executable.
        vm.expectRevert(IndexHolderRewards.EpochNotFound.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(cancelId);

        // The DAC itself publishes a correct epoch, by message.
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(holder, address(USDC), 100e6);
        address[] memory tokens = new address[](1);
        tokens[0] = address(USDC);
        uint256[] memory totals = new uint256[](1);
        totals[0] = 100e6;
        sendDacMessage(
            h.dealId,
            BnkrDealMessage.PUBLISH_EPOCH,
            abi.encode(
                Merkle.root(leaves),
                rewards.nextFromBlock(),
                uint64(vm.getBlockNumber() - 1),
                tokens,
                totals,
                "ipfs://x"
            )
        );
        assertEq(rewards.epochCount(), 1);
        assertFalse(rewards.epoch(1).cancelled);

        // Anybody at all withdraws it with the agents' old proposal.
        vm.prank(makeAddr("anybody"));
        Deal(h.dealAddr).executeStakedAgentProposal(cancelId);
        assertTrue(rewards.epoch(1).cancelled, "the DAC's epoch is gone, and no veto applies to a cancellation");
    }
}
