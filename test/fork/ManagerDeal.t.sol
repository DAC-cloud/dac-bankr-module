// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader, BankrErrors} from "./BaseFork.sol";
import {DealParams, ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {BnkrIndexModuleFactory} from "../../src/BnkrIndexModuleFactory.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IDealCellAdapter} from "dac-cloud/kernel/interfaces/IDealCellAdapter.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DealState} from "dac-cloud/kernel/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {DACEventsLib} from "dac-cloud/interfaces/DACEventsLib.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {ModeConfig, ModeView, PlanView, Target, IIndexVault} from "../../src/bankr/IBankr.sol";
import {
    AttachConfig,
    RewardsConfig,
    TimeUnlockConfig,
    BnkrDealType,
    BnkrEvaluatorType,
    BnkrProposalType,
    BnkrDealMessage
} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexDealBase} from "../../src/deals/BnkrIndexDealBase.sol";
import {BnkrRewardsDealBase} from "../../src/deals/BnkrRewardsDealBase.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";
import {TimeUnlockEvaluator} from "../../src/evaluators/TimeUnlockEvaluator.sol";
import {Merkle} from "../base/Merkle.sol";
import {evenUnlock} from "../../script/common/TimeUnlock.sol";

/// @notice The existing-index deal against live Bankr contracts: a founder creates
///         a stock index the normal way, hands it over, and the DAC governs it.
contract ManagerDealTest is BnkrFixture {
    address indexOwner = makeAddr("index-owner");
    address holder = makeAddr("holder");
    address holder2 = makeAddr("holder-2");
    address keeper = makeAddr("keeper");
    address vault;

    DealHandle h;
    BnkrIndexManagerDeal deal_;
    IndexHolderRewards rewards;

    uint8 constant PLAN_NOTICE = 1;
    uint8 constant PLAN_CANCELLED = 6;

    function setUp() public {
        setUpModule();
        vault = createStockIndexAs(indexOwner, "DACXT");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _attachConfig() internal view returns (AttachConfig memory c) {
        (address[] memory components,) = stockBasket();
        c = AttachConfig({
            vault: vault,
            currentRebalancer: indexOwner,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 6000,
            expectedComponents: components,
            rewards: defaultRewards(),
            governance: defaultGovernance()
        });
    }

    function _createDeal(AttachConfig memory c, uint256 funding) internal {
        h = createDeal(dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), funding));
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
    }

    function _handOver() internal {
        vm.startPrank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(deal_));
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        vm.stopPrank();
    }

    function _activate() internal {
        voteAndExecuteDacProposal(h.approvalProposalId);
    }

    function _activeDeal(uint256 funding) internal {
        _createDeal(_attachConfig(), funding);
        _handOver();
        _activate();
    }

    function _proposeRebalance() internal returns (uint256 proposalId) {
        vm.prank(agent);
        proposalId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.PROPOSE_REBALANCE,
                    target: address(0),
                    i: 0,
                    data: abi.encode(stockSwapTargets())
                })
            );
    }

    function _voteAndExecute(uint256 proposalId) internal {
        vm.warp(block.timestamp + 1);
        address proposal = Deal(h.dealAddr).getProposal(proposalId);
        vm.prank(agent);
        IVoting(proposal).vote(true);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
    }

    /*//////////////////////////////////////////////////////////////
                              FULL LIFECYCLE
    //////////////////////////////////////////////////////////////*/

    function test_lifecycle_handoverFeesRewardsRebalance() public {
        // 1. The deal exists; nothing has been handed over, so the DAC cannot activate it.
        _createDeal(_attachConfig(), 500e6);
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.PENDING));
        assertEq(rewards.index(), vault);
        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(BankrErrors.NOT_INDEX_REBALANCER);
        dac.executeDACProposal(h.approvalProposalId);

        // 2. The owner hands over; the same approval now goes through and takes the role.
        _handOver();
        assertEq(REBALANCER.rebalancerOf(vault), indexOwner, "an offer only: the owner still holds the role");
        dac.executeDACProposal(h.approvalProposalId);

        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ACTIVE));
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_));
        assertTrue(IDealCell(h.dealCell).isApproved());

        // 3. The 500 USDC of DAC funding went into the index at activation.
        assertEq(USDC.balanceOf(address(deal_)), 0);
        assertEq(deal_.pendingInvestment(), 0);
        assertEq(IERC20(vault).balanceOf(address(deal_)), deal_.investedShares());
        assertGt(deal_.investedShares(), 300e18);
        emit log_named_decimal_uint("shares bought with 500 USDC of DAC funding", deal_.investedShares(), 18);

        // 4. The public buys the index and simply holds it. Two holders, 3 to 1.
        Trader buyer = newTrader(10_000e6);
        uint256 bought = buy(buyer, vault, 10_000e6);
        buyer.exec(vault, abi.encodeCall(IERC20.transfer, (holder, bought * 3 / 4)));
        buyer.exec(vault, abi.encodeCall(IERC20.transfer, (holder2, bought - bought * 3 / 4)));

        // 5. Fees: 20% joins the holders' budget, the rest returns to the treasury through the DealCell.
        uint256 claimable = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        assertEq(claimable, (500e6 + 10_000e6) * 50 / 10_000 * 60 / 100, "60% of the 0.5% fee on both buys");
        address treasury = dac.getAssetController();
        uint256 treasuryBefore = USDC.balanceOf(treasury);

        vm.prank(makeAddr("anyone"));
        deal_.claimFees();

        uint256 feeBudget = claimable * 2_000 / 10_000;
        assertEq(rewards.budget(address(USDC)), feeBudget);
        assertEq(USDC.balanceOf(treasury) - treasuryBefore, claimable - feeBudget);
        assertEq(
            IDealCell(h.dealCell).getReturnedCapital(address(USDC)),
            claimable - feeBudget,
            "counted as returned capital"
        );
        assertEq(USDC.balanceOf(address(deal_)), 0);

        // 6. An agent proposes a stock swap; governance passes it; Bankr gives 48h notice.
        _voteAndExecute(_proposeRebalance());
        PlanView memory plan = REBALANCER.planOf(vault);
        assertEq(plan.status, PLAN_NOTICE);
        assertEq(plan.startAt, block.timestamp + 48 hours);
        assertEq(plan.targets[4].token, AAPL);

        // 7. The fast path cancels it.
        passAgentProposal(
            h.dealAddr, ProposalParams({typ: BnkrProposalType.CANCEL_PLAN, target: address(0), i: 0, data: ""})
        );
        assertEq(REBALANCER.planOf(vault).status, PLAN_CANCELLED);

        // 8. One evaluator cycle later the returned fees unlock rewards.
        skipBlocks(30 days / 2);
        uint256 votableBefore = dealManager.totalReleasedVotable();
        vm.expectEmit(true, true, true, true);
        emit DACEventsLib.DealRewardPoolAllocated(address(dac), h.dealId, h.dealAddr, 25_000e18);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);

        // Fees beat the projection, so the cycle unlocks its full 10%: 100,000 MAIN.
        DealState memory state = dealManager.state(h.dealCell);
        assertEq(state.rewardsUnlocked, 100_000e18);
        assertEq(deal_.pendingPool(), 25_000e18, "a quarter is the holders' pool");

        // 9. Anyone moves the pool into the holders' budget.
        vm.prank(keeper);
        deal_.distributeRewardPool(0);
        assertEq(deal_.pendingPool(), 0);
        assertEq(rewards.budget(address(mainToken)), 25_000e18);
        assertEq(
            dealManager.totalReleasedVotable(), votableBefore, "MAIN waiting in the rewards contract is not votable"
        );

        // 10. Agents get the other three quarters.
        vm.prank(agent);
        IDealCell(h.dealCell).claimMainToken(0);
        assertEq(mainToken.balanceOf(agent), 75_000e18);

        // 11. The agents publish who is owed what for the blocks so far: an
        //     allocation worked out off-chain from the index's transfer history.
        bytes32[] memory leaves = new bytes32[](4);
        leaves[0] = Merkle.leaf(holder, address(USDC), feeBudget * 3 / 4);
        leaves[1] = Merkle.leaf(holder, address(mainToken), 18_750e18);
        leaves[2] = Merkle.leaf(holder2, address(USDC), feeBudget - feeBudget * 3 / 4);
        leaves[3] = Merkle.leaf(holder2, address(mainToken), 6_250e18);
        _publishTwoTokenEpoch(Merkle.root(leaves), feeBudget, 25_000e18);

        assertEq(rewards.epochCount(), 1);
        assertEq(rewards.budget(address(USDC)), 0, "set aside for the epoch");
        assertEq(rewards.budget(address(mainToken)), 0);

        // 12. After the challenge window anyone claims for a holder. The holder
        //     never moved the index token and sends no transaction.
        vm.warp(block.timestamp + 1 days);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](2);
        claims[0] = IndexHolderRewards.Claim(1, holder, address(USDC), feeBudget * 3 / 4, Merkle.proof(leaves, 0));
        claims[1] = IndexHolderRewards.Claim(1, holder, address(mainToken), 18_750e18, Merkle.proof(leaves, 1));
        vm.prank(keeper);
        rewards.claim(claims);

        assertEq(USDC.balanceOf(holder), feeBudget * 3 / 4);
        assertEq(mainToken.balanceOf(holder), 18_750e18);
        assertEq(IERC20(vault).balanceOf(holder), bought * 3 / 4, "the index token stayed in the holder's wallet");
        assertEq(
            dealManager.totalReleasedVotable(),
            votableBefore + 75_000e18 + 18_750e18,
            "MAIN becomes votable only once agents and holders have claimed it"
        );
    }

    function _publishTwoTokenEpoch(bytes32 root, uint256 usdcTotal, uint256 mainTotal) internal {
        address[] memory tokens = new address[](2);
        tokens[0] = address(USDC);
        tokens[1] = address(mainToken);
        uint256[] memory totals = new uint256[](2);
        totals[0] = usdcTotal;
        totals[1] = mainTotal;
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.PUBLISH_EPOCH,
                target: address(0),
                i: 0,
                data: abi.encode(
                    root, rewards.nextFromBlock(), uint64(block.number - 1), tokens, totals, "ipfs://allocations"
                )
            })
        );
    }

    /*//////////////////////////////////////////////////////////////
                    ACTIVATION ONLY ON THE AGREED TERMS
    //////////////////////////////////////////////////////////////*/

    function _expectActivationRevert(AttachConfig memory c, bool setRecipient, bytes4 expectedError) internal {
        _createDeal(c, 0);
        vm.startPrank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(deal_));
        if (setRecipient) FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        vm.stopPrank();

        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(expectedError);
        dac.executeDACProposal(h.approvalProposalId);

        // Nothing moved: the owner still holds the index.
        assertEq(REBALANCER.rebalancerOf(vault), indexOwner);
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.PENDING));
        // Take the fee recipient back for the next case.
        if (setRecipient) {
            vm.prank(indexOwner);
            deal_.reclaim();
        }
    }

    function test_activation_revertsWhenTheLiveIndexDiffersFromTheTerms() public {
        AttachConfig memory c = _attachConfig();
        c.expectedFeeBps = 25;
        _expectActivationRevert(c, true, BnkrIndexManagerDeal.IndexTermsMismatch.selector);

        c = _attachConfig();
        c.expectedCreatorShareBps = 4936;
        _expectActivationRevert(c, true, BnkrIndexManagerDeal.IndexTermsMismatch.selector);

        c = _attachConfig();
        c.expectedComponents[4] = AAPL;
        _expectActivationRevert(c, true, BnkrIndexManagerDeal.ComponentsMismatch.selector);

        c = _attachConfig();
        _expectActivationRevert(c, false, BnkrIndexManagerDeal.FeeRecipientMissing.selector);
    }

    function test_activation_componentOrderDoesNotMatter() public {
        AttachConfig memory c = _attachConfig();
        (c.expectedComponents[0], c.expectedComponents[4]) = (c.expectedComponents[4], c.expectedComponents[0]);
        _createDeal(c, 0);
        _handOver();
        _activate();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ACTIVE));
    }

    function test_ownerCanWithdrawTheOfferUntilActivation() public {
        _createDeal(_attachConfig(), 0);
        _handOver();

        // The offer is withdrawn at Bankr directly; the deal never held the role.
        vm.prank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(0));

        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(BankrErrors.NOT_INDEX_REBALANCER);
        dac.executeDACProposal(h.approvalProposalId);
        assertEq(REBALANCER.rebalancerOf(vault), indexOwner);
    }

    function test_zeroCapitalDeal_activatesWithRewardsOnly() public {
        _activeDeal(0);
        assertEq(deal_.investedShares(), 0);
        assertEq(dealManager.state(h.dealCell).rewardsLimit, REWARDS_LIMIT);
    }

    /*//////////////////////////////////////////////////////////////
                         BEFORE ACTIVATION: RECLAIM
    //////////////////////////////////////////////////////////////*/

    function test_reclaim_returnsFeeRecipientAndAccruedFees() public {
        _createDeal(_attachConfig(), 0);
        _handOver();

        // Trades while the deal is the recipient but not yet active.
        Trader buyer = newTrader(2_000e6);
        buy(buyer, vault, 2_000e6);
        uint256 accrued = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        assertEq(accrued, 6e6);

        // Nobody can push those fees into the DAC, and only the owner can reclaim for now.
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.claimFees();
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        deal_.reclaim();

        uint256 ownerBefore = USDC.balanceOf(indexOwner);
        vm.prank(indexOwner);
        deal_.reclaim();

        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner);
        assertEq(USDC.balanceOf(indexOwner) - ownerBefore, accrued);
        assertEq(REBALANCER.rebalancerOf(vault), indexOwner);

        // A reclaimed deal can never activate, even though the offer is still standing.
        assertEq(REBALANCER.pendingRebalancerOf(vault), address(deal_));
        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        dac.executeDACProposal(h.approvalProposalId);

        // Calling it off again changes nothing: there is nothing left here to give back.
        vm.prank(makeAddr("anyone"));
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner);
    }

    /// A deal is for an index that exists. For one still to be created, the
    /// party the index goes back to would be the proposer's word alone: the
    /// creator who then made the index for the deal would find it the
    /// proposer's to call off and keep.
    function test_create_refusesAnIndexThatDoesNotExistYet() public {
        address creator = makeAddr("creator");
        AttachConfig memory c = _attachConfig();
        c.vault = FACTORY.predictVault(creator, keccak256("DACXP"));
        c.currentRebalancer = agent; // the proposer names itself
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        vm.expectRevert(BnkrIndexManagerDeal.NotAnIndex.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);

        c.vault = makeAddr("not-an-index");
        c.currentRebalancer = indexOwner;
        p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        vm.expectRevert(BnkrIndexManagerDeal.NotAnIndex.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);
    }

    function test_create_refusesAFalsePreviousOwner() public {
        // Whoever proposes the deal writes `currentRebalancer`, and a reclaim pays
        // the index's fees to it. Naming anybody but the index's real rebalancer
        // is refused before the owner can be talked into handing anything over.
        AttachConfig memory c = _attachConfig();
        c.currentRebalancer = agent;
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        vm.expectRevert(BnkrIndexManagerDeal.NotTheRebalancer.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);
    }

    function test_create_onlyThroughADacsDealManager() public {
        // A deal the factory made for an outsider would look genuine to an
        // index's owner while answering to the outsider's own "DealCell".
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(_attachConfig()), 0);
        VotingConfig memory votingConfig = dac.getVotingConfig();
        address attacker = makeAddr("attacker");
        vm.expectRevert(BnkrIndexModuleFactory.NotDealManager.selector);
        vm.prank(attacker);
        module.deployDeal(7, p, address(dac), attacker, votingConfig);
    }

    function test_reclaim_theIndexToWhoeverHoldsIt_theFeeRoleToWhoeverGaveIt() public {
        _createDeal(_attachConfig(), 0);
        _handOver();
        assertEq(deal_.feeFrom(), indexOwner, "noted when the deal was made");

        // The index changes hands at Bankr while the deal is still waiting.
        address newOwner = makeAddr("new-owner");
        vm.prank(indexOwner);
        REBALANCER.transferRebalancer(vault, newOwner);
        vm.prank(newOwner);
        REBALANCER.acceptRebalancer(vault);

        // Nobody else calls the deal off before the DAC's time to approve it is up.
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        vm.prank(makeAddr("anyone"));
        deal_.reclaim();

        // Whoever holds the index now can. The fee role is not theirs: it goes
        // back to the party that made the deal its recipient.
        uint256 snapshot = vm.snapshotState();
        vm.prank(newOwner);
        deal_.reclaim();
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner);
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));

        // And so can that party: what it handed over is still its own to take back.
        vm.revertToState(snapshot);
        vm.prank(indexOwner);
        deal_.reclaim();
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner);
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));
    }

    function test_reclaim_byAnyoneOnceTheApprovalDeadlineHasPassed() public {
        _createDeal(_attachConfig(), 0);
        _handOver();

        vm.warp(IDealCell(h.dealCell).approveDeadline() + 1);
        vm.prank(makeAddr("anyone"));
        deal_.reclaim();
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner, "the destination is fixed");
    }

    /*//////////////////////////////////////////////////////////////
                             OTHER PEOPLE'S INDEXES
    //////////////////////////////////////////////////////////////*/

    function test_autoIndex_isMovedToManualOnActivation() public {
        // BSTACK: a crypto index in Auto mode whose owner keeps the fees.
        AttachConfig memory c = AttachConfig({
            vault: BSTACK,
            currentRebalancer: BSTACK_OWNER,
            requireFeeRecipient: false,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 4285,
            expectedComponents: new address[](0),
            rewards: defaultRewards(),
            governance: defaultGovernance()
        });
        _createDeal(c, 0);
        vm.prank(BSTACK_OWNER);
        REBALANCER.transferRebalancer(BSTACK, address(deal_));
        _activate();

        ModeView memory m = REBALANCER.modeOf(BSTACK);
        assertEq(m.current.mode, 2, "still Auto for now");
        assertEq(m.pending.mode, 1, "Manual requested");
        assertEq(m.pendingEffectiveAt, block.timestamp + 48 hours);

        // No rebalance proposal can even be created until Manual has taken effect.
        Target[] memory targets = new Target[](0);
        vm.prank(agent);
        vm.expectRevert(BankrErrors.NOT_MANUAL);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(targets)
                })
            );

        vm.warp(m.pendingEffectiveAt);
        REBALANCER.applyMode(BSTACK);
        assertEq(REBALANCER.modeOf(BSTACK).current.mode, 1);

        // The owner kept the fees, so there is nothing for this deal to claim.
        deal_.claimFees();
        assertEq(IDealCell(h.dealCell).getReturnedCapital(address(USDC)), 0);
    }

    function test_cryptoIndex_attachCancelTheRunningPlanAndRebalance() public {
        // BBULL: a crypto index with a Bankr-native holder share, and at the
        // fork block a plan of its owner's still in progress, which a new plan
        // waits for.
        AttachConfig memory c = AttachConfig({
            vault: BBULL,
            currentRebalancer: BBULL_OWNER,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 5121,
            expectedComponents: IIndexVault(BBULL).components(),
            rewards: defaultRewards(),
            governance: defaultGovernance()
        });
        _createDeal(c, 0);
        vm.startPrank(BBULL_OWNER);
        REBALANCER.transferRebalancer(BBULL, address(deal_));
        FEE_SPLITTER.setCreatorRecipient(BBULL, address(deal_));
        vm.stopPrank();
        _activate();

        // Move 2% of weight between the first two components.
        address[] memory comps = IIndexVault(BBULL).components();
        Target[] memory targets = new Target[](comps.length);
        for (uint256 i = 0; i < comps.length; i++) {
            targets[i] = Target({token: comps[i], weightBps: IIndexVault(BBULL).targetWeightBps(comps[i])});
        }
        targets[0].weightBps += 200;
        targets[1].weightBps -= 200;

        // The plan the deal inherited goes on under it until the agents stop it.
        uint8 inherited = REBALANCER.planOf(BBULL).status;
        assertTrue(inherited != 0 && inherited != PLAN_CANCELLED, "a plan in progress");
        passAgentProposal(
            h.dealAddr, ProposalParams({typ: BnkrProposalType.CANCEL_PLAN, target: address(0), i: 0, data: ""})
        );
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(targets)
            })
        );
        assertEq(REBALANCER.planOf(BBULL).status, PLAN_NOTICE);
    }

    /*//////////////////////////////////////////////////////////////
                           PROPOSALS: PRE-CHECKS
    //////////////////////////////////////////////////////////////*/

    function _expectCreateRevert(ProposalParams memory params, bytes4 expectedError) internal {
        vm.prank(agent);
        vm.expectPartialRevert(expectedError);
        Deal(h.dealAddr).createStakedAgentProposal(params);
    }

    function test_badProposalsFailBeforeAnyVote() public {
        _activeDeal(0);

        // Weights that do not add up: Bankr's own check, surfaced at creation.
        Target[] memory targets = stockSwapTargets();
        targets[0].weightBps = 2400;
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(targets)
            }),
            BankrErrors.INVALID_TARGETS
        );

        // The basket as it is: below Bankr's 1% minimum turnover.
        (address[] memory components, uint16[] memory weights) = stockBasket();
        targets = new Target[](5);
        for (uint256 i = 0; i < 5; i++) {
            targets[i] = Target({token: components[i], weightBps: weights[i]});
        }
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(targets)
            }),
            BankrErrors.TURNOVER_TOO_LOW
        );

        // A token Bankr does not list.
        targets = stockSwapTargets();
        targets[4].token = address(mainToken);
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(targets)
            }),
            BankrErrors.INVALID_TARGETS
        );

        // Money the deal does not have.
        _expectCreateRevert(
            ProposalParams({typ: BnkrProposalType.INVEST, target: address(0), i: bytes32(uint256(1e6)), data: ""}),
            BnkrRewardsDealBase.InsufficientIdleBalance.selector
        );
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.FUND_REWARDS, target: address(USDC), i: bytes32(uint256(100e6)), data: ""
            }),
            BnkrRewardsDealBase.InsufficientIdleBalance.selector
        );

        // A rewards epoch that hands out more than the holders' budget holds.
        skipBlocks(10);
        _expectCreateRevert(
            publishEpochParams(rewards, keccak256("root"), address(USDC), 1e6),
            IndexHolderRewards.InsufficientBudget.selector
        );

        // A holder fee share above the cap, and a zero fee recipient.
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.SET_HOLDER_FEE_SHARE, target: address(0), i: bytes32(uint256(5_001)), data: ""
            }),
            DACErrorsLib.NotAllowed.selector
        );
        _expectCreateRevert(
            ProposalParams({typ: BnkrProposalType.SET_FEE_RECIPIENT, target: address(0), i: 0, data: ""}),
            DACErrorsLib.NotAllowed.selector
        );

        // A type this module does not define.
        _expectCreateRevert(
            ProposalParams({typ: bytes4(0xdeadbeef), target: address(0), i: 0, data: ""}),
            DACErrorsLib.ProposalNotSupported.selector
        );

        // The dry run left no trace: a valid plan can still be proposed.
        assertEq(REBALANCER.planOf(vault).status, 0);
        _voteAndExecute(_proposeRebalance());
        assertEq(REBALANCER.planOf(vault).status, PLAN_NOTICE);

        // One plan at a time.
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(stockSwapTargets())
            }),
            BankrErrors.PLAN_IN_PROGRESS
        );
    }

    /*//////////////////////////////////////////////////////////////
                         DAC OVERSIGHT: VETO, MESSAGES
    //////////////////////////////////////////////////////////////*/

    function test_dacChallenge_blocksARebalanceProposal() public {
        _activeDeal(0);
        uint256 proposalId = _proposeRebalance();

        // Main-token holders open a challenge while the agents' proposal is pending.
        vm.prank(founder);
        uint256 challengeId = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.CAST_VETO_DEAL,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, proposalId)
            })
        );

        vm.warp(block.timestamp + 1);
        address proposal = Deal(h.dealAddr).getProposal(proposalId);
        vm.prank(agent);
        IVoting(proposal).vote(true);

        // Passed by the agents, but held until the DAC has decided.
        vm.expectRevert(DACErrorsLib.ProposalNotExecutable.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);

        voteAndExecuteDacProposal(challengeId);
        vm.expectRevert(DACErrorsLib.ProposalNotExecutable.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(REBALANCER.planOf(vault).status, 0, "no plan was ever proposed at Bankr");
    }

    function test_cancelPlan_cannotBeChallenged() public {
        _activeDeal(0);
        _voteAndExecute(_proposeRebalance());

        vm.prank(agent);
        uint256 proposalId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.CANCEL_PLAN, target: address(0), i: 0, data: ""})
            );

        vm.prank(founder);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.CAST_VETO_DEAL,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, proposalId)
            })
        );
    }

    /*//////////////////////////////////////////////////////////////
                       THE WAIT BEFORE EXECUTION
    //////////////////////////////////////////////////////////////*/

    function _vote(uint256 proposalId) internal {
        vm.warp(block.timestamp + 1);
        address proposal = Deal(h.dealAddr).getProposal(proposalId);
        vm.prank(agent);
        IVoting(proposal).vote(true);
    }

    function _propose(bytes4 typ, address target, bytes32 i, bytes memory data) internal returns (uint256 proposalId) {
        vm.prank(agent);
        proposalId =
            Deal(h.dealAddr).createStakedAgentProposal(ProposalParams({typ: typ, target: target, i: i, data: data}));
        _vote(proposalId);
    }

    function test_delay_managingTheIndexDoesNotWait() public {
        _activeDeal(0);

        // A rebalance, like everything that can be put right later, is
        // executable in the moment it has passed.
        uint256 proposalId = _proposeRebalance();
        _vote(proposalId);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(REBALANCER.planOf(vault).status, PLAN_NOTICE, "plan in notice");

        Deal(h.dealAddr).executeStakedAgentProposal(_propose(BnkrProposalType.CANCEL_PLAN, address(0), 0, ""));
        assertEq(REBALANCER.planOf(vault).status, PLAN_CANCELLED, "plan cancelled");

        Deal(h.dealAddr)
            .executeStakedAgentProposal(
                _propose(BnkrProposalType.SET_HOLDER_FEE_SHARE, address(0), bytes32(uint256(3_000)), "")
            );
        assertEq(deal_.holderFeeShareBps(), 3_000);

        Deal(h.dealAddr)
            .executeStakedAgentProposal(
                _propose(
                    BnkrProposalType.SET_MODE, address(0), 0, abi.encode(ModeConfig({mode: 0, rule: 0, driftBps: 0}))
                )
            );
    }

    function test_delay_handingARoleToSomebodyElseWaits() public {
        _activeDeal(0);
        assertEq(deal_.executionDelay(), EXECUTION_DELAY);
        uint256 proposalId = _propose(BnkrProposalType.TRANSFER_REBALANCER, agent, 0, "");
        uint256 executableAt = block.timestamp + EXECUTION_DELAY;

        // Passed, but not executable yet: Bankr's handovers cannot be undone,
        // and this is the DAC's time to veto one.
        vm.expectRevert(abi.encodeWithSelector(BnkrRewardsDealBase.ExecutionDelayNotPassed.selector, executableAt));
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        vm.warp(executableAt - 1);
        vm.expectRevert(abi.encodeWithSelector(BnkrRewardsDealBase.ExecutionDelayNotPassed.selector, executableAt));
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(REBALANCER.pendingRebalancerOf(vault), address(0), "nothing offered yet");

        // Refusing it early cost the proposal nothing: it executes when its time comes.
        vm.warp(executableAt);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(REBALANCER.pendingRebalancerOf(vault), agent);

        // The fee recipient is a role too.
        uint256 feeId = _propose(BnkrProposalType.SET_FEE_RECIPIENT, agent, 0, "");
        vm.expectPartialRevert(BnkrRewardsDealBase.ExecutionDelayNotPassed.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(feeId);
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), address(deal_));
    }

    function test_create_refusesNoWaitOrOneThatCannotFit() public {
        uint256 window = dac.getVotingConfig().executionValidityDuration;
        AttachConfig memory c = _attachConfig();

        c.governance.executionDelay = 0;
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        vm.expectRevert(BnkrRewardsDealBase.InvalidExecutionDelay.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);

        c.governance.executionDelay = uint64(window / 2 + 1);
        p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        vm.expectRevert(BnkrRewardsDealBase.InvalidExecutionDelay.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);
    }

    function test_create_needsTheDacsVeto_unlessTheRolesAreLocked() public {
        // The wait before a handover is the DAC's time to veto it. In a deal
        // the DAC cannot veto, it would be a wait for nothing.
        AttachConfig memory c = _attachConfig();
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        p.vetoEnabled = false;
        vm.expectRevert(BnkrRewardsDealBase.VetoRequired.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);

        // With locked roles there is no handover to veto.
        c.governance = lockedGovernance();
        p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        p.vetoEnabled = false;
        vm.prank(agent);
        (,, address dealAddr,) = dealManager.createDealProposal(p);
        assertTrue(BnkrIndexManagerDeal(dealAddr).rolesLocked());
    }

    /*//////////////////////////////////////////////////////////////
                               LOCKED ROLES
    //////////////////////////////////////////////////////////////*/

    /// @dev An active deal whose rewards unlock over 30 days, after which the kernel closes it.
    function _activeDealThatCloses(bool lockRoles) internal {
        AttachConfig memory c = _attachConfig();
        if (lockRoles) c.governance = lockedGovernance();
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        params.evaluatorModuleFactory = address(module);
        params.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        params.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        h = createDeal(params);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
        _handOver();
        _activate();
    }

    function test_theAgentsRewardsUnlockFromTheDacsApproval_notFromTheProposal() public {
        AttachConfig memory c = _attachConfig();
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        params.evaluatorModuleFactory = address(module);
        params.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        params.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, false));
        h = createDeal(params);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        stakeToDeal(agent, h.dealCell, 10_000);
        _handOver();
        TimeUnlockEvaluator evaluator = TimeUnlockEvaluator(h.evaluatorAddr);

        // The DAC takes five days to approve. Nothing has unlocked by then.
        vm.warp(block.timestamp + 5 days);
        assertEq(evaluator.start(), 0);
        assertEq(evaluator.vested(), 0);
        _activate();

        assertEq(evaluator.start(), IDealCell(h.dealCell).approvedAt());
        assertEq(evaluator.start(), block.timestamp);
        assertEq(evaluator.vested(), 0, "five days of voting earned nothing");

        vm.warp(block.timestamp + 15 days);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
        assertEq(
            IDealCell(h.dealCell).rewardsConvertedPct(), 0.5e18, "half the time since the approval, half the rewards"
        );
    }

    function _close() internal {
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
        assertTrue(IDealCell(h.dealCell).isClosed());
    }

    function _expectMessageRefused(bytes4 kind, bytes memory data) internal {
        vm.prank(founder);
        uint256 id = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.DEAL_MESSAGE,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, kind, data)
            })
        );
        voteDacProposal(id, true);
        vm.expectRevert(DACErrorsLib.MessageNotAccepted.selector);
        dac.executeDACProposal(id);
    }

    function test_locked_nobodyCanMoveARoleOut() public {
        _activeDealThatCloses(true);
        assertTrue(deal_.rolesLocked());

        // The agents have no proposal that moves a role out...
        bytes4[2] memory types = [BnkrProposalType.TRANSFER_REBALANCER, BnkrProposalType.SET_FEE_RECIPIENT];
        for (uint256 i = 0; i < types.length; i++) {
            vm.expectRevert(DACErrorsLib.ProposalNotSupported.selector);
            vm.prank(agent);
            Deal(h.dealAddr).createStakedAgentProposal(ProposalParams({typ: types[i], target: agent, i: 0, data: ""}));
        }
        // ...and the DAC no message that does.
        _expectMessageRefused(BnkrDealMessage.TRANSFER_REBALANCER, abi.encode(founder));
        _expectMessageRefused(BnkrDealMessage.SET_FEE_RECIPIENT, abi.encode(founder));

        // Managing the index is untouched: a rebalance goes through as ever.
        _voteAndExecute(_proposeRebalance());
        assertEq(REBALANCER.planOf(vault).status, PLAN_NOTICE);
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_));
    }

    function test_locked_theIndexGoesBackToItsOwnerWhenTheDealEnds() public {
        _activeDealThatCloses(true);
        Trader buyer = newTrader(2_000e6);
        buy(buyer, vault, 2_000e6);
        uint256 accrued = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        assertGt(accrued, 0);

        // While the deal runs it keeps the roles, whoever asks.
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        vm.prank(indexOwner);
        deal_.reclaim();

        _close();
        uint256 ownerBefore = USDC.balanceOf(indexOwner);

        // Anybody can send them back: the destination is fixed.
        vm.prank(makeAddr("anyone"));
        deal_.reclaim();

        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ENDED));
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner);
        // Bankr's rebalancer handover has two steps: the owner accepts.
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner);
        vm.prank(indexOwner);
        REBALANCER.acceptRebalancer(vault);
        assertEq(REBALANCER.rebalancerOf(vault), indexOwner);

        // What the index earned while the deal ran went to the DAC and its holders, not to the owner.
        assertEq(USDC.balanceOf(indexOwner), ownerBefore);
        assertEq(USDC.balanceOf(address(rewards)), accrued * 2_000 / 10_000);
        assertEq(IDealCell(h.dealCell).getReturnedCapital(address(USDC)), accrued - accrued * 2_000 / 10_000);

        // The deal has ended: it manages the index no more. It would still pass
        // on fees it was owed and could not claim; here there are none left.
        deal_.claimFees();
        assertEq(USDC.balanceOf(address(rewards)), accrued * 2_000 / 10_000);
        vm.expectRevert(DACErrorsLib.DealIsClosed.selector);
        vm.prank(agent);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.CANCEL_PLAN, target: address(0), i: 0, data: ""})
            );
        _expectMessageRefused(BnkrDealMessage.SET_MODE, abi.encode(ModeConfig({mode: 0, rule: 0, driftBps: 0})));
    }

    function test_locked_theOfferCanBeRepeatedUntilTheOwnerAccepts() public {
        _activeDealThatCloses(true);
        _close();
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ENDED));
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner);

        // Bankr's handover is an offer. Calling again repeats it, and changes nothing else.
        deal_.reclaim();
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner);
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ENDED));
    }

    function test_locked_theHoldersRewardsGoOnAfterTheDealHasEnded() public {
        _activeDealThatCloses(true);
        Trader buyer = newTrader(2_000e6);
        buy(buyer, vault, 2_000e6);
        _close();
        skipBlocks(10);

        // Giving the index back claims the last fees: the holders' share of them
        // arrives in the rewards contract in that very call.
        deal_.reclaim();
        uint256 budget = rewards.budget(address(USDC));
        assertGt(budget, 0);

        // The DAC publishes it. No agent is needed: they may all have left by now.
        (bytes32 root, bytes32[] memory leaves) = _soloEpoch(holder, budget);
        sendDacMessage(
            h.dealId, BnkrDealMessage.PUBLISH_EPOCH, publishEpochParams(rewards, root, address(USDC), budget).data
        );
        assertEq(rewards.epochCount(), 1);
        assertEq(rewards.budget(address(USDC)), 0);

        // An epoch must stay cancellable through its window, and it does.
        sendDacMessage(h.dealId, BnkrDealMessage.CANCEL_EPOCH, abi.encode(uint256(1)));
        assertEq(rewards.budget(address(USDC)), budget);

        // The agents' say ended with the deal: whoever of them stayed, with
        // whatever stake, proposes nothing any more.
        skipBlocks(10);
        ProposalParams memory byAgents = publishEpochParams(rewards, root, address(USDC), budget);
        vm.expectRevert(DACErrorsLib.DealIsClosed.selector);
        vm.prank(agent);
        Deal(h.dealAddr).createStakedAgentProposal(byAgents);

        // The DAC publishes again, and the holder is paid.
        sendDacMessage(h.dealId, BnkrDealMessage.PUBLISH_EPOCH, byAgents.data);
        vm.warp(block.timestamp + 1 days);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(2, holder, address(USDC), budget, Merkle.proof(leaves, 0));
        rewards.claim(claims);
        assertEq(USDC.balanceOf(holder), budget);
    }

    function test_locked_anEpochPublishedJustBeforeTheEndCanStillBeCancelled() public {
        _activeDealThatCloses(true);
        Trader buyer = newTrader(2_000e6);
        buy(buyer, vault, 2_000e6);
        deal_.claimFees();
        // Almost at the end, the agents publish an epoch that pays one of their own.
        vm.warp(block.timestamp + 30 days - 1 hours);
        skipBlocks(10);
        uint256 budget = rewards.budget(address(USDC));
        (bytes32 root,) = _soloEpoch(agent, budget);
        passAgentProposal(h.dealAddr, publishEpochParams(rewards, root, address(USDC), budget));

        // The deal is closed and its roles handed back while the epoch is still in its window.
        vm.warp(block.timestamp + 1 hours);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
        deal_.reclaim();
        assertLt(block.timestamp, rewards.epoch(1).claimableAt);

        // The DAC's lever over that epoch is not gone with the deal.
        sendDacMessage(h.dealId, BnkrDealMessage.CANCEL_EPOCH, abi.encode(uint256(1)));
        assertTrue(rewards.epoch(1).cancelled);
        assertEq(rewards.budget(address(USDC)), budget);
    }

    function test_locked_theIndexGoesBackToWhoeverHandedItOver_whateverTheTermsSaid() public {
        // The deal is proposed while Alice (the index's owner) holds the index...
        AttachConfig memory c = _attachConfig();
        c.governance = lockedGovernance();
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        params.evaluatorModuleFactory = address(module);
        params.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        params.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        h = createDeal(params);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
        assertEq(deal_.handoverFrom(), indexOwner);

        // ...who then passes the index to Bob at Bankr. It is Bob who hands it to the deal.
        address bob = makeAddr("bob");
        vm.startPrank(indexOwner);
        REBALANCER.transferRebalancer(vault, bob);
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        vm.stopPrank();
        vm.startPrank(bob);
        REBALANCER.acceptRebalancer(vault);
        REBALANCER.transferRebalancer(vault, address(deal_));
        vm.stopPrank();
        _activate();
        assertEq(deal_.handoverFrom(), bob, "whoever held the index when the deal took it");

        // The fee role was Alice's, and it was Alice who made the deal its recipient.
        assertEq(deal_.feeFrom(), indexOwner);

        _close();
        deal_.reclaim();
        assertEq(REBALANCER.pendingRebalancerOf(vault), bob, "the index goes back to who handed it over");
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner, "and its fees to who gave those");
    }

    function test_unlocked_aClosedDealKeepsTheRolesUntilGovernanceMovesThem() public {
        _activeDealThatCloses(false);
        _close();

        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.reclaim();

        // The DAC's own message still moves them.
        sendDacMessage(h.dealId, BnkrDealMessage.TRANSFER_REBALANCER, abi.encode(indexOwner));
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner);
    }

    function test_dacMessages_actOnTheIndexDirectly() public {
        _activeDeal(0);
        address newManager = makeAddr("new-manager");

        // The agents start a plan; the DAC stops it without them.
        _voteAndExecute(_proposeRebalance());
        sendDacMessage(h.dealId, BnkrDealMessage.CANCEL_PLAN, "");
        assertEq(REBALANCER.planOf(vault).status, PLAN_CANCELLED);

        // Freeze rebalancing altogether: Off is instant.
        sendDacMessage(h.dealId, BnkrDealMessage.SET_MODE, abi.encode(ModeConfig({mode: 0, rule: 0, driftBps: 0})));
        assertEq(REBALANCER.modeOf(vault).current.mode, 0);

        // Move both roles out.
        sendDacMessage(h.dealId, BnkrDealMessage.SET_FEE_RECIPIENT, abi.encode(newManager));
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), newManager);
        sendDacMessage(h.dealId, BnkrDealMessage.TRANSFER_REBALANCER, abi.encode(newManager));
        assertEq(REBALANCER.pendingRebalancerOf(vault), newManager);
        vm.prank(newManager);
        REBALANCER.acceptRebalancer(vault);
        assertEq(REBALANCER.rebalancerOf(vault), newManager);
    }

    function test_dacMessages_unknownOrEarlyAreRefused() public {
        _createDeal(_attachConfig(), 0);
        _handOver();

        // Before activation the deal answers to nobody but the party that handed over.
        vm.prank(founder);
        uint256 early = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.DEAL_MESSAGE,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, BnkrDealMessage.TRANSFER_REBALANCER, abi.encode(founder))
            })
        );
        voteDacProposal(early, true);
        vm.expectRevert(DACErrorsLib.MessageNotAccepted.selector);
        dac.executeDACProposal(early);

        _activate();
        vm.prank(founder);
        uint256 unknown = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.DEAL_MESSAGE,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, bytes4(0xdeadbeef), bytes(""))
            })
        );
        voteDacProposal(unknown, true);
        vm.expectRevert(DACErrorsLib.MessageNotAccepted.selector);
        dac.executeDACProposal(unknown);
    }

    /*//////////////////////////////////////////////////////////////
                          AGENTS HAND THE INDEX ON
    //////////////////////////////////////////////////////////////*/

    function test_agentsDetachWithHighQuorumProposals() public {
        _activeDeal(0);
        address newManager = makeAddr("new-manager");

        passAgentProposal(
            h.dealAddr, ProposalParams({typ: BnkrProposalType.SET_FEE_RECIPIENT, target: newManager, i: 0, data: ""})
        );
        passAgentProposal(
            h.dealAddr, ProposalParams({typ: BnkrProposalType.TRANSFER_REBALANCER, target: newManager, i: 0, data: ""})
        );
        vm.prank(newManager);
        REBALANCER.acceptRebalancer(vault);

        assertEq(REBALANCER.rebalancerOf(vault), newManager);
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), newManager);

        // The deal no longer governs: Bankr refuses the dry run.
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(stockSwapTargets())
            }),
            BankrErrors.NOT_INDEX_REBALANCER
        );
    }

    /*//////////////////////////////////////////////////////////////
                                   FEES
    //////////////////////////////////////////////////////////////*/

    function test_claimFees_splitsBetweenTheHoldersBudgetAndTheTreasury() public {
        _activeDeal(0);
        Trader buyer = newTrader(10_000e6);

        // Any amount, at any time, whoever calls.
        buy(buyer, vault, 200e6);
        deal_.claimFees();
        assertEq(rewards.budget(address(USDC)), 0.12e6);
        assertEq(IDealCell(h.dealCell).getReturnedCapital(address(USDC)), 0.48e6);

        buy(buyer, vault, 5_000e6);
        vm.prank(keeper);
        deal_.claimFees();
        assertEq(rewards.budget(address(USDC)), 0.12e6 + 3e6);
        assertEq(IDealCell(h.dealCell).getReturnedCapital(address(USDC)), 0.48e6 + 12e6);
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), 0);

        // Nothing to claim is not an error.
        deal_.claimFees();
    }

    function test_holderFeeShare_isGoverned() public {
        _activeDeal(0);
        passAgentProposal(
            h.dealAddr, ProposalParams({typ: BnkrProposalType.SET_HOLDER_FEE_SHARE, target: address(0), i: 0, data: ""})
        );
        assertEq(deal_.holderFeeShareBps(), 0);

        // With no holder share every claim goes to the treasury.
        Trader buyer = newTrader(1_000e6);
        buy(buyer, vault, 400e6);
        deal_.claimFees();
        assertEq(IDealCell(h.dealCell).getReturnedCapital(address(USDC)), 1.2e6);
        assertEq(rewards.budget(address(USDC)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                           TREASURY INVESTMENT
    //////////////////////////////////////////////////////////////*/

    function test_invest_isDeferredWhenTheIndexCannotBePriced() public {
        _createDeal(_attachConfig(), 500e6);
        _handOver();

        // No NAV, as on a weekend for a thinly priced stock. Activation still goes through.
        vm.mockCallRevert(address(LENS), abi.encodeWithSelector(LENS.navUsdE18.selector), "no price");
        _activate();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ACTIVE));
        assertEq(deal_.pendingInvestment(), 500e6);
        assertEq(USDC.balanceOf(address(deal_)), 500e6);

        vm.expectRevert();
        deal_.invest();

        // Prices are back: anyone completes the buy on the deal's terms.
        vm.clearMockedCalls();
        vm.prank(makeAddr("keeper"));
        deal_.invest();
        assertEq(deal_.pendingInvestment(), 0);
        assertGt(deal_.investedShares(), 300e18);

        vm.expectRevert(BnkrRewardsDealBase.NothingToDo.selector);
        deal_.invest();
    }

    function test_withdrawCapital_returnsTheDacsSharesInKind() public {
        _activeDeal(500e6);
        uint256 shares = deal_.investedShares();
        address treasury = dac.getAssetController();

        vm.warp(IDealCell(h.dealCell).dealDeadline() + 1);
        vm.prank(agent);
        IDealCellAdapter(h.dealCell).withdrawCapital();

        assertEq(IERC20(vault).balanceOf(treasury), shares);
        assertEq(IDealCell(h.dealCell).getReturnedCapital(vault), shares);
        assertEq(deal_.investedShares(), 0);
        assertEq(IERC20(vault).balanceOf(address(deal_)), 0);
        // Still the index's manager.
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_));
    }

    function test_withdrawCapital_sharesThatCannotMoveDoNotHoldUpTheFunding() public {
        _activeDeal(500e6);
        uint256 shares = deal_.investedShares();
        address treasury = dac.getAssetController();
        // Funding the deal never invested.
        deal(address(USDC), address(deal_), 40e6);
        uint256 usdcBefore = USDC.balanceOf(treasury);

        // The index's shares cannot be moved for now.
        vm.mockCallRevert(vault, abi.encodeWithSelector(IERC20.transferFrom.selector), "frozen");
        vm.warp(IDealCell(h.dealCell).dealDeadline() + 1);
        vm.expectEmit(address(deal_));
        emit BnkrIndexDealBase.InvestmentReturnFailed(shares);
        vm.prank(agent);
        IDealCellAdapter(h.dealCell).withdrawCapital();

        assertEq(USDC.balanceOf(treasury), usdcBefore + 40e6, "the funding token went home");
        assertEq(deal_.investedShares(), shares, "the shares are still counted");
        assertEq(IERC20(vault).balanceOf(address(deal_)), shares);
        assertEq(IERC20(vault).balanceOf(treasury), 0);

        // Once they can move, the same call sends them after.
        vm.clearMockedCalls();
        vm.prank(agent);
        IDealCellAdapter(h.dealCell).withdrawCapital();
        assertEq(IERC20(vault).balanceOf(treasury), shares);
        assertEq(IDealCell(h.dealCell).getReturnedCapital(vault), shares);
        assertEq(deal_.investedShares(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                        THE HOLDERS' BUDGET AND EPOCHS
    //////////////////////////////////////////////////////////////*/

    function _fundTranche(uint256 amount) internal {
        vm.recordLogs();
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: bytes4(keccak256("requestTranche()")),
                target: address(USDC),
                i: bytes32(amount),
                data: abi.encode(uint256(0))
            })
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 trancheCreated = keccak256("TrancheCreated(address,uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == trancheCreated) voteAndExecuteDacProposal(uint256(logs[i].topics[3]));
        }
    }

    function test_treasuryTranche_fundsTheHoldersBudget_orMoreInvestment() public {
        _activeDeal(0);
        _fundTranche(1_000e6);
        assertEq(USDC.balanceOf(address(deal_)), 1_000e6, "later tranches wait for a proposal");

        // 600 for the index's holders.
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.FUND_REWARDS, target: address(USDC), i: bytes32(uint256(600e6)), data: ""
            })
        );
        assertEq(rewards.budget(address(USDC)), 600e6);

        // 400 into the index.
        passAgentProposal(
            h.dealAddr,
            ProposalParams({typ: BnkrProposalType.INVEST, target: address(0), i: bytes32(uint256(400e6)), data: ""})
        );
        assertGt(deal_.investedShares(), 250e18);
        assertEq(USDC.balanceOf(address(deal_)), 0);
    }

    /// One holder is owed the whole amount.
    function _soloEpoch(address account, uint256 amount) internal view returns (bytes32 root, bytes32[] memory leaves) {
        leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(account, address(USDC), amount);
        root = Merkle.root(leaves);
    }

    function test_aSponsorFundsHoldersWithAPlainTransfer() public {
        _activeDeal(0);
        address sponsor = makeAddr("sponsor");
        fundUsdc(sponsor, 500e6);

        // No approval, no call into the module: sending the tokens is enough.
        vm.prank(sponsor);
        USDC.transfer(address(rewards), 500e6);
        assertEq(rewards.budget(address(USDC)), 500e6);

        skipBlocks(100);
        (bytes32 root, bytes32[] memory leaves) = _soloEpoch(holder, 500e6);
        passAgentProposal(h.dealAddr, publishEpochParams(rewards, root, address(USDC), 500e6));

        vm.warp(block.timestamp + 1 days);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(1, holder, address(USDC), 500e6, Merkle.proof(leaves, 0));
        rewards.claim(claims);
        assertEq(USDC.balanceOf(holder), 500e6);
    }

    function test_epoch_agentsCancelDuringTheChallengeWindow() public {
        _activeDeal(0);
        fundUsdc(address(rewards), 100e6);
        skipBlocks(100);

        // A root that pays the wrong account.
        (bytes32 wrong, bytes32[] memory wrongLeaves) = _soloEpoch(makeAddr("not-a-holder"), 100e6);
        passAgentProposal(h.dealAddr, publishEpochParams(rewards, wrong, address(USDC), 100e6));
        uint64 from = rewards.epoch(1).fromBlock;

        // Cancelling is the fast path: it cannot be held up by a DAC challenge.
        vm.prank(agent);
        uint256 cancelId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.CANCEL_EPOCH, target: address(0), i: bytes32(uint256(1)), data: ""
                })
            );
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
        _voteAndExecute(cancelId);

        assertTrue(rewards.epoch(1).cancelled);
        assertEq(rewards.budget(address(USDC)), 100e6, "back in the budget");
        assertEq(rewards.nextFromBlock(), from, "the blocks are still to be paid for");

        // The wrong root never pays, and the corrected epoch covers the same blocks.
        vm.warp(block.timestamp + 1 days);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] =
            IndexHolderRewards.Claim(1, makeAddr("not-a-holder"), address(USDC), 100e6, Merkle.proof(wrongLeaves, 0));
        vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        rewards.claim(claims);

        (bytes32 right,) = _soloEpoch(holder, 100e6);
        passAgentProposal(h.dealAddr, publishEpochParams(rewards, right, address(USDC), 100e6));
        assertEq(rewards.epoch(2).fromBlock, from);
    }

    function test_epoch_theDacCancelsByMessage() public {
        _activeDeal(0);
        fundUsdc(address(rewards), 100e6);
        skipBlocks(100);

        (bytes32 root,) = _soloEpoch(makeAddr("not-a-holder"), 100e6);
        passAgentProposal(h.dealAddr, publishEpochParams(rewards, root, address(USDC), 100e6));

        // Main-token holders withdraw it without the agents.
        sendDacMessage(h.dealId, BnkrDealMessage.CANCEL_EPOCH, abi.encode(uint256(1)));
        assertTrue(rewards.epoch(1).cancelled);
        assertEq(rewards.budget(address(USDC)), 100e6);
    }

    function test_epoch_isFinalOnceTheWindowHasPassed() public {
        _activeDeal(0);
        fundUsdc(address(rewards), 100e6);
        skipBlocks(100);
        (bytes32 root,) = _soloEpoch(holder, 100e6);
        passAgentProposal(h.dealAddr, publishEpochParams(rewards, root, address(USDC), 100e6));

        vm.warp(block.timestamp + 1 days);
        vm.prank(agent);
        uint256 cancelId = Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.CANCEL_EPOCH, target: address(0), i: bytes32(uint256(1)), data: ""
                })
            );
        vm.warp(block.timestamp + 1);
        address proposal = Deal(h.dealAddr).getProposal(cancelId);
        vm.prank(agent);
        IVoting(proposal).vote(true);
        vm.expectRevert(IndexHolderRewards.EpochIsFinal.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(cancelId);
    }

    function test_epoch_publishingCanBeChallengedByTheDac() public {
        _activeDeal(0);
        fundUsdc(address(rewards), 100e6);
        skipBlocks(100);
        (bytes32 root,) = _soloEpoch(holder, 100e6);

        ProposalParams memory epochParams = publishEpochParams(rewards, root, address(USDC), 100e6);
        vm.prank(agent);
        uint256 proposalId = Deal(h.dealAddr).createStakedAgentProposal(epochParams);
        vm.prank(founder);
        uint256 challengeId = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.CAST_VETO_DEAL,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, proposalId)
            })
        );

        vm.warp(block.timestamp + 1);
        address proposal = Deal(h.dealAddr).getProposal(proposalId);
        vm.prank(agent);
        IVoting(proposal).vote(true);
        vm.expectRevert(DACErrorsLib.ProposalNotExecutable.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);

        voteAndExecuteDacProposal(challengeId);
        vm.expectRevert(DACErrorsLib.ProposalNotExecutable.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(proposalId);
        assertEq(rewards.epochCount(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                         REWARDS THAT UNLOCK WITH TIME
    //////////////////////////////////////////////////////////////*/

    function test_timeUnlockEvaluator_unlocksWithNoRevenueAtAll() public {
        // 90% of the rewards, linearly over 90 days, nothing in the first 30.
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(_attachConfig()), 0);
        params.evaluatorModuleFactory = address(module);
        params.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        params.evaluatorConfig = abi.encode(evenUnlock(30 days, 90 days, 0.9e18, false));
        h = createDeal(params);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
        _handOver();
        _activate();

        // Before the cliff an evaluation changes nothing.
        vm.warp(block.timestamp + 29 days);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
        assertEq(dealManager.state(h.dealCell).rewardsUnlocked, 0);

        // At 45 days half of the 90% is due: 450,000 MAIN, a quarter of it the holders' pool.
        vm.warp(block.timestamp + 16 days);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
        assertApproxEqRel(dealManager.state(h.dealCell).rewardsUnlocked, 450_000e18, 1e12);
        assertApproxEqRel(deal_.pendingPool(), 112_500e18, 1e12);

        // At the end the rest. The deal stays open: 10% is never unlocked.
        vm.warp(block.timestamp + 365 days);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
        assertApproxEqRel(dealManager.state(h.dealCell).rewardsUnlocked, 900_000e18, 1e12);
        assertFalse(IDealCell(h.dealCell).isClosed());

        deal_.distributeRewardPool(0);
        assertApproxEqRel(rewards.budget(address(mainToken)), 225_000e18, 1e12);
    }
}
