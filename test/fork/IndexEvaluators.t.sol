// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader, InsideUnlock} from "./BaseFork.sol";
import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IIndexLens, IIndexVault, CreateParams, ModeConfig} from "../../src/bankr/IBankr.sol";
import {BnkrIndexLib} from "../../src/libraries/BnkrIndexLib.sol";
import {AttachConfig, BnkrDealType, BnkrEvaluatorType, IndexPerformanceConfig} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {IndexPerformanceEvaluator} from "../../src/evaluators/IndexPerformanceEvaluator.sol";
import {IndexPriceEvaluator} from "../../src/evaluators/IndexPriceEvaluator.sol";
import {IndexBasketEvaluator} from "../../src/evaluators/IndexBasketEvaluator.sol";

/// @notice The two index evaluators with the real kernel around them and
///         Bankr's live lens and price module under them: the start the kernel
///         takes at the approval, readings of real indexes, and who may pick
///         the moment of an evaluation.
contract IndexEvaluatorsForkTest is BnkrFixture {
    address indexOwner = makeAddr("index-owner");
    address stocks;

    DealHandle h;
    BnkrIndexManagerDeal deal_;

    function setUp() public {
        setUpModule();
        stocks = createStockIndexAs(indexOwner, "DACXV");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    /// From 10% up to 50% up, along a straight line, for all of the deal's rewards.
    function _terms(uint64 closeAfter) internal pure returns (IndexPerformanceConfig memory c) {
        c.hurdle = 1.1e18;
        c.target = 1.5e18;
        c.curve = new int256[](2);
        c.curve[1] = 1e18;
        c.rewardShare = 1e18;
        c.closeAfter = closeAfter;
    }

    /// @dev A manager deal for `index` with one of the module's evaluators; the
    ///      owner has handed the roles over, the DAC has not approved yet.
    function _deal(
        address index,
        address owner,
        uint16 creatorShareBps,
        bytes4 kind,
        IndexPerformanceConfig memory terms
    ) internal returns (IndexPerformanceEvaluator evaluator) {
        AttachConfig memory c = AttachConfig({
            vault: index,
            currentRebalancer: owner,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: creatorShareBps,
            expectedComponents: IIndexVault(index).components(),
            rewards: defaultRewards(),
            governance: defaultGovernance()
        });
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = kind;
        p.evaluatorConfig = abi.encode(terms);
        h = createDeal(p);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        stakeToDeal(agent, h.dealCell, 10_000);

        vm.startPrank(owner);
        REBALANCER.transferRebalancer(index, address(deal_));
        FEE_SPLITTER.setCreatorRecipient(index, address(deal_));
        vm.stopPrank();
        return IndexPerformanceEvaluator(h.evaluatorAddr);
    }

    function _stockDeal(bytes4 kind, IndexPerformanceConfig memory terms) internal returns (IndexPerformanceEvaluator) {
        return _deal(stocks, indexOwner, 6000, kind, terms);
    }

    function _approve() internal {
        voteAndExecuteDacProposal(h.approvalProposalId);
    }

    function _priceOf(address index) internal view returns (uint256 price) {
        bool complete;
        (,, price, complete) = LENS.navUsdE18(index);
        assertTrue(complete, "the pinned block has a price for every asset");
    }

    /// The index's price as Bankr's lens would report it after a move of `bps` of itself.
    function _moveIndex(address index, uint256 startPrice, uint256 bps) internal {
        (uint256 nav, uint256 circulating,,) = LENS.navUsdE18(index);
        vm.mockCall(
            address(LENS),
            abi.encodeCall(IIndexLens.navUsdE18, (index)),
            abi.encode(nav * bps / 10_000, circulating, startPrice * bps / 10_000, true)
        );
    }

    function _evaluateAs(address who) internal {
        vm.prank(who);
        dealManager.evaluateDeal(h.dealId, 0);
    }

    /*//////////////////////////////////////////////////////////////
                               THE PRICE
    //////////////////////////////////////////////////////////////*/

    function test_price_theKernelTakesTheStartAtTheApproval_andRewardsFollowTheIndex() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_stockDeal(BnkrEvaluatorType.INDEX_PRICE, _terms(0))));
        assertEq(e.startedAt(), 0, "nothing before the DAC approves");

        _approve();

        // The kernel's activation hook took the start, from Bankr's own NAV.
        uint256 startPrice = _priceOf(stocks);
        assertEq(e.startedAt(), IDealCell(h.dealCell).approvedAt());
        assertEq(e.startPrice(), startPrice);
        assertEq(e.vault(), stocks);
        emit log_named_decimal_uint("index price at the start, USD", startPrice, 18);

        // Unchanged: an evaluation unlocks nothing.
        _evaluateAs(agent);
        assertEq(IDealCell(h.dealCell).rewardsConvertedPct(), 0);

        // 30% up, halfway between the hurdle and the target (to the rounding of a price).
        _moveIndex(stocks, startPrice, 13_000);
        _evaluateAs(agent);
        uint256 half = IDealCell(h.dealCell).rewardsConvertedPct();
        assertApproxEqRel(half, 0.5e18, 1e12);

        // Back down: what was unlocked stays, nothing is added.
        _moveIndex(stocks, startPrice, 9_000);
        _evaluateAs(agent);
        assertEq(IDealCell(h.dealCell).rewardsConvertedPct(), half);

        // Past the target: the rest. With every reward converted the kernel closes the deal.
        _moveIndex(stocks, startPrice, 16_000);
        _evaluateAs(agent);
        assertEq(IDealCell(h.dealCell).rewardsConvertedPct(), 1e18);
        assertTrue(IDealCell(h.dealCell).isClosed());
    }

    function test_price_theAgentsPickTheMoment_andAfterTheDeadlineSoDoTheHolders() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_stockDeal(BnkrEvaluatorType.INDEX_PRICE, _terms(0))));
        _approve();
        uint256 startPrice = e.startPrice();

        // Before the evaluation deadline only the deal's stakers decide when it is evaluated.
        _moveIndex(stocks, startPrice, 12_000);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        _evaluateAs(founder);

        // After it, a holder of the DAC's token can ask for an evaluation at a moment of its own.
        vm.warp(IDealCell(h.dealCell).evaluationDeadline() + 1);
        _evaluateAs(founder);
        assertApproxEqRel(IDealCell(h.dealCell).rewardsConvertedPct(), 0.25e18, 1e12, "20% up is a quarter of the way");

        // And somebody who is neither still cannot.
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        _evaluateAs(makeAddr("stranger"));
    }

    function test_price_closesTheDealAtItsEnd_soLockedRolesGoHome() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_stockDeal(BnkrEvaluatorType.INDEX_PRICE, _terms(90 days))));
        _approve();
        assertEq(e.closesAt(), IDealCell(h.dealCell).approvedAt() + 90 days);

        // The index never reached the hurdle. The deal ends all the same.
        vm.warp(e.closesAt() - 1);
        _evaluateAs(agent);
        assertFalse(IDealCell(h.dealCell).isClosed());

        vm.warp(e.closesAt());
        _evaluateAs(agent);
        assertTrue(IDealCell(h.dealCell).isClosed());
        assertEq(IDealCell(h.dealCell).rewardsConvertedPct(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                           THE STARTING BASKET
    //////////////////////////////////////////////////////////////*/

    function test_basket_anIndexOfStocks_isWorthItsOwnBasketAtTheStart() public {
        IndexBasketEvaluator e = IndexBasketEvaluator(address(_stockDeal(BnkrEvaluatorType.INDEX_BASKET, _terms(0))));
        _approve();

        assertEq(e.startedAt(), IDealCell(h.dealCell).approvedAt(), "taken by the kernel's hook");
        IndexBasketEvaluator.Holding[] memory held = e.basket();
        assertEq(held.length, 5, "the five stocks");
        for (uint256 i = 0; i < held.length; i++) {
            assertGt(held[i].amount, 0);
        }

        // Priced by Bankr's price module, what one share stood for is worth the
        // index's price: the two sides of the comparison start out equal.
        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertApproxEqRel(level, 1e18, 1e13, "equal to within a thousandth of a percent");

        _evaluateAs(agent);
        assertEq(IDealCell(h.dealCell).rewardsConvertedPct(), 0);

        // The index gains 30% on the basket it started from (its assets unchanged).
        _moveIndex(stocks, _priceOf(stocks), 13_000);
        (, level) = e.level();
        assertApproxEqRel(level, 1.3e18, 1e13);
        _evaluateAs(agent);
        assertApproxEqRel(IDealCell(h.dealCell).rewardsConvertedPct(), 0.5e18, 1e14);
    }

    function test_basket_anIndexOfNineAssets_startsWithinTheGasTheKernelGivesTheHook() public {
        // BBULL: nine tokens priced by Bankr's own signer.
        IndexPerformanceConfig memory terms = _terms(0);
        IndexBasketEvaluator e =
            IndexBasketEvaluator(address(_deal(BBULL, BBULL_OWNER, 5121, BnkrEvaluatorType.INDEX_BASKET, terms)));

        // A second one for the same deal, outside the kernel, to measure what the hook costs.
        IndexBasketEvaluator probe = IndexBasketEvaluator(
            module.evaluatorFactory()
                .deploy(BnkrEvaluatorType.INDEX_BASKET, address(dac), h.dealId, h.dealCell, abi.encode(terms))
        );

        _approve();
        assertEq(e.startedAt(), IDealCell(h.dealCell).approvedAt(), "the hook did not run out of gas");
        assertEq(e.basket().length, IIndexVault(BBULL).components().length);

        vm.prank(address(dealManager));
        uint256 gasBefore = gasleft();
        probe.onDealActivated();
        uint256 used = gasBefore - gasleft();
        emit log_named_uint("gas to take a nine-asset basket as the start", used);
        assertLt(used, 1_000_000, "inside the kernel's stipend for an activation hook");

        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertApproxEqRel(level, 1e18, 1e13);
    }

    function test_basket_whenAnAssetHasNoPrice_nothingUnlocks() public {
        IndexBasketEvaluator e = IndexBasketEvaluator(address(_stockDeal(BnkrEvaluatorType.INDEX_BASKET, _terms(0))));
        _approve();
        uint256 startPrice = _priceOf(stocks);

        // Hours later the stock feeds are stale. Bankr's price module refuses,
        // and so does the evaluator, whatever the lens is made to say.
        vm.warp(block.timestamp + 5 days);
        _moveIndex(stocks, startPrice, 20_000);
        (bool measured,) = e.level();
        assertFalse(measured, "the starting basket cannot be priced");
        _evaluateAs(agent);
        assertEq(IDealCell(h.dealCell).rewardsConvertedPct(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                    AN APPROVAL WHILE THE INDEX IS MID-TRADE
    //////////////////////////////////////////////////////////////*/

    /// Anyone may execute the DAC's approval. From inside a Uniswap unlock in
    /// which it has redeemed one unit of the index, the executor would have
    /// Bankr report no value for the index: the approval would go through with
    /// the evaluator's start left open, for whoever takes it at a moment that
    /// suits them. The approval does not run there.
    function test_theApproval_isNotExecutedWhileTheIndexIsMidTrade() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_stockDeal(BnkrEvaluatorType.INDEX_PRICE, _terms(0))));

        Trader t = newTrader(10e6);
        buy(t, stocks, 10e6);
        InsideUnlock x = new InsideUnlock(POOL_MANAGER);
        t.exec(stocks, abi.encodeCall(IERC20.transfer, (address(x), 1)));
        voteDacProposal(h.approvalProposalId, true);

        vm.expectRevert(BnkrIndexLib.IndexUnsettled.selector);
        x.run(stocks, address(dac), abi.encodeCall(dac.executeDACProposal, (h.approvalProposalId)));
        assertFalse(IDealCell(h.dealCell).isApproved());

        // Sent plainly it goes through, and the start is taken in it.
        uint256 fair = _priceOf(stocks);
        dac.executeDACProposal(h.approvalProposalId);
        assertEq(e.startedAt(), block.timestamp);
        assertEq(e.startPrice(), fair);
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();
    }

    /// The basket is written down for every share that could be redeemed, so
    /// an index with less than one whole share out beside the burned one has
    /// its start taken at the approval like any other.
    function test_basket_startsAtTheApproval_withLessThanAShareOut() public {
        (address[] memory components, uint16[] memory weights) = stockBasket();
        address owner = makeAddr("small-index-owner");
        fundUsdc(owner, 350e6);
        vm.startPrank(owner);
        USDC.approve(address(FACTORY), 350e6);
        address small = FACTORY.createIndex(
            CreateParams({
                name: "Small",
                symbol: "DACXS",
                components: components,
                weightsBps: weights,
                rebalance: ModeConfig({mode: 1, rule: 0, driftBps: 0}),
                rebalancer: address(0),
                feeRecipient: address(0),
                payToken: address(USDC),
                deadMintAmount: 200e6,
                creatorBuyAmount: 150e6,
                creatorBuyMinShares: 0.7e18,
                salt: keccak256("DACXS"),
                feeBps: 50,
                holderShareBps: 0
            })
        );
        vm.stopPrank();

        IndexBasketEvaluator e =
            IndexBasketEvaluator(address(_deal(small, owner, 6000, BnkrEvaluatorType.INDEX_BASKET, _terms(0))));
        _approve();
        assertEq(e.startedAt(), IDealCell(h.dealCell).approvedAt(), "taken at the approval");
        assertLt(e.basketShares(), 1e18, "for the three quarters of a share that are out");
        assertEq(e.basket().length, 5);
        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertApproxEqAbs(level, 1e18, 1e13, "where it started, to the stocks' eight decimals");
    }
}
