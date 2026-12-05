// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {EvaluationResult} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IIndexLens, IPriceModule} from "../src/bankr/IBankr.sol";
import {BnkrDealType, BnkrEvaluatorType, IndexPerformanceConfig, TimeUnlockConfig} from "../src/BnkrIndexTypes.sol";
import {CoreEvaluatorType} from "dac-cloud/modules/core/CoreModuleDeals.sol";
import {BnkrIndexModuleFactory} from "../src/BnkrIndexModuleFactory.sol";
import {BnkrIndexEvaluatorFactory} from "../src/evaluators/BnkrIndexEvaluatorFactory.sol";
import {IndexPerformanceEvaluator} from "../src/evaluators/IndexPerformanceEvaluator.sol";
import {IndexPriceEvaluator} from "../src/evaluators/IndexPriceEvaluator.sol";
import {IndexBasketEvaluator} from "../src/evaluators/IndexBasketEvaluator.sol";
import {TimeUnlockEvaluator} from "../src/evaluators/TimeUnlockEvaluator.sol";
import {evenUnlock} from "../script/common/TimeUnlock.sol";

/// @dev Stands in for the DAC cell (it names the deal manager), the deal cell
///      (approval time, rewards converted, the deal) and the deal (its index).
contract KernelStub {
    address public getDealManager;
    uint256 public rewardsConvertedPct;
    uint256 public approvedAt;
    address public vault;

    constructor(address manager, address vault_) {
        getDealManager = manager;
        vault = vault_;
    }

    function deal() external view returns (address) {
        return address(this);
    }

    function setConverted(uint256 pct) external {
        rewardsConvertedPct = pct;
    }

    function approve() external {
        approvedAt = block.timestamp;
    }
}

/// @dev The index itself, as far as an evaluator asks it: whether it is in the
///      middle of a trade, and how many of its shares could be redeemed.
contract VaultStub {
    bool public isLocked;
    uint256 public pendingSold;
    /// Two shares out, one of them the share Bankr burns: one could be redeemed.
    uint256 public circulatingSupply = 2e18;
    uint256 public unvested;

    function setLocked(bool yes) external {
        isLocked = yes;
    }

    function setPendingSold(uint256 shares) external {
        pendingSold = shares;
    }

    function setSupply(uint256 circulating, uint256 streaming) external {
        (circulatingSupply, unvested) = (circulating, streaming);
    }
}

/// @dev Bankr's lens and price module, with prices a test sets by hand.
contract BankrStub {
    uint256 public indexPrice = 2e18;
    bool public complete = true;
    bool public lensBroken;
    bool public previewBroken;

    address[] internal _tokens;
    uint256[] internal _amounts;
    mapping(address => uint256) public priceOf; // USD per whole 18-decimal token
    mapping(address => bool) public stale;

    function priceModule() external view returns (address) {
        return address(this);
    }

    function setIndexPrice(uint256 price) external {
        indexPrice = price;
    }

    function setComplete(bool yes) external {
        complete = yes;
    }

    function breakLens(bool yes) external {
        lensBroken = yes;
    }

    function breakPreview(bool yes) external {
        previewBroken = yes;
    }

    function setBasket(address[] memory tokens, uint256[] memory amounts) external {
        _tokens = tokens;
        _amounts = amounts;
    }

    function setPrice(address token, uint256 price) external {
        priceOf[token] = price;
    }

    function setStale(address token, bool yes) external {
        stale[token] = yes;
    }

    /// Rounds of hashing one price read costs: a stand-in for an index of many assets.
    uint256 public work;

    function setWork(uint256 rounds) external {
        work = rounds;
    }

    function _read() internal view {
        bytes32 h;
        for (uint256 i = 0; i < work; i++) {
            h = keccak256(abi.encode(h, i));
        }
    }

    function assetPrice() external view returns (uint256) {
        _read();
        return indexPrice;
    }

    /// Like Bankr's lens, it reads a price in a call of its own and takes a
    /// failed read for a missing price: the answer is then "not complete".
    function navUsdE18(address) external view returns (uint256, uint256, uint256, bool) {
        require(!lensBroken, "lens");
        try this.assetPrice() returns (uint256 price) {
            return (price * 1_000, 1_000e18, price, complete);
        } catch {
            return (0, 1_000e18, 0, false);
        }
    }

    function previewRedeem(address, uint256) external view returns (address[] memory, uint256[] memory) {
        require(!previewBroken, "locked");
        return (_tokens, _amounts);
    }

    function valueUsd(address token, uint256 amount, bool) external view returns (uint256, uint8) {
        require(!stale[token], "stale");
        _read();
        return (amount * priceOf[token] / 1e18, 0);
    }
}

