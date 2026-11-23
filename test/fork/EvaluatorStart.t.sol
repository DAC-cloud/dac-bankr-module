// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IIndexLens, IIndexVault} from "../../src/bankr/IBankr.sol";
import {AttachConfig, BnkrDealType, BnkrEvaluatorType, IndexPerformanceConfig} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {IndexPerformanceEvaluator} from "../../src/evaluators/IndexPerformanceEvaluator.sol";
import {IndexPriceEvaluator} from "../../src/evaluators/IndexPriceEvaluator.sol";
import {IndexBasketEvaluator} from "../../src/evaluators/IndexBasketEvaluator.sol";

/// @notice The index evaluators measure the index from the DAC's approval, and
///         it is the deal that has them take that start.
///
///         The kernel calls an evaluator's activation hook itself, with a fixed
///         1,000,000 gas and no word about a failure. Bankr's lens spends about
///         90,000 gas an asset on an index's value, so for a live index of
///         twelve assets the price evaluator's hook runs out, although every
///         asset has a fresh price in that very block. Left to the hook, the
///         start would then be whatever moment somebody picked afterwards.
///         The deal's own call from inside the approval has the gas it needs.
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

    /// Why the deal does it: the kernel's hook for the same evaluator, called
    /// the way the kernel calls it but with gas to spare, against its allowance.
    function test_theKernelsOwnHookDoesNotFitATwelveAssetIndex() public {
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

        emit log_named_uint("the kernel's allowance for an activation hook", 1_000_000);
        emit log_named_uint("price evaluator's hook, twelve assets", priceGas);
        emit log_named_uint("basket evaluator's hook, twelve assets", basketGas);
        assertGt(priceGas, 1_000_000, "the price evaluator's hook cannot fit");
        assertLt(basketGas, 1_000_000);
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
        _approve();
        IndexPriceEvaluator e = IndexPriceEvaluator(h.evaluatorAddr);
        assertEq(e.startedAt(), 0, "nothing to start from");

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
