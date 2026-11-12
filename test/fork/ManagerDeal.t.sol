// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader, BankrErrors} from "./BaseFork.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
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
    BnkrDealType,
    BnkrProposalType,
    BnkrDealMessage
} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexDealBase} from "../../src/deals/BnkrIndexDealBase.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";

/// @notice The existing-index deal against live Bankr contracts: a founder creates
///         a stock index the normal way, hands it over, and the DAC governs it.
contract ManagerDealTest is BnkrFixture {
    address indexOwner = makeAddr("index-owner");
    address holder = makeAddr("holder");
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
            rewards: defaultRewards()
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
        assertEq(address(rewards.stakingToken()), vault);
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

        // 4. The public trades the index; a holder stakes.
        Trader buyer = newTrader(10_000e6);
        uint256 bought = buy(buyer, vault, 10_000e6);
        stakeFromTrader(buyer, rewards, holder, bought);

        // 5. Fees: 20% streamed to stakers, the rest returned to the treasury through the DealCell.
        uint256 claimable = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        assertEq(claimable, (500e6 + 10_000e6) * 50 / 10_000 * 60 / 100, "60% of the 0.5% fee on both buys");
        address treasury = dac.getAssetController();
        uint256 treasuryBefore = USDC.balanceOf(treasury);

        vm.prank(makeAddr("anyone"));
        deal_.claimFees();

        uint256 toHolders = claimable * 2_000 / 10_000;
        assertEq(USDC.balanceOf(address(rewards)), toHolders);
        assertEq(USDC.balanceOf(treasury) - treasuryBefore, claimable - toHolders);
        assertEq(
            IDealCell(h.dealCell).getReturnedCapital(address(USDC)),
            claimable - toHolders,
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
        vm.warp(block.timestamp + 30 days);
        uint256 votableBefore = dealManager.totalReleasedVotable();
        vm.expectEmit(true, true, true, true);
        emit DACEventsLib.DealRewardPoolAllocated(address(dac), h.dealId, h.dealAddr, 25_000e18);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);

        // Fees beat the projection, so the cycle unlocks its full 10%: 100,000 MAIN.
        DealState memory state = dealManager.state(h.dealCell);
        assertEq(state.rewardsUnlocked, 100_000e18);
        assertEq(deal_.pendingPool(), 25_000e18, "a quarter is the holders' pool");

        // 9. Anyone turns the pool into a 30-day stream for stakers.
        vm.prank(makeAddr("keeper"));
        deal_.distributeRewardPool(0);
        assertEq(deal_.pendingPool(), 0);
        assertEq(mainToken.balanceOf(address(rewards)), 25_000e18);
        assertEq(
            dealManager.totalReleasedVotable(), votableBefore, "MAIN waiting in the rewards contract is not votable"
        );

        // 10. Agents get the other three quarters.
        vm.prank(agent);
        IDealCell(h.dealCell).claimMainToken(0);
        assertEq(mainToken.balanceOf(agent), 75_000e18);

        // 11. The holder collects both streams.
        vm.warp(block.timestamp + 30 days);
        vm.prank(holder);
        rewards.exit();
        assertApproxEqAbs(mainToken.balanceOf(holder), 25_000e18, 1e6);
        assertApproxEqAbs(USDC.balanceOf(holder), toHolders, 2);
        assertEq(IERC20(vault).balanceOf(holder), bought, "stake returned");
        assertEq(
            dealManager.totalReleasedVotable(),
            votableBefore + 75_000e18 + mainToken.balanceOf(holder),
            "MAIN becomes votable only once agents and holders have claimed it"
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

        c = _attachConfig();
        c.vault = makeAddr("not-an-index");
        _createDeal(c, 0);
        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(BnkrIndexManagerDeal.NotAnIndex.selector);
        dac.executeDACProposal(h.approvalProposalId);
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

        vm.prank(indexOwner);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.reclaim();
    }

    function test_reclaim_worksEvenIfTheIndexNeverExisted() public {
        // A deal opened for a predicted vault address that was never created.
        AttachConfig memory c = _attachConfig();
        c.vault = makeAddr("never-created");
        _createDeal(c, 0);

        vm.prank(indexOwner);
        deal_.reclaim();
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
            rewards: defaultRewards()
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

    function test_manualCryptoIndex_attachAndRebalance() public {
        // BBULL: a Manual crypto index with a Bankr-native holder share.
        AttachConfig memory c = AttachConfig({
            vault: BBULL,
            currentRebalancer: BBULL_OWNER,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 5121,
            expectedComponents: IIndexVault(BBULL).components(),
            rewards: defaultRewards()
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
            BnkrIndexDealBase.InsufficientIdleBalance.selector
        );
        _expectCreateRevert(
            ProposalParams({
                typ: BnkrProposalType.START_PROGRAM,
                target: address(USDC),
                i: 0,
                data: abi.encode(uint256(100e6), uint64(0), uint64(7 days))
            }),
            BnkrIndexDealBase.InsufficientIdleBalance.selector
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

    function test_claimFees_holderSliceWaitsUntilItIsWorthAStream() public {
        _activeDeal(0);
        Trader buyer = newTrader(50_000e6);

        // 200 USDC of volume: the deal's fee is 0.60, the holders' 20% is 0.12,
        // under the 1 USDC minimum. Nothing is claimed; the fees stay at Bankr.
        buy(buyer, vault, 200e6);
        deal_.claimFees();
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), 0.6e6);
        assertEq(rewards.livePrograms().length, 0);

        // More volume makes the slice big enough.
        buy(buyer, vault, 5_000e6);
        deal_.claimFees();
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), 0);
        assertEq(rewards.livePrograms().length, 1);
        assertEq(USDC.balanceOf(address(rewards)), 15.6e6 * 2_000 / 10_000);

        // At most one new stream a day per token, whoever calls.
        buy(buyer, vault, 5_000e6);
        deal_.claimFees();
        assertEq(rewards.livePrograms().length, 1);
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), 15e6);
    }

    function test_holderFeeShare_isGoverned() public {
        _activeDeal(0);
        passAgentProposal(
            h.dealAddr, ProposalParams({typ: BnkrProposalType.SET_HOLDER_FEE_SHARE, target: address(0), i: 0, data: ""})
        );
        assertEq(deal_.holderFeeShareBps(), 0);

        // With no holder share every claim goes straight to the treasury, at any time.
        Trader buyer = newTrader(1_000e6);
        buy(buyer, vault, 200e6);
        deal_.claimFees();
        buy(buyer, vault, 200e6);
        deal_.claimFees();
        assertEq(IDealCell(h.dealCell).getReturnedCapital(address(USDC)), 1.2e6);
        assertEq(rewards.livePrograms().length, 0);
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

        vm.expectRevert(BnkrIndexDealBase.NothingToDo.selector);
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

    /*//////////////////////////////////////////////////////////////
                          HOLDER PROGRAMS BY PROPOSAL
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

    function test_treasuryTranche_fundsAHolderProgram_orMoreInvestment() public {
        _activeDeal(0);
        _fundTranche(1_000e6);
        assertEq(USDC.balanceOf(address(deal_)), 1_000e6, "later tranches wait for a proposal");

        // 600 into a 10-day program for stakers.
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.START_PROGRAM,
                target: address(USDC),
                i: 0,
                data: abi.encode(uint256(600e6), uint64(0), uint64(10 days))
            })
        );
        assertEq(USDC.balanceOf(address(rewards)), 600e6);
        uint256 programId = rewards.programCount();

        // 400 into the index.
        passAgentProposal(
            h.dealAddr,
            ProposalParams({typ: BnkrProposalType.INVEST, target: address(0), i: bytes32(uint256(400e6)), data: ""})
        );
        assertGt(deal_.investedShares(), 250e18);
        assertEq(USDC.balanceOf(address(deal_)), 0);

        // Governance can stop its own program; the unstreamed rest comes back to the deal.
        passAgentProposal(
            h.dealAddr,
            ProposalParams({typ: BnkrProposalType.CANCEL_PROGRAM, target: address(0), i: bytes32(programId), data: ""})
        );
        assertApproxEqAbs(USDC.balanceOf(address(deal_)), 600e6, 1e4);
    }

    function test_allowRewardToken_opensATokenToOutsideSponsors() public {
        _activeDeal(0);
        address sponsor = makeAddr("sponsor");
        fundUsdc(sponsor, 500e6);

        vm.startPrank(sponsor);
        USDC.approve(address(rewards), 500e6);
        vm.expectRevert(IndexHolderRewards.NotFunder.selector);
        rewards.openProgram(address(USDC), 500e6, 0, 30 days);
        vm.stopPrank();

        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.ALLOW_REWARD_TOKEN,
                target: address(USDC),
                i: 0,
                data: abi.encode(address(0), uint256(100e6))
            })
        );

        vm.prank(sponsor);
        rewards.openProgram(address(USDC), 500e6, 0, 30 days);
        assertEq(rewards.liveExternalPrograms(), 1);
    }
}