contract IndexEvaluatorsTest is Test {
    KernelStub kernel;
    BankrStub bankr;
    address manager = makeAddr("deal-manager");
    address vault;
    VaultStub index;
    address stockA = makeAddr("stock-a");
    address stockB = makeAddr("stock-b");
    uint256 t0;

    function setUp() public {
        vm.warp(1_800_000_000);
        t0 = block.timestamp;
        index = new VaultStub();
        vault = address(index);
        kernel = new KernelStub(manager, vault);
        bankr = new BankrStub();

        // One share of the index stands for 0.01 A and 0.02 B: at $100 and $50 that is its $2.
        address[] memory tokens = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        (tokens[0], amounts[0]) = (stockA, 0.01e18);
        (tokens[1], amounts[1]) = (stockB, 0.02e18);
        bankr.setBasket(tokens, amounts);
        bankr.setPrice(stockA, 100e18);
        bankr.setPrice(stockB, 50e18);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _line() internal pure returns (int256[] memory curve) {
        curve = new int256[](2);
        curve[1] = 1e18;
    }

    /// From 10% up to 50% up, along a straight line, for all of the deal's rewards.
    function _terms() internal pure returns (IndexPerformanceConfig memory) {
        return
            IndexPerformanceConfig({hurdle: 1.1e18, target: 1.5e18, curve: _line(), rewardShare: 1e18, closeAfter: 0});
    }

    function _price(IndexPerformanceConfig memory c) internal returns (IndexPriceEvaluator) {
        return new IndexPriceEvaluator(address(kernel), 1, address(kernel), IIndexLens(address(bankr)), c);
    }

    function _basket(IndexPerformanceConfig memory c) internal returns (IndexBasketEvaluator) {
        return new IndexBasketEvaluator(
            address(kernel), 1, address(kernel), IIndexLens(address(bankr)), IPriceModule(address(bankr)), c
        );
    }

    /// The DAC approves, and the kernel tells the evaluator as it does on approval:
    /// a hook that fails for a reason of its own is passed over.
    function _approve(IndexPerformanceEvaluator e) internal returns (bool started) {
        kernel.approve();
        vm.prank(manager);
        try e.onDealActivated() {
            return true;
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), IndexPerformanceEvaluator.CannotStartNow.selector, "its own reason");
            return false;
        }
    }

    /// Evaluates as the kernel would, and feeds the unlock back like the kernel does.
    function _evaluate(IndexPerformanceEvaluator e) internal returns (EvaluationResult[] memory results) {
        vm.prank(manager);
        results = e.evaluateDeal(1, address(kernel), address(0), manager);
        for (uint256 i = 0; i < results.length; i++) {
            if (results[i].action == 1) kernel.setConverted(kernel.rewardsConvertedPct() + results[i].percent);
        }
    }

    /// The whole market moves by `bps` of itself: every asset, and so the index.
    function _market(uint256 bps) internal {
        bankr.setPrice(stockA, bankr.priceOf(stockA) * bps / 10_000);
        bankr.setPrice(stockB, bankr.priceOf(stockB) * bps / 10_000);
        bankr.setIndexPrice(bankr.indexPrice() * bps / 10_000);
    }

    /*//////////////////////////////////////////////////////////////
                              THE START
    //////////////////////////////////////////////////////////////*/

    function test_nothingBeforeTheDacApproves() public {
        IndexPriceEvaluator e = _price(_terms());
        bankr.setIndexPrice(10e18);

        assertEq(e.startedAt(), 0);
        (bool measured,) = e.level();
        assertFalse(measured);
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();
        assertEq(_evaluate(e).length, 0);
        assertEq(e.startedAt(), 0, "an evaluation before the approval starts nothing");
    }

    function test_theStartIsTakenWhenTheDacApproves() public {
        IndexPriceEvaluator e = _price(_terms());

        // The index moves while the DAC votes. That is not the agents' yet.
        vm.warp(t0 + 5 days);
        bankr.setIndexPrice(3e18);
        _approve(e);

        assertEq(e.startPrice(), 3e18);
        assertEq(e.startedAt(), t0 + 5 days);
        assertEq(e.vault(), vault);
        (bool measured, uint256 value) = e.level();
        assertTrue(measured);
        assertEq(value, 1e18, "it starts where it starts");
    }

    function test_onlyTheKernelCallsTheHook_andOnlyTheKernelEvaluates() public {
        IndexPriceEvaluator e = _price(_terms());
        kernel.approve();

        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        e.onDealActivated();
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        e.evaluateDeal(1, address(kernel), address(0), manager);
        assertTrue(e.permitMint(address(0), address(0), 0));
    }

    function test_whereTheHookCouldNotTakeIt_theFirstCompleteReadingIsTheStart_whoeverAsks() public {
        IndexPriceEvaluator e = _price(_terms());

        // One asset has no fresh price in the block of the approval.
        bankr.setComplete(false);
        _approve(e);
        assertEq(e.startedAt(), 0);
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();

        // Once it has, anybody takes the start: an agent, a holder, a keeper.
        vm.warp(t0 + 1 hours);
        bankr.setComplete(true);
        bankr.setIndexPrice(2.2e18);
        vm.prank(makeAddr("anybody"));
        e.start();
        assertEq(e.startPrice(), 2.2e18);

        // And once only.
        bankr.setIndexPrice(1e18);
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();
        assertEq(e.startPrice(), 2.2e18);
    }

    function test_anEvaluationTakesTheStartToo_andUnlocksNothingThatTime() public {
        IndexPriceEvaluator e = _price(_terms());
        bankr.breakLens(true);
        _approve(e);
        assertEq(e.startedAt(), 0);

        bankr.breakLens(false);
        bankr.setIndexPrice(4e18);
        assertEq(_evaluate(e).length, 0);
        assertEq(e.startPrice(), 4e18, "the start, not a gain");
    }

    function test_anEvaluatorAddedToALiveDeal_startsWhenItIsMade() public {
        kernel.approve();
        vm.warp(t0 + 90 days);
        bankr.setIndexPrice(7e18);

        IndexPriceEvaluator e = _price(_terms());
        assertEq(e.startPrice(), 7e18);
        assertEq(e.startedAt(), t0 + 90 days);
    }

    /*//////////////////////////////////////////////////////////////
                         THE PRICE, AND THE CURVE
    //////////////////////////////////////////////////////////////*/

    function test_price_unlocksAlongTheCurve_betweenTheHurdleAndTheTarget() public {
        IndexPriceEvaluator e = _price(_terms());
        _approve(e); // at $2

        bankr.setIndexPrice(2.1e18); // +5%: below the hurdle
        assertEq(_evaluate(e).length, 0);

        bankr.setIndexPrice(2.2e18); // +10%: at the hurdle, where the line starts from nothing
        assertEq(_evaluate(e).length, 0);

        bankr.setIndexPrice(2.6e18); // +30%: halfway
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 1, "convert");
        assertEq(results[0].percent, 0.5e18);

        bankr.setIndexPrice(3e18); // +50%: the target
        assertEq(_evaluate(e)[0].percent, 0.5e18, "the other half");

        bankr.setIndexPrice(30e18); // nothing more to give
        assertEq(_evaluate(e).length, 0);
        assertEq(e.unlocked(), 1e18);
    }

    function test_price_whatAGoodMomentUnlockedStaysUnlocked() public {
        IndexPriceEvaluator e = _price(_terms());
        _approve(e);

        // Whoever evaluates picks the moment: here, a good one.
        bankr.setIndexPrice(2.6e18);
        assertEq(_evaluate(e)[0].percent, 0.5e18);

        // The index falls back, below where it started. Nothing is taken away, nothing is added.
        bankr.setIndexPrice(1.5e18);
        assertEq(_evaluate(e).length, 0);
        assertEq(e.unlocked(), 0.5e18);

        // A lesser high than the first adds nothing either.
        bankr.setIndexPrice(2.4e18);
        assertEq(_evaluate(e).length, 0);

        // A higher one adds the difference.
        bankr.setIndexPrice(2.8e18);
        assertEq(_evaluate(e)[0].percent, 0.25e18);
    }

    function test_price_aSteeperCurveKeepsTheRewardsForAGoodPrice() public {
        // The square: a quarter of the way there pays a sixteenth.
        IndexPerformanceConfig memory c = _terms();
        c.curve = new int256[](3);
        c.curve[2] = 1e18;
        IndexPriceEvaluator e = _price(c);
        _approve(e);

        assertEq(e.unlockedAt(1.2e18), 0.0625e18);
        assertEq(e.unlockedAt(1.3e18), 0.25e18);
        assertEq(e.unlockedAt(1.4e18), 0.5625e18);
        assertEq(e.unlockedAt(1.5e18), 1e18);

        // The moment still counts, but only a good level makes it worth picking.
        bankr.setIndexPrice(2.4e18); // +20%
        assertEq(_evaluate(e)[0].percent, 0.0625e18);
    }

    function test_price_aCurveCanPaySomethingAtTheHurdle_andNeverMoreThanItsShare() public {
        IndexPerformanceConfig memory c = _terms();
        c.rewardShare = 0.8e18;
        c.curve = new int256[](2);
        (c.curve[0], c.curve[1]) = (0.3e18, 1.4e18); // 30% on reaching the hurdle, steep from there
        IndexPriceEvaluator e = _price(c);

        assertEq(e.unlockedAt(1.1e18 - 1), 0, "nothing below the hurdle");
        assertEq(e.unlockedAt(1.1e18), 0.24e18, "30% of its 80%");
        assertEq(e.unlockedAt(1.3e18), 0.8e18, "the curve is cut at all of its share");
        assertEq(e.unlockedAt(9e18), 0.8e18);
    }

    function test_price_aCurveThatDipsBelowZeroPaysNothingThere() public {
        IndexPerformanceConfig memory c = _terms();
        c.curve = new int256[](2);
        (c.curve[0], c.curve[1]) = (-0.5e18, 1.5e18); // nothing over the first third of the way
        IndexPriceEvaluator e = _price(c);

        assertEq(e.unlockedAt(1.2e18), 0);
        assertEq(e.unlockedAt(1.3e18), 0.25e18);
        assertEq(e.unlockedAt(1.5e18), 1e18);
    }

    function test_price_noReadingWithoutACompletePrice() public {
        IndexPriceEvaluator e = _price(_terms());
        _approve(e);
        bankr.setIndexPrice(3e18);

        // An asset of the index has no fresh price: Bankr calls the NAV incomplete.
        bankr.setComplete(false);
        (bool measured,) = e.level();
        assertFalse(measured);
        assertEq(_evaluate(e).length, 0);

        // The lens itself fails: the evaluation still goes through, with nothing.
        bankr.setComplete(true);
        bankr.breakLens(true);
        assertEq(_evaluate(e).length, 0);

        bankr.breakLens(false);
        assertEq(_evaluate(e)[0].percent, 1e18);
    }

    function test_neverAsksForMoreThanTheDealCanStillConvert() public {
        IndexPriceEvaluator e = _price(_terms());
        _approve(e);

        // Another evaluator already converted 70% of the deal's rewards.
        kernel.setConverted(0.7e18);
        bankr.setIndexPrice(3e18);
        assertEq(_evaluate(e)[0].percent, 0.3e18);
        assertEq(_evaluate(e).length, 0);
    }

    function test_closesTheDealAtItsEnd_withAPriceOrWithout() public {
        IndexPerformanceConfig memory c = _terms();
        c.closeAfter = 180 days;
        IndexPriceEvaluator e = _price(c);
        assertEq(e.closesAt(), 0, "no end before the approval");

        vm.warp(t0 + 6 days);
        _approve(e);
        assertEq(e.closesAt(), t0 + 186 days, "counted from the approval");

        vm.warp(t0 + 186 days - 1);
        bankr.setIndexPrice(2.6e18);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 1, "a day early: an unlock, no close");

        // At the end the index has no price. The deal closes all the same.
        vm.warp(t0 + 186 days);
        bankr.setComplete(false);
        results = _evaluate(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 3, "close");

        // With a price at the end, the last reading still counts before the close.
        bankr.setComplete(true);
        IndexPriceEvaluator again = _price(c); // made on a live deal: starts now, ends 180 days on
        assertEq(again.closesAt(), block.timestamp + 180 days);
        vm.warp(block.timestamp + 180 days);
        bankr.setIndexPrice(bankr.indexPrice() * 15 / 10);
        kernel.setConverted(0);
        results = _evaluate(again);
        assertEq(results.length, 2);
        assertEq(results[0].percent, 1e18);
        assertEq(results[1].action, 3);
    }

    function test_rejectsTermsThatCannotWork() public {
        IndexPerformanceConfig memory c = _terms();
        c.hurdle = 0;
        vm.expectRevert(IndexPerformanceEvaluator.InvalidConfig.selector);
        _price(c);

        c = _terms();
        c.target = c.hurdle;
        vm.expectRevert(IndexPerformanceEvaluator.InvalidConfig.selector);
        _price(c);

        c = _terms();
        c.rewardShare = 1e18 + 1;
        vm.expectRevert(IndexPerformanceEvaluator.InvalidConfig.selector);
        _price(c);

        c = _terms();
        c.curve = new int256[](0);
        vm.expectRevert(IndexPerformanceEvaluator.InvalidConfig.selector);
        _price(c);

        c.curve = new int256[](9);
        vm.expectRevert(IndexPerformanceEvaluator.InvalidConfig.selector);
        _price(c);

        c = _terms();
        c.curve[1] = 1e24 + 1;
        vm.expectRevert(IndexPerformanceEvaluator.InvalidConfig.selector);
        _basket(c);

        // A hurdle below the start is the DAC's to choose: rewards for an index that held up.
        c = _terms();
        (c.hurdle, c.target) = (0.9e18, 1.2e18);
        IndexPriceEvaluator e = _price(c);
        assertEq(e.unlockedAt(1e18), uint256(1e18) / 3);
    }

    function testFuzz_theCurveNeverPaysMoreThanItsShare_norForLess(
        uint256 a,
        uint256 b,
        int256 c0,
        int256 c1,
        int256 c2
    ) public {
        IndexPerformanceConfig memory c = _terms();
        c.rewardShare = 0.6e18;
        c.curve = new int256[](3);
        c.curve[0] = bound(c0, -1e24, 1e24);
        c.curve[1] = bound(c1, -1e24, 1e24);
        c.curve[2] = bound(c2, -1e24, 1e24);
        IndexPriceEvaluator e = _price(c);

        a = bound(a, 0, 100e18);
        b = bound(b, 0, 100e18);
        assertLe(e.unlockedAt(a), 0.6e18);
        assertLe(e.unlockedAt(b), 0.6e18);
        if (a < c.hurdle) assertEq(e.unlockedAt(a), 0);
        // Past the target the level no longer matters.
        if (a >= c.target && b >= c.target) assertEq(e.unlockedAt(a), e.unlockedAt(b));
    }

    /*//////////////////////////////////////////////////////////////
                           THE STARTING BASKET
    //////////////////////////////////////////////////////////////*/

    function test_basket_writesDownWhatOneShareStoodFor() public {
        // A component the index holds none of is left out.
        address[] memory tokens = new address[](3);
        uint256[] memory amounts = new uint256[](3);
        (tokens[0], amounts[0]) = (stockA, 0.01e18);
        (tokens[1], amounts[1]) = (makeAddr("empty"), 0);
        (tokens[2], amounts[2]) = (stockB, 0.02e18);
        bankr.setBasket(tokens, amounts);

        IndexBasketEvaluator e = _basket(_terms());
        _approve(e);

        IndexBasketEvaluator.Holding[] memory held = e.basket();
        assertEq(held.length, 2);
        assertEq(held[0].token, stockA);
        assertEq(held[0].amount, 0.01e18);
        assertEq(held[1].token, stockB);
        assertEq(held[1].amount, 0.02e18);

        (bool measured, uint256 value) = e.level();
        assertTrue(measured);
        assertEq(value, 1e18, "the index is worth its own basket");
    }

    function test_basket_aRisingMarketAlonePaysNothing_whereThePricePaysEverything() public {
        IndexBasketEvaluator basket = _basket(_terms());
        IndexPriceEvaluator price = _price(_terms());
        kernel.approve();
        vm.startPrank(manager);
        basket.onDealActivated();
        price.onDealActivated();
        vm.stopPrank();

        // Everything doubles. Nobody managed anything.
        _market(20_000);

        (, uint256 level) = basket.level();
        assertEq(level, 1e18);
        assertEq(_evaluate(basket).length, 0, "no better than leaving the index alone");

        (, level) = price.level();
        assertEq(level, 2e18);
        assertEq(_evaluate(price)[0].percent, 1e18, "the price evaluator pays for the market");
    }

    function test_basket_paysForWhatTheAgentsChanged() public {
        IndexBasketEvaluator e = _basket(_terms());
        _approve(e);

        // The agents moved the index out of A before it fell by half. The index
        // is worth $2.60; what one share stood for at the start is worth $1.50 now.
        bankr.setPrice(stockA, 50e18);
        bankr.setIndexPrice(1.95e18);
        (, uint256 level) = e.level();
        assertEq(level, 1.3e18, "30% better off than untouched, in a falling market");
        assertEq(_evaluate(e)[0].percent, 0.5e18);
    }

    function test_basket_badManagementPaysNothing_evenWhenTheIndexRose() public {
        IndexBasketEvaluator e = _basket(_terms());
        _approve(e);

        // The market rose by half. The index, after what the agents did to it, by a fifth.
        _market(15_000);
        bankr.setIndexPrice(2.4e18);
        (, uint256 level) = e.level();
        assertEq(level, 0.8e18);
        assertEq(_evaluate(e).length, 0);
    }

    function test_basket_anAssetWithoutAPriceIsNeverTakenForZero() public {
        IndexBasketEvaluator e = _basket(_terms());
        _approve(e);

        // The index sold A long ago, and A has no fresh price right now. Taken
        // for zero, the starting basket would look half as valuable and the
        // agents twice as good, for as long as the price is missing.
        bankr.setStale(stockA, true);
        (bool measured,) = e.level();
        assertFalse(measured);
        assertEq(_evaluate(e).length, 0);

        bankr.setStale(stockA, false);
        (measured,) = e.level();
        assertTrue(measured);
    }

    function test_basket_startsOnlyFromBalancesItCouldRead() public {
        IndexBasketEvaluator e = _basket(_terms());

        // The vault is locked in the block of the approval.
        bankr.breakPreview(true);
        _approve(e);
        assertEq(e.startedAt(), 0);
        bankr.breakPreview(false);

        // A balance the lens could not read is previewed as the largest number there is.
        address[] memory tokens = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        (tokens[0], amounts[0]) = (stockA, 0.01e18);
        (tokens[1], amounts[1]) = (stockB, type(uint256).max);
        bankr.setBasket(tokens, amounts);
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();
        assertEq(e.basket().length, 0, "nothing half-written");

        // An index that holds nothing has no basket to compare with.
        amounts[1] = 0;
        amounts[0] = 0;
        bankr.setBasket(tokens, amounts);
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();

        amounts[0] = 0.01e18;
        amounts[1] = 0.02e18;
        bankr.setBasket(tokens, amounts);
        e.start();
        assertEq(e.basket().length, 2);
    }

    /*//////////////////////////////////////////////////////////////
                              THE FACTORIES
    //////////////////////////////////////////////////////////////*/

    function test_theEvaluatorFactoryMakesEachKind_withTheLensesOwnPriceModule() public {
        BnkrIndexEvaluatorFactory factory = new BnkrIndexEvaluatorFactory(address(bankr));
        assertEq(address(factory.lens()), address(bankr));
        assertEq(address(factory.priceModule()), address(bankr), "read from the lens, not named beside it");

        bytes memory terms = abi.encode(_terms());
        IndexPriceEvaluator price = IndexPriceEvaluator(
            factory.deploy(BnkrEvaluatorType.INDEX_PRICE, address(kernel), 7, address(kernel), terms)
        );
        assertEq(price.dealId(), 7);
        assertEq(price.hurdle(), 1.1e18);
        assertEq(price.target(), 1.5e18);
        assertEq(price.curve().length, 2);

        IndexBasketEvaluator basket = IndexBasketEvaluator(
            factory.deploy(BnkrEvaluatorType.INDEX_BASKET, address(kernel), 7, address(kernel), terms)
        );
        assertEq(address(basket.priceModule()), address(bankr));

        TimeUnlockEvaluator time = TimeUnlockEvaluator(
            factory.deploy(
                BnkrEvaluatorType.TIME_UNLOCK,
                address(kernel),
                7,
                address(kernel),
                abi.encode(evenUnlock(0, 30 days, 1e18, true))
            )
        );
        assertEq(time.duration(), 30 days);

        vm.expectRevert(
            abi.encodeWithSelector(BnkrIndexEvaluatorFactory.EvaluatorKindNotSupported.selector, bytes4(0xdeadbeef))
        );
        factory.deploy(bytes4(0xdeadbeef), address(kernel), 7, address(kernel), terms);
    }

    function test_theIndexEvaluatorsAreForIndexDealsOfThisModuleOnly() public {
        address core = makeAddr("core-module");
        BnkrIndexModuleFactory module = new BnkrIndexModuleFactory(
            address(1),
            address(2),
            address(3),
            address(7),
            address(4),
            address(new BnkrIndexEvaluatorFactory(address(bankr))),
            core,
            address(5),
            address(6),
            address(8)
        );
        address self = address(module);

        bytes4[2] memory indexKinds = [BnkrDealType.BNKR_INDEX, BnkrDealType.BNKR_INDEX_MANAGER];
        bytes4[2] memory evaluators = [BnkrEvaluatorType.INDEX_PRICE, BnkrEvaluatorType.INDEX_BASKET];
        for (uint256 e = 0; e < 2; e++) {
            for (uint256 d = 0; d < 2; d++) {
                assertTrue(module.dealAcceptsEvaluator(indexKinds[d], evaluators[e], self));
                assertTrue(module.evaluatorAcceptsDeal(evaluators[e], indexKinds[d], self));
                // Not from another module, and not for another module's deal.
                assertFalse(module.dealAcceptsEvaluator(indexKinds[d], evaluators[e], core));
                assertFalse(module.evaluatorAcceptsDeal(evaluators[e], indexKinds[d], core));
            }
            // A token deal manages no index.
            assertFalse(module.dealAcceptsEvaluator(BnkrDealType.BNKR_TOKEN, evaluators[e], self));
            assertFalse(module.evaluatorAcceptsDeal(evaluators[e], BnkrDealType.BNKR_TOKEN, self));
        }

        // What was accepted before still is.
        assertTrue(module.dealAcceptsEvaluator(BnkrDealType.BNKR_TOKEN, BnkrEvaluatorType.TIME_UNLOCK, self));
        assertTrue(module.evaluatorAcceptsDeal(BnkrEvaluatorType.TIME_UNLOCK, BnkrDealType.BNKR_TOKEN, self));
        assertTrue(module.dealAcceptsEvaluator(BnkrDealType.BNKR_INDEX, CoreEvaluatorType.REVENUE_EVALUATOR, core));
        assertFalse(module.dealAcceptsEvaluator(BnkrDealType.BNKR_INDEX, CoreEvaluatorType.REVENUE_EVALUATOR, self));
        assertFalse(module.dealAcceptsEvaluator(bytes4(0xdeadbeef), BnkrEvaluatorType.TIME_UNLOCK, self));
        assertEq(module.supportedEvaluatorKinds().length, 3);
    }

    /*//////////////////////////////////////////////////////////////
                    TOO LITTLE GAS IS NOT A MISSING PRICE
    //////////////////////////////////////////////////////////////*/

    // Whoever sends a transaction chooses its gas. The evaluators catch the
    // failures of the calls they make, and Bankr's lens catches some of its
    // own, so a reading that ran out of gas could pass for a price that is
    // missing: a start left open, or a deal closed without its last reading.

    function _isForWantOfGas(bytes memory reason) internal pure returns (bool) {
        // The evaluator's own refusal, or the whole call out of gas.
        return reason.length == 0 || bytes4(reason) == DACErrorsLib.InsufficientGas.selector;
    }

    function testFuzz_gas_theStartIsTakenOrTheCallFails_neverLeftOpen(uint256 gas, bool byTheKernel) public {
        IndexPriceEvaluator e = _price(_terms());
        kernel.approve();
        bankr.setWork(4_000); // a reading of some 400,000 gas
        gas = bound(gas, 20_000, 1_500_000);

        try this.callStart{gas: gas}(e, byTheKernel) {
            assertEq(e.startedAt(), block.timestamp);
            assertEq(e.startPrice(), 2e18);
        } catch (bytes memory reason) {
            assertTrue(_isForWantOfGas(reason), "refused as if the index had no price");
            assertEq(e.startedAt(), 0);
        }
    }

    function callStart(IndexPerformanceEvaluator e, bool byTheKernel) external {
        if (byTheKernel) {
            vm.prank(manager);
            e.onDealActivated();
        } else {
            e.start();
        }
    }

    function testFuzz_gas_aClosingEvaluationNeverSkipsItsLastReading(uint256 gas, bool basket) public {
        IndexPerformanceConfig memory c = _terms();
        c.closeAfter = 180 days;
        IndexPerformanceEvaluator e =
            basket ? IndexPerformanceEvaluator(_basket(c)) : IndexPerformanceEvaluator(_price(c));
        assertTrue(_approve(e));

        // The deal's last day: the index stands above the target, and nothing was unlocked before.
        vm.warp(t0 + 180 days);
        _market(30_000);
        bankr.setIndexPrice(bankr.indexPrice() * 2);
        bankr.setWork(4_000);
        gas = bound(gas, 20_000, 3_000_000);

        try this.callEvaluate{gas: gas}(e) returns (EvaluationResult[] memory results) {
            assertEq(results.length, 2, "closed without the reading");
            assertEq(results[0].action, 1, "convert");
            assertEq(results[0].percent, 1e18);
            assertEq(results[1].action, 3, "close");
        } catch (bytes memory reason) {
            assertTrue(_isForWantOfGas(reason));
        }
    }

    function callEvaluate(IndexPerformanceEvaluator e) external returns (EvaluationResult[] memory) {
        vm.prank(manager);
        return e.evaluateDeal(1, address(kernel), address(0), manager);
    }

    /*//////////////////////////////////////////////////////////////
                       AN INDEX IN THE MIDDLE OF A TRADE
    //////////////////////////////////////////////////////////////*/

    /// Bankr reports no value for an index that the same transaction has sold
    /// or redeemed inside a Uniswap unlock that is still open. Whoever sends a
    /// transaction can put the index there, so that is never read as "no
    /// price": the transaction reverts.
    function test_unsettled_theStartIsNotLeftOpen() public {
        IndexPriceEvaluator e = _price(_terms());
        kernel.approve();

        index.setPendingSold(1);
        bankr.setComplete(false); // what Bankr's lens says of such an index
        vm.expectRevert(IndexPerformanceEvaluator.IndexUnsettled.selector);
        e.start();
        vm.expectRevert(IndexPerformanceEvaluator.IndexUnsettled.selector);
        vm.prank(manager);
        e.onDealActivated();
        vm.expectRevert(IndexPerformanceEvaluator.IndexUnsettled.selector);
        vm.prank(manager);
        e.evaluateDeal(1, address(kernel), address(0), manager);
        assertEq(e.startedAt(), 0);

        index.setPendingSold(0);
        index.setLocked(true);
        vm.expectRevert(IndexPerformanceEvaluator.IndexUnsettled.selector);
        e.start();

        // Settled, with a price: the start is taken as ever.
        index.setLocked(false);
        bankr.setComplete(true);
        e.start();
        assertEq(e.startPrice(), 2e18);
    }

    function test_unsettled_aDealIsNotClosedWithoutItsLastReading() public {
        IndexPerformanceConfig memory c = _terms();
        c.closeAfter = 180 days;
        IndexPriceEvaluator e = _price(c);
        assertTrue(_approve(e));

        // The last day, the index above its target. Whoever asks for the
        // evaluation has put the index in the middle of a trade: no reading.
        vm.warp(t0 + 180 days);
        bankr.setIndexPrice(4e18);
        index.setPendingSold(1);
        bankr.setComplete(false);
        vm.expectRevert(IndexPerformanceEvaluator.IndexUnsettled.selector);
        vm.prank(manager);
        e.evaluateDeal(1, address(kernel), address(0), manager);

        // An index that really has no price still closes the deal at its end.
        index.setPendingSold(0);
        EvaluationResult[] memory results = _evaluate(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 3, "close");
    }

    /// An evaluator added to a deal that is already running takes its start
    /// when it is made, or is not made at all.
    function test_unsettled_anEvaluatorIsNotAddedWithoutItsStart() public {
        kernel.approve();
        index.setPendingSold(1);
        IndexPerformanceConfig memory c = _terms();
        vm.expectRevert(IndexPerformanceEvaluator.IndexUnsettled.selector);
        new IndexPriceEvaluator(address(kernel), 1, address(kernel), IIndexLens(address(bankr)), c);
    }

    /*//////////////////////////////////////////////////////////////
                      THE BASKET, SHARE FOR SHARE
    //////////////////////////////////////////////////////////////*/

    /// The basket is written down for every share that could be redeemed,
    /// not for one: nothing is lost to rounding, whatever a share is worth.
    function test_basket_isWrittenDownForEveryShareThatCouldBeRedeemed() public {
        // 1,000 shares out beside the burned one, 100 of them still streaming to the holders.
        index.setSupply(1_001e18, 100e18);
        address[] memory tokens = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        (tokens[0], amounts[0]) = (stockA, 0.01e18 * 900);
        (tokens[1], amounts[1]) = (stockB, 0.02e18 * 900);
        bankr.setBasket(tokens, amounts);

        IndexBasketEvaluator e = _basket(_terms());
        assertTrue(_approve(e));
        assertEq(e.basketShares(), 900e18);
        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertEq(level, 1e18, "where it started");

        // The index beats its starting basket by a fifth.
        bankr.setIndexPrice(2.4e18);
        (, level) = e.level();
        assertEq(level, 1.2e18);
    }

    /// With less than one share out beside the burned one, the basket of a
    /// whole share could not be read. The start is taken all the same.
    function test_basket_startsWithLessThanAShareOut() public {
        index.setSupply(1.75e18, 0);
        address[] memory tokens = new address[](2);
        uint256[] memory amounts = new uint256[](2);
        (tokens[0], amounts[0]) = (stockA, 0.0075e18);
        (tokens[1], amounts[1]) = (stockB, 0.015e18);
        bankr.setBasket(tokens, amounts);

        IndexBasketEvaluator e = _basket(_terms());
        assertTrue(_approve(e));
        assertEq(e.basketShares(), 0.75e18);
        (bool measured, uint256 level) = e.level();
        assertTrue(measured);
        assertEq(level, 1e18);
    }

    /// Nobody holds a share that could be redeemed: there is no basket yet.
    function test_basket_noStartWhileNothingCouldBeRedeemed() public {
        index.setSupply(1e18, 0);
        IndexBasketEvaluator e = _basket(_terms());
        assertFalse(_approve(e));
        index.setSupply(1.2e18, 0.2e18);
        vm.expectRevert(IndexPerformanceEvaluator.CannotStartNow.selector);
        e.start();
    }

    function test_gas_aPriceThatIsMissing_isStillOnlyMissing() public {
        IndexPerformanceConfig memory c = _terms();
        c.closeAfter = 180 days;
        IndexPriceEvaluator e = _price(c);
        assertTrue(_approve(e));
        bankr.setWork(4_000);

        // With gas to spare, a price that is not there closes the deal at its end as before.
        vm.warp(t0 + 180 days);
        bankr.setComplete(false);
        EvaluationResult[] memory results = this.callEvaluate{gas: 3_000_000}(e);
        assertEq(results.length, 1);
        assertEq(results[0].action, 3, "close");
    }
}
