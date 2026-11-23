// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader, BankrErrors} from "./BaseFork.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {CreateParams, ModeConfig, PlanView, Target, IIndexVault} from "../../src/bankr/IBankr.sol";
import {
    AttachConfig,
    BnkrDealType,
    BnkrEvaluatorType,
    BnkrProposalType,
    IndexPerformanceConfig
} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {IndexPerformanceEvaluator} from "../../src/evaluators/IndexPerformanceEvaluator.sol";
import {IndexPriceEvaluator} from "../../src/evaluators/IndexPriceEvaluator.sol";
import {IndexBasketEvaluator} from "../../src/evaluators/IndexBasketEvaluator.sol";

/// A coin nobody has listed anywhere, of which there is as much as anybody likes.
contract Pump is ERC20 {
    constructor() ERC20("Pump", "PUMP") {
        _mint(msg.sender, 1e36);
    }
}

/// @notice What a gift to an index is worth, to its holders and to the agents
///         who are paid for the index's price.
///
///         The two index evaluators read the index's value from Bankr, and
///         Bankr counts what the index holds, however it got there. Whoever
///         gives the index something its holders can redeem has raised its
///         price for real: the gift is the holders' from that moment, each
///         share's part of it. The module takes that for what it is, a
///         donation to the holders, and lets it count: agents can make up a
///         loss that way, or reach a level their rewards unlock at, by paying
///         the holders the difference.
///
///         What counts is only what a holder could take out again, at a price
///         Bankr vouches for: the index's own components, and shares given up.
///         A token the index does not hold as a component counts for nothing,
///         and a coin Bankr has not listed can never become one.
contract IndexGiftsTest is BnkrFixture {
    address stocks;
    address[] comps;

    DealHandle h;
    BnkrIndexManagerDeal deal_;

    function setUp() public {
        setUpModule();
        // The agent's own index: 150 USDC seed, 1.5 USDC dead mint. Its seed is locked for 24 hours.
        stocks = createStockIndexAs(agent, "DACXG");
        comps = IIndexVault(stocks).components();
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    /// From 10% up to 50% up, along a straight line, for all of the deal's rewards.
    function _terms() internal pure returns (IndexPerformanceConfig memory c) {
        c.hurdle = 1.1e18;
        c.target = 1.5e18;
        c.curve = new int256[](2);
        c.curve[1] = 1e18;
        c.rewardShare = 1e18;
    }

    function _activeDeal(bytes4 kind, bool lockRoles) internal returns (IndexPerformanceEvaluator evaluator) {
        AttachConfig memory c = AttachConfig({
            vault: stocks,
            currentRebalancer: agent,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 6000,
            expectedComponents: comps,
            rewards: defaultRewards(),
            governance: lockRoles ? lockedGovernance() : defaultGovernance()
        });
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = kind;
        IndexPerformanceConfig memory terms = _terms();
        if (lockRoles) terms.closeAfter = 365 days;
        p.evaluatorConfig = abi.encode(terms);
        h = createDeal(p);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        stakeToDeal(agent, h.dealCell, 10_000);

        vm.startPrank(agent);
        REBALANCER.transferRebalancer(stocks, address(deal_));
        FEE_SPLITTER.setCreatorRecipient(stocks, address(deal_));
        vm.stopPrank();

        voteAndExecuteDacProposal(h.approvalProposalId);
        evaluator = IndexPerformanceEvaluator(h.evaluatorAddr);
        assertEq(evaluator.startedAt(), IDealCell(h.dealCell).approvedAt(), "the start was taken at the approval");
    }

    function _value(address vault) internal view returns (uint256 nav, uint256 price) {
        bool complete;
        (nav,, price, complete) = LENS.navUsdE18(vault);
        assertTrue(complete, "every asset has a fresh price");
    }

    function _price() internal view returns (uint256 price) {
        (, price) = _value(stocks);
    }

    function _converted() internal view returns (uint256) {
        return IDealCell(h.dealCell).rewardsConvertedPct();
    }

    function _evaluate() internal {
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
    }

    /// @dev Redeems `shares` in kind to the trader itself, giving up the assets in `forfeit`.
    function _redeem(Trader t, uint256 shares, address[] memory forfeit) internal {
        t.exec(
            stocks,
            abi.encodeCall(IIndexVault.redeem, (shares, address(t), new address[](0), new uint256[](0), forfeit))
        );
    }

    /// @dev Somebody with `usdc` buys the index, takes `shares` of it out in
    ///      kind and sends every stock it was paid straight back to the vault:
    ///      plain transfers of the index's own components.
    function _giveComponents(uint256 usdc, uint256 shares) internal returns (Trader giver) {
        giver = newTrader(usdc);
        buy(giver, stocks, usdc);
        _redeem(giver, shares, new address[](0));
        for (uint256 i = 0; i < comps.length; i++) {
            uint256 held = IERC20(comps[i]).balanceOf(address(giver));
            assertGt(held, 0, "the giver was paid this component by the redeem");
            giver.exec(comps[i], abi.encodeCall(IERC20.transfer, (stocks, held)));
        }
    }

    function _passAgentProposal(ProposalParams memory params) internal returns (uint256 id) {
        vm.prank(agent);
        id = Deal(h.dealAddr).createStakedAgentProposal(params);
        vm.warp(block.timestamp + 1);
        address proposal = Deal(h.dealAddr).getProposal(id);
        vm.prank(agent);
        IVoting(proposal).vote(true);
    }

    /*//////////////////////////////////////////////////////////////
                     WHAT COUNTS: SOMETHING A HOLDER CAN REDEEM
    //////////////////////////////////////////////////////////////*/

    /// The index's own components, sent to it: the price is up for every
    /// holder, and so is the level the agents are paid for.
    function test_componentsGivenToTheIndex_areItsHoldersGain_andCountForTheAgents() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_activeDeal(BnkrEvaluatorType.INDEX_PRICE, false)));
        uint256 startPrice = e.startPrice();
        assertEq(startPrice, _price());

        // Somebody else holds the index too.
        Trader holder = newTrader(100e6);
        uint256 holderShares = buy(holder, stocks, 100e6);
        uint256 priceBefore = _price();
        (uint256 navBefore,) = _value(stocks);

        // Nothing has happened to the index: an evaluation unlocks nothing.
        _evaluate();
        assertEq(_converted(), 0);

        _giveComponents(600e6, 200e18);

        // Bankr counts what the vault now holds: no asset's price moved, and the index is worth more.
        uint256 priceAfter = _price();
        assertGt(priceAfter, startPrice * 150 / 100, "past the level everything unlocks at");

        // The other holder is richer by its shares' part of the gift, to redeem whenever it likes.
        uint256 gained = holderShares * (priceAfter - priceBefore) / 1e18;
        assertGt(gained, 100e18 * 50 / 100, "more than half of what it paid in, as a present");
        emit log_named_decimal_uint("index value before the gift, USD", navBefore, 18);
        emit log_named_decimal_uint("the other holder's gain, USD", gained, 18);

        // And the agents are paid for the level the index has reached.
        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertGt(level, 1.5e18);
        _evaluate();
        assertEq(_converted(), 1e18, "every reward unlocked");
    }

    /// Shares given up count the same: burned with every asset forfeited
    /// (`redeem`'s own option), their backing stays in the vault for the rest.
    function test_sharesGivenUp_countTheSame() public {
        IndexBasketEvaluator e = IndexBasketEvaluator(address(_activeDeal(BnkrEvaluatorType.INDEX_BASKET, false)));
        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertApproxEqRel(level, 1e18, 1e13, "the index is worth its own basket at the start");

        Trader giver = newTrader(600e6);
        buy(giver, stocks, 600e6);
        _redeem(giver, 200e18, comps);
        for (uint256 i = 0; i < comps.length; i++) {
            assertEq(IERC20(comps[i]).balanceOf(address(giver)), 0, "nothing was paid out");
        }

        (measured, level) = e.level();
        assertTrue(measured);
        assertGt(level, 1.5e18, "each share left stands for more than half again of the starting basket");
        _evaluate();
        assertEq(_converted(), 1e18);
    }

    /// The kernel closes a deal the moment every reward is converted, so the
    /// gift that unlocks everything also ends the deal: one with locked roles
    /// gives its index back then, before the end its terms name.
    function test_theGiftThatUnlocksEverything_alsoEndsALockedDeal() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_activeDeal(BnkrEvaluatorType.INDEX_PRICE, true)));
        assertEq(e.closesAt(), IDealCell(h.dealCell).approvedAt() + 365 days, "the deal was to run a year");

        _giveComponents(600e6, 200e18);
        _evaluate();
        assertEq(_converted(), 1e18);
        assertTrue(IDealCell(h.dealCell).isClosed(), "nothing is left to earn: the kernel closed it");

        deal_.reclaim();
        assertEq(REBALANCER.pendingRebalancerOf(stocks), agent, "the index goes back to who handed it over");
    }

    /*//////////////////////////////////////////////////////////////
                      WHAT DOES NOT: ANYTHING ELSE SENT THERE
    //////////////////////////////////////////////////////////////*/

    /// USDC sent straight to an index that does not hold USDC is no part of
    /// its value: Bankr values an index's components and nothing else, and a
    /// redeeming holder is not paid it either.
    function test_usdcSentToAnIndexThatDoesNotHoldIt_countsForNothing() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_activeDeal(BnkrEvaluatorType.INDEX_PRICE, false)));
        (uint256 navBefore, uint256 priceBefore) = _value(stocks);

        fundUsdc(stocks, 5_000e6);
        (uint256 navAfter, uint256 priceAfter) = _value(stocks);
        assertEq(navAfter, navBefore, "thirty times the index's value in USDC, and not a cent of it counts");
        assertEq(priceAfter, priceBefore);

        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertEq(level, 1e18);
        _evaluate();
        assertEq(_converted(), 0);
    }

    /// The way to give an index USDC is to buy it with the USDC, which turns
    /// it into the index's components at Bankr's price, and give the shares up.
    function test_usdcGivenByBuyingTheIndexAndGivingTheSharesUp_counts() public {
        _activeDeal(BnkrEvaluatorType.INDEX_PRICE, false);
        (uint256 navBefore, uint256 priceBefore) = _value(stocks);

        Trader giver = newTrader(100e6);
        uint256 shares = buy(giver, stocks, 100e6);
        (, uint256 priceBought) = _value(stocks);
        assertApproxEqRel(priceBought, priceBefore, 0.01e18, "a buy is no gift: the price stays");
        _redeem(giver, shares, comps);

        (uint256 navAfter, uint256 priceAfter) = _value(stocks);
        assertApproxEqRel(
            navAfter - navBefore, 100e18, 0.02e18, "the index is worth 100 USDC more, less the trading fee"
        );
        assertGt(priceAfter, priceBefore * 150 / 100, "and nobody new holds a share of it");
    }

    /// USDC can also be made a component: Bankr lists it, with a price feed,
    /// so a rebalance the agents pass is accepted with USDC among its targets.
    /// From then on what the vault holds of it counts, a gift included, and a
    /// later rebalance turns it into anything else Bankr lists.
    function test_usdcCanBecomeAComponent_byARebalanceTheAgentsPass() public {
        _activeDeal(BnkrEvaluatorType.INDEX_PRICE, false);
        assertTrue(REGISTRY.isListed(address(USDC)));
        assertTrue(REGISTRY.isBuyable(address(USDC)));

        // META out, USDC in: a 15% swap.
        Target[] memory targets = stockSwapTargets();
        targets[4] = Target({token: address(USDC), weightBps: 1500});
        uint256 id = _passAgentProposal(
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(targets)
            })
        );
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        PlanView memory plan = REBALANCER.planOf(stocks);
        assertEq(plan.targets[4].token, address(USDC), "Bankr took the plan");
    }

    /// And in an index that holds USDC, USDC sent to it counts dollar for dollar.
    function test_usdcSentToAnIndexThatHoldsIt_countsDollarForDollar() public {
        address[] memory components = new address[](3);
        components[0] = NVDA;
        components[1] = AMZN;
        components[2] = address(USDC);
        uint16[] memory weights = new uint16[](3);
        weights[0] = 4000;
        weights[1] = 4000;
        weights[2] = 2000;
        fundUsdc(agent, 151_500_324);
        vm.startPrank(agent);
        USDC.approve(address(FACTORY), 151_500_324);
        address withUsdc = FACTORY.createIndex(
            CreateParams({
                name: "Stocks and Dollars",
                symbol: "DACXU",
                components: components,
                weightsBps: weights,
                rebalance: ModeConfig({mode: 1, rule: 0, driftBps: 0}),
                rebalancer: address(0),
                feeRecipient: address(0),
                payToken: address(USDC),
                deadMintAmount: 1_500_324,
                creatorBuyAmount: 150e6,
                creatorBuyMinShares: 98e18,
                salt: keccak256("DACXU"),
                feeBps: 50,
                holderShareBps: 0
            })
        );
        vm.stopPrank();

        (uint256 navBefore,) = _value(withUsdc);
        fundUsdc(withUsdc, 100e6);
        (uint256 navAfter,) = _value(withUsdc);
        assertApproxEqRel(navAfter - navBefore, 100e18, 0.001e18, "one hundred dollars more");
    }

    /// Any other token Bankr lists but this index does not hold: nothing, like the USDC above.
    function test_aListedTokenTheIndexDoesNotHold_countsForNothing() public {
        _activeDeal(BnkrEvaluatorType.INDEX_PRICE, false);
        assertTrue(REGISTRY.isListed(WETH));
        (uint256 navBefore, uint256 priceBefore) = _value(stocks);

        deal(WETH, stocks, 100e18);
        assertEq(IERC20(WETH).balanceOf(stocks), 100e18);
        (uint256 navAfter, uint256 priceAfter) = _value(stocks);
        assertEq(navAfter, navBefore);
        assertEq(priceAfter, priceBefore);
    }

    /// A coin with a price somebody made up in a pool of their own: Bankr has
    /// not listed it, so it has no price at Bankr at all, it counts for nothing
    /// in the vault, and no rebalance can ever make it a component. Listing is
    /// Bankr's own slow governance, and what it lists it prices itself, from a
    /// Chainlink feed or its own signed quotes, never from a pool.
    function test_aCoinBankrHasNotListed_countsForNothing_andCanNeverBecomeAComponent() public {
        IndexPriceEvaluator e = IndexPriceEvaluator(address(_activeDeal(BnkrEvaluatorType.INDEX_PRICE, false)));
        (uint256 navBefore, uint256 priceBefore) = _value(stocks);

        Pump pump = new Pump();
        assertFalse(REGISTRY.isListed(address(pump)));
        vm.expectRevert();
        PRICE_MODULE.price(address(pump));

        pump.transfer(stocks, 1e30);
        (uint256 navAfter, uint256 priceAfter) = _value(stocks);
        assertEq(navAfter, navBefore);
        assertEq(priceAfter, priceBefore);
        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertEq(level, 1e18);

        // A rebalance into it is not even put to the vote: Bankr refuses such targets.
        Target[] memory targets = stockSwapTargets();
        targets[4] = Target({token: address(pump), weightBps: 1500});
        vm.expectRevert(BankrErrors.INVALID_TARGETS);
        vm.prank(agent);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(targets)
                })
            );
    }
}
