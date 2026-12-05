// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader} from "./BaseFork.sol";
import {Merkle} from "../base/Merkle.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DealCell} from "dac-cloud/kernel/DealCell.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {AbstractDealManagementType} from "dac-cloud/kernel/governance/AbstractDealManagementProposals.sol";
import {
    AttachConfig,
    IndexPerformanceConfig,
    TimeUnlockConfig,
    UnlockPoint,
    BnkrDealType,
    BnkrDealMessage,
    BnkrEvaluatorType,
    BnkrProposalType
} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexDealBase} from "../../src/deals/BnkrIndexDealBase.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {TimeUnlockEvaluator} from "../../src/evaluators/TimeUnlockEvaluator.sol";
import {IndexPerformanceEvaluator} from "../../src/evaluators/IndexPerformanceEvaluator.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";
import {evenUnlock} from "../../script/common/TimeUnlock.sol";

/// @notice How a deal ends, and what is left of its governance afterwards.
///
///         A deal ends when the kernel closes it: on an evaluator's word, or once
///         every reward has in fact been converted. A deal with locked roles
///         gives its index back only then, so its end must not depend on
///         anything that can fail to happen. And once a deal is closed its
///         stakers are free to leave, so what stays of them must not be "the
///         agents" any more.
contract DealEndTest is BnkrFixture {
    address indexOwner = makeAddr("index-owner");
    address dust = makeAddr("dust-staker");
    address liquidator = makeAddr("liquidator");
    address vault;

    DealHandle h;
    BnkrIndexManagerDeal deal_;
    IndexHolderRewards rewards;

    function setUp() public {
        setUpModule();
        vault = createStockIndexAs(indexOwner, "DACXE");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _attach(bool locked) internal view returns (AttachConfig memory c) {
        (address[] memory components,) = stockBasket();
        c = AttachConfig({
            vault: vault,
            currentRebalancer: indexOwner,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 6000,
            expectedComponents: components,
            rewards: defaultRewards(),
            governance: locked ? lockedGovernance() : defaultGovernance()
        });
    }

    function _create(DealParams memory p) internal {
        h = createDeal(p);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
    }

    function _handOverAndApprove() internal {
        vm.startPrank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(deal_));
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        vm.stopPrank();
        voteAndExecuteDacProposal(h.approvalProposalId);
    }

    /// @dev A manager deal whose rewards unlock evenly over 30 days.
    function _timeDeal(bool locked, bool closes) internal {
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(_attach(locked)), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, closes));
        _create(p);
        _handOverAndApprove();
    }

    function _evaluate() internal {
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
    }

    /// The agents ask for more funding with more rewards; the DAC grants it.
    function _tranche(uint256 usdc, uint256 extraRewards) internal {
        vm.recordLogs();
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: AbstractDealManagementType.REQUEST_TRANCHE,
                target: address(USDC),
                i: bytes32(usdc),
                data: abi.encode(extraRewards)
            })
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 trancheCreated = keccak256("TrancheCreated(address,uint256,uint256,uint256)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == trancheCreated) voteAndExecuteDacProposal(uint256(logs[i].topics[3]));
        }
    }

    /// The deal's newest proposal: the kernel numbers them from one.
    function _lastProposal() internal view returns (uint256 id) {
        while (true) {
            try Deal(h.dealAddr).getProposal(id + 1) returns (address) {
                id++;
            } catch {
                break;
            }
        }
    }

    function _converted() internal view returns (uint256) {
        return IDealCell(h.dealCell).rewardsConvertedPct();
    }

    function _closed() internal view returns (bool) {
        return IDealCell(h.dealCell).isClosed();
    }

    /// An epoch that pays the whole of `amount` to `to`, as a proposal of the agents'.
    function _epochFor(address to, uint256 amount) internal view returns (ProposalParams memory) {
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(to, address(USDC), amount);
        return publishEpochParams(rewards, Merkle.root(leaves), address(USDC), amount);
    }

    /*//////////////////////////////////////////////////////////////
                      THE EVALUATOR'S WORD ENDS THE DEAL
    //////////////////////////////////////////////////////////////*/

    /// A tranche that adds rewards halfway leaves the kernel's count of what was
    /// converted short of everything, for good. The deal ends all the same,
    /// because its evaluator says so: with locked roles that is the only way the
    /// index ever goes back.
    function test_aTrancheWithRewards_doesNotKeepALockedDealFromEnding() public {
        _timeDeal(true, true);
        vm.warp(vm.getBlockTimestamp() + 15 days);
        _evaluate();
        assertEq(_converted(), 0.5e18, "half way");

        // 1,000 USDC more to work with, and 100,000 more of the main token to earn.
        _tranche(1_000e6, 100_000e18);
        uint256 afterTranche = _converted();
        assertLt(afterTranche, 0.5e18, "the kernel rescaled what was converted to the larger limit");

        // The schedule runs out. The evaluator hands over the half it had left,
        // and no share twice: the kernel never gets to all of it.
        vm.warp(vm.getBlockTimestamp() + 15 days);
        _evaluate();
        assertEq(TimeUnlockEvaluator(h.evaluatorAddr).unlocked(), 1e18, "the evaluator is done");
        assertEq(_converted(), afterTranche + 0.5e18);
        assertLt(_converted(), 1e18, "short of all, for good");

        // The deal is closed: that was the evaluator's to say, not the count's.
        assertTrue(_closed());
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ENDED));
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner, "offered back to its owner");
    }

    /// What `closeAfter` is for. An evaluator that does not close the deal
    /// leaves it to the kernel, which closes a deal only once every reward is
    /// converted: fine while nothing changes, and never after a tranche.
    function test_withoutACloseTime_theDealEndsOnlyIfEveryRewardIsConverted() public {
        _timeDeal(false, false);
        uint256 snapshot = vm.snapshotState();

        vm.warp(vm.getBlockTimestamp() + 30 days);
        _evaluate();
        assertEq(_converted(), 1e18);
        assertTrue(_closed(), "every reward converted: the kernel closed it");

        vm.revertToState(snapshot);
        vm.warp(vm.getBlockTimestamp() + 15 days);
        _evaluate();
        _tranche(1_000e6, 100_000e18);
        vm.warp(vm.getBlockTimestamp() + 3 * 365 days);
        _evaluate();
        assertLt(_converted(), 1e18);
        assertFalse(_closed(), "nothing closes this deal: another evaluator has to");
    }

    /// A time unlock with no schedule is that other evaluator: it unlocks
    /// nothing and gives the deal its end.
    function test_anEvaluatorThatOnlyCloses_canBeAddedToEndADeal() public {
        _timeDeal(false, false);
        vm.warp(vm.getBlockTimestamp() + 15 days);
        _evaluate();
        _tranche(1_000e6, 100_000e18);

        // The DAC proposes the evaluator and the deal's agents agree to it.
        TimeUnlockConfig memory closer;
        closer.closeAfter = 20 days;
        passDacProposal(
            ProposalParams({
                typ: DACManagementProposalType.ADD_EVALUATOR,
                target: address(0),
                i: 0,
                data: abi.encode(
                    h.dealId, address(module), abi.encode(BnkrEvaluatorType.TIME_UNLOCK, abi.encode(closer))
                )
            })
        );
        uint256 id = _lastProposal();
        address proposal = Deal(h.dealAddr).getProposal(id);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(agent);
        IVoting(proposal).vote(true);
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        TimeUnlockEvaluator added = TimeUnlockEvaluator(dealManager.state(h.dealCell).evaluators[1]);
        assertEq(added.rewardShare(), 0);
        assertEq(added.closesAt(), vm.getBlockTimestamp() + 20 days, "counted from its own creation");

        // The first evaluator unlocks what it has left; the second closes the deal.
        vm.warp(vm.getBlockTimestamp() + 20 days);
        _evaluate();
        assertFalse(_closed());
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 1);
        assertTrue(_closed());
    }

    /*//////////////////////////////////////////////////////////////
                    WHO CAN HAVE THE DEAL EVALUATED, AND WHEN
    //////////////////////////////////////////////////////////////*/

    /// Until a deal's evaluation deadline only its own stakers can have it
    /// evaluated (the kernel's rule), so the end an evaluator names waits for
    /// one of them until then. `deal-file` therefore puts that deadline no later
    /// than that end: here both ways.
    function test_theEndAnEvaluatorNames_isEverybodysOnceTheEvaluationDeadlineHasPassed() public {
        IndexPerformanceConfig memory terms;
        terms.hurdle = 1.1e18;
        terms.target = 1.5e18;
        terms.curve = new int256[](2);
        terms.curve[1] = 1e18;
        terms.rewardShare = 1e18;
        terms.closeAfter = 90 days;

        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(_attach(true)), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.INDEX_PRICE;
        p.evaluatorConfig = abi.encode(terms);
        uint256 snapshot = vm.snapshotState();

        // The deadline at the deal's whole length: day 90 comes and goes.
        p.evaluationDeadline = p.dealDeadline;
        _create(p);
        _handOverAndApprove();
        uint256 statedEnd = IndexPerformanceEvaluator(h.evaluatorAddr).closesAt();
        assertEq(statedEnd, IDealCell(h.dealCell).approvedAt() + 90 days);
        vm.warp(statedEnd + 110 days);
        vm.prank(founder);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        dealManager.evaluateDeal(h.dealId, 0);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.reclaim();

        // The deadline at the evaluator's close, counted from the deal's making:
        // whenever the deal can be closed, any holder of the DAC can have it closed.
        vm.revertToState(snapshot);
        p.evaluationDeadline = block.timestamp + 90 days;
        _create(p);
        _handOverAndApprove();
        statedEnd = IndexPerformanceEvaluator(h.evaluatorAddr).closesAt();
        vm.warp(statedEnd);
        vm.prank(founder);
        dealManager.evaluateDeal(h.dealId, 0);
        assertTrue(_closed());
        deal_.reclaim();
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner);
    }

    /*//////////////////////////////////////////////////////////////
                       THE AGENTS' SAY ENDS WITH THE DEAL
    //////////////////////////////////////////////////////////////*/

    /// @dev A deal without locked roles, closed by its evaluator, with a second
    ///      staker of one unit beside the proposer's 10,000.
    function _closedDealWithADustStaker() internal {
        onboardAgent(dust, 1);
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(_attach(false)), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        _create(p);
        vm.prank(agent);
        DealCell(h.dealCell).invite(dust, false);
        stakeToDeal(dust, h.dealCell, 1);
        _handOverAndApprove();

        fundUsdc(address(rewards), 500e6);
        skipBlocks(100);
    }

    function _close() internal {
        vm.warp(vm.getBlockTimestamp() + 31 days);
        vm.roll(vm.getBlockNumber() + 100);
        _evaluate();
        assertTrue(_closed());
    }

    /// The kernel lets every staker leave a closed deal. Whoever stays, with
    /// whatever stake, would be the whole quorum of a deal that still holds the
    /// index and the holders' budget: one unit of stake, here.
    function test_afterTheClose_whoeverStayedProposesNothing() public {
        _closedDealWithADustStaker();
        _close();
        vm.prank(agent);
        DealCell(h.dealCell).unstake();
        assertEq(IERC20(IDealCell(h.dealCell).stakeToken()).totalSupply(), 1, "one unit of stake is left");

        // The deal still holds the index, and is active as far as the module goes.
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ACTIVE));
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_));

        // The holders' budget, to itself: refused. So is every other kind, the kernel's own included.
        ProposalParams memory selfPaying = _epochFor(dust, 500e6);
        vm.expectRevert(DACErrorsLib.DealIsClosed.selector);
        vm.prank(dust);
        Deal(h.dealAddr).createStakedAgentProposal(selfPaying);

        vm.expectRevert(DACErrorsLib.DealIsClosed.selector);
        vm.prank(dust);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.TRANSFER_REBALANCER, target: dust, i: 0, data: ""})
            );

        vm.expectRevert(DACErrorsLib.DealIsClosed.selector);
        vm.prank(dust);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: AbstractDealManagementType.TOGGLE_WHITELIST, target: address(0), i: 0, data: ""})
            );

        // The DAC runs the deal from here: the holders' rewards, and the index's next home.
        ProposalParams memory fair = _epochFor(makeAddr("holder"), 500e6);
        sendDacMessage(h.dealId, BnkrDealMessage.PUBLISH_EPOCH, fair.data);
        assertEq(rewards.epochCount(), 1);
        sendDacMessage(h.dealId, BnkrDealMessage.TRANSFER_REBALANCER, abi.encode(indexOwner));
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner);
    }

    /// A proposal made while the deal ran keeps the electorate it was made
    /// with: the stake as it stood then. The others leaving later does not hand
    /// it to whoever stayed.
    function test_aProposalMadeBeforeTheClose_isNotWonByTheOthersLeaving() public {
        _closedDealWithADustStaker();

        ProposalParams memory selfPaying = _epochFor(dust, 500e6);
        vm.prank(dust);
        uint256 id = Deal(h.dealAddr).createStakedAgentProposal(selfPaying);
        address proposal = Deal(h.dealAddr).getProposal(id);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(dust);
        IVoting(proposal).vote(true);
        vm.expectRevert();
        Deal(h.dealAddr).executeStakedAgentProposal(id);

        _close();
        vm.prank(agent);
        DealCell(h.dealCell).unstake();

        vm.expectRevert();
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(rewards.epochCount(), 0);
    }

    /// What the agents passed while the deal ran stands: closing the deal does
    /// not undo their decisions, it only ends the making of new ones.
    function test_whatTheAgentsPassedBeforeTheClose_canStillBeExecuted() public {
        _closedDealWithADustStaker();

        // Passed by the agents on the deal's last day, executed after it was closed.
        vm.warp(vm.getBlockTimestamp() + 29 days);
        vm.roll(vm.getBlockNumber() + 100);
        ProposalParams memory fair = _epochFor(makeAddr("holder"), 500e6);
        vm.prank(agent);
        uint256 id = Deal(h.dealAddr).createStakedAgentProposal(fair);
        address proposal = Deal(h.dealAddr).getProposal(id);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(agent);
        IVoting(proposal).vote(true);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        _evaluate();
        assertTrue(_closed());

        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(rewards.epochCount(), 1);
    }

    /// The kernel's way to put somebody in charge of a closed deal again: once
    /// every staker has left, the DAC appoints a liquidator, with a stake. From
    /// then on the deal takes proposals again, the liquidator's.
    function test_afterTheDacAppointsALiquidator_theDealTakesProposalsAgain() public {
        _closedDealWithADustStaker();
        _close();
        vm.prank(agent);
        DealCell(h.dealCell).unstake();

        // The kernel appoints nobody while anybody is still staked.
        onboardAgent(liquidator, 5_000);
        ProposalParams memory recover = ProposalParams({
            typ: DACManagementProposalType.RECOVER_DEAL,
            target: liquidator,
            i: bytes32(uint256(5_000)),
            data: abi.encode(h.dealId)
        });
        vm.expectRevert();
        vm.prank(founder);
        dac.createManagementProposal(recover);

        vm.prank(dust);
        DealCell(h.dealCell).unstake();
        assertFalse(deal_.recovering());
        passDacProposal(recover);
        assertTrue(deal_.recovering());
        assertEq(IERC20(IDealCell(h.dealCell).stakeToken()).balanceOf(liquidator), 5_000);

        // The liquidator runs the deal: here it publishes the holders' budget.
        vm.roll(vm.getBlockNumber() + 100);
        vm.warp(vm.getBlockTimestamp() + 200);
        ProposalParams memory fair = _epochFor(makeAddr("holder"), 500e6);
        vm.prank(liquidator);
        uint256 id = Deal(h.dealAddr).createStakedAgentProposal(fair);
        address proposal = Deal(h.dealAddr).getProposal(id);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(liquidator);
        IVoting(proposal).vote(true);
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(rewards.epochCount(), 1);
    }

    /*//////////////////////////////////////////////////////////////
                     FEES THAT CANNOT MOVE JUST NOW
    //////////////////////////////////////////////////////////////*/

    /// USDC's issuer can refuse a holder. Should it refuse the DAC's treasury,
    /// the deal's USDC fees cannot be passed on: they stay at Bankr, owed to
    /// the deal. They hold up neither the fees in the other currency nor,
    /// when a deal with locked roles ends, the index's way back.
    function test_feesThatCannotMove_holdNeitherTheOtherCurrencyNorTheIndex() public {
        _timeDeal(true, true);
        Trader t = newTrader(5_000e6);
        buy(t, vault, 5_000e6);
        uint256 owed = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        assertGt(owed, 0);

        address treasury = dac.getAssetController();
        IUsdcBlacklist usdc = IUsdcBlacklist(address(USDC));
        vm.prank(usdc.blacklister());
        usdc.blacklist(treasury);

        // The claim goes through for what can move, and says what could not.
        vm.expectEmit(address(deal_));
        emit BnkrIndexDealBase.FeesNotClaimed(address(USDC));
        deal_.claimFees();
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), owed, "still owed to the deal");
        assertEq(USDC.balanceOf(address(rewards)), 0, "nothing was half-paid");

        // The deal ends, and the index goes back to its owner all the same.
        uint256 ownersOwn = FEE_SPLITTER.claimable(indexOwner, address(USDC)); // from before the handover
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        dealManager.evaluateDeal{gas: 7_000_000}(h.dealId, 0);
        assertTrue(_closed());
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ENDED));
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner, "offered back");
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), indexOwner);
        // What the deal earned is not the owner's: it waits for the DAC.
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), owed);
        assertEq(FEE_SPLITTER.claimable(indexOwner, address(USDC)), ownersOwn);

        // Once the treasury can receive USDC again, anybody passes it on, split as ever.
        vm.prank(usdc.blacklister());
        usdc.unBlacklist(treasury);
        uint256 treasuryBefore = USDC.balanceOf(treasury);
        deal_.claimFees();
        assertEq(USDC.balanceOf(address(rewards)), owed * 2_000 / 10_000);
        assertEq(USDC.balanceOf(treasury) - treasuryBefore, owed - owed * 2_000 / 10_000);
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                    A TRANCHE BEFORE THE FIRST EVALUATION
    //////////////////////////////////////////////////////////////*/

    /// What an evaluator had not yet handed to the kernel when a tranche adds
    /// rewards unlocks on the larger total. Only what was evaluated before
    /// stays what it was: here nothing was, so the time already passed counts
    /// for the tranche's rewards too. Evaluate first, then grant the tranche.
    function test_aTrancheGrantedBeforeAnyEvaluation_unlocksForTheTimeAlreadyPassedToo() public {
        _timeDeal(false, false);
        vm.warp(vm.getBlockTimestamp() + 15 days); // half of the schedule has run, nothing handed over yet
        _tranche(1_000e6, 100_000e18);
        assertEq(_converted(), 0);

        vm.warp(vm.getBlockTimestamp() + 15 days);
        _evaluate();
        assertEq(_converted(), 1e18, "every reward, the tranche's included");
    }
}

interface IUsdcBlacklist {
    function blacklister() external view returns (address);
    function blacklist(address account) external;
    function unBlacklist(address account) external;
}
