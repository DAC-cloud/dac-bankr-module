// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {DACEventsLib} from "dac-cloud/interfaces/DACEventsLib.sol";
import {IIndexLens, IIndexVault} from "../../src/bankr/IBankr.sol";
import {AttachConfig, BnkrDealType, BnkrEvaluatorType, IndexPerformanceConfig} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {IndexPerformanceEvaluator} from "../../src/evaluators/IndexPerformanceEvaluator.sol";
import {IndexPriceEvaluator} from "../../src/evaluators/IndexPriceEvaluator.sol";
import {IndexBasketEvaluator} from "../../src/evaluators/IndexBasketEvaluator.sol";

/// @notice The index evaluators measure the index from the DAC's approval: the
///         kernel calls each evaluator's activation hook inside it, with all
///         the gas the approval carries.
///
///         Bankr's lens spends about 90,000 gas an asset on an index's value,
///         so the start of a twelve-asset index costs more than a million of
///         gas, which an earlier kernel gave the hook as a fixed allowance: the
///         start was then silently left for somebody to pick afterwards. Now
///         there is no fixed amount, and what must not happen instead is that
///         whoever executes the approval leaves the start out by sending too
///         little gas. The evaluator catches the failure of its price read, as
///         Bankr's lens catches some of its own; both it and the kernel take a
///         failure that left almost no gas for what it is.
contract EvaluatorStartTest is BnkrFixture {
    /// "AI12": a live Manual index of twelve assets, every one priced at the pinned block.
    address internal constant AI12 = 0x081e791D7D81C1e109f6Df7B868eC11006764Cd8;

    DealHandle h;
    /// Second evaluators for the same deal, made before the approval and never
    /// registered with the kernel: on them the hook's cost can be measured.
    IndexPerformanceEvaluator priceProbe;
    IndexPerformanceEvaluator basketProbe;

    function setUp() public {
        setUpModule();
    }

    function _terms() internal pure returns (IndexPerformanceConfig memory c) {
        c.hurdle = 1.1e18;
        c.target = 1.5e18;
        c.curve = new int256[](2);
        c.curve[1] = 1e18;
        c.rewardShare = 1e18;
    }

    /// @dev A manager deal for AI12 with one of the two index evaluators, ready for the DAC's approval.
    ///      It takes no DAC funding, so nothing but the evaluator reads the index's value.
    function _deal(bytes4 kind) internal {
        address owner = REBALANCER.rebalancerOf(AI12);
        AttachConfig memory c = AttachConfig({
            vault: AI12,
            currentRebalancer: owner,
            requireFeeRecipient: false,
            expectedFeeBps: HOOK.feeBpsOf(AI12),
            expectedCreatorShareBps: FEE_SPLITTER.creatorShareBpsOf(AI12),
            expectedComponents: IIndexVault(AI12).components(),
            rewards: defaultRewards(),
            governance: defaultGovernance()
        });
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = kind;
        p.evaluatorConfig = abi.encode(_terms());
        h = createDeal(p);
        stakeToDeal(agent, h.dealCell, 10_000);

        vm.prank(owner);
        REBALANCER.transferRebalancer(AI12, h.dealAddr);

        bytes memory terms = abi.encode(_terms());
        priceProbe = IndexPerformanceEvaluator(
            module.evaluatorFactory().deploy(BnkrEvaluatorType.INDEX_PRICE, address(dac), h.dealId, h.dealCell, terms)
        );
        basketProbe = IndexPerformanceEvaluator(
            module.evaluatorFactory().deploy(BnkrEvaluatorType.INDEX_BASKET, address(dac), h.dealId, h.dealCell, terms)
        );
    }

    function _approve() internal {
        voteAndExecuteDacProposal(h.approvalProposalId);
        assertTrue(IDealCell(h.dealCell).isApproved(), "the DAC approved the deal");
        assertEq(REBALANCER.rebalancerOf(AI12), h.dealAddr, "and the deal took the index over");
    }

    function _completePrice() internal view returns (uint256 price) {
        bool complete;
        (,, price, complete) = LENS.navUsdE18(AI12);
        assertTrue(complete, "every one of the twelve assets has a fresh price in this block");
    }

    function test_price_twelveAssets_theStartIsTakenAtTheApproval() public {
        assertEq(IIndexVault(AI12).components().length, 12);
        _deal(BnkrEvaluatorType.INDEX_PRICE);
        _approve();
        IndexPriceEvaluator e = IndexPriceEvaluator(h.evaluatorAddr);

        assertEq(e.startedAt(), IDealCell(h.dealCell).approvedAt(), "taken in the approval itself");
        assertEq(e.startPrice(), _completePrice(), "at the price the index had then");

        // Nobody picks another moment afterwards.
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        vm.prank(agent);
        e.start();
    }

    function test_basket_twelveAssets_theStartIsTakenAtTheApproval() public {
        _deal(BnkrEvaluatorType.INDEX_BASKET);
        _approve();
        IndexBasketEvaluator e = IndexBasketEvaluator(h.evaluatorAddr);
        assertEq(e.startedAt(), IDealCell(h.dealCell).approvedAt());
        assertEq(e.basket().length, 12);
    }

    /// What the start costs, for each kind, called the way the kernel calls it.
    function test_whatTheStartCosts_forATwelveAssetIndex() public {
        _deal(BnkrEvaluatorType.INDEX_PRICE);
        _approve();

        vm.prank(address(dealManager));
        uint256 gasBefore = gasleft();
        priceProbe.onDealActivated();
        uint256 priceGas = gasBefore - gasleft();
        assertGt(priceProbe.startedAt(), 0);

        vm.prank(address(dealManager));
        gasBefore = gasleft();
        basketProbe.onDealActivated();
        uint256 basketGas = gasBefore - gasleft();
        assertGt(basketProbe.startedAt(), 0);

        emit log_named_uint("price evaluator's start, twelve assets", priceGas);
        emit log_named_uint("basket evaluator's start, twelve assets", basketGas);
        assertGt(priceGas, 1_000_000, "more than the fixed allowance there used to be");
        assertLt(priceGas, 1_500_000);
        assertLt(basketGas, 1_000_000);
    }

    /// Whatever gas the approval is sent with, it either takes the start or
    /// fails as a whole: the deal is never approved with the start left open.
    function test_anApprovalSentWithTooLittleGas_fails_itDoesNotLeaveTheStartOpen() public {
        _deal(BnkrEvaluatorType.INDEX_PRICE);
        voteDacProposal(h.approvalProposalId, true);
        IndexPriceEvaluator e = IndexPriceEvaluator(h.evaluatorAddr);

        uint256 failed;
        uint256 approved;
        for (uint256 gas = 600_000; gas <= 6_000_000; gas += 150_000) {
            uint256 snapshot = vm.snapshotState();
            try dac.executeDACProposal{gas: gas}(h.approvalProposalId) {
                approved++;
                assertTrue(IDealCell(h.dealCell).isApproved());
                assertEq(e.startedAt(), IDealCell(h.dealCell).approvedAt(), "approved without its start");
            } catch {
                failed++;
            }
            vm.revertToState(snapshot);
        }
        assertGt(failed, 0, "some of these were too little");
        assertGt(approved, 0, "and some enough");
    }

    /// The approval does not depend on the evaluator. With no complete price in
    /// that block no start is taken, the deal activates all the same, and the
    /// first complete reading afterwards is the start: anyone can take it.
    function test_withNoCompletePriceAtTheApproval_theDealActivates_andTheStartFollows() public {
        _deal(BnkrEvaluatorType.INDEX_PRICE);
        (uint256 nav, uint256 circulating, uint256 price,) = LENS.navUsdE18(AI12);
        vm.mockCall(
            address(LENS), abi.encodeCall(IIndexLens.navUsdE18, (AI12)), abi.encode(nav, circulating, price, false)
        );
        vm.recordLogs();
        _approve();
        IndexPriceEvaluator e = IndexPriceEvaluator(h.evaluatorAddr);
        assertEq(e.startedAt(), 0, "nothing to start from");

        // The kernel says so, for anybody watching the deal.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool reported;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == DACEventsLib.EvaluatorActivationSkipped.selector) {
                assertEq(address(uint160(uint256(logs[i].topics[3]))), h.evaluatorAddr);
                reported = true;
            }
        }
        assertTrue(reported, "EvaluatorActivationSkipped");

        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();

        // A minute later the prices are all there again.
        vm.clearMockedCalls();
        vm.warp(block.timestamp + 1 minutes);
        vm.prank(makeAddr("anyone"));
        e.start();
        assertEq(e.startedAt(), block.timestamp);
        assertEq(e.startPrice(), _completePrice(), "the price of that moment");
    }

    /// Nor on an evaluator that fails outright, whatever the reason.
    function test_anEvaluatorThatFails_doesNotStopTheApproval() public {
        _deal(BnkrEvaluatorType.INDEX_PRICE);
        vm.mockCallRevert(address(LENS), abi.encodeCall(IIndexLens.navUsdE18, (AI12)), "lens is down");
        _approve();
        assertEq(IndexPriceEvaluator(h.evaluatorAddr).startedAt(), 0);
    }
}
