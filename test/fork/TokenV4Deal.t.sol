// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TokenV4Fixture} from "./TokenV4Fixture.sol";
import {InsideUnlock} from "./BaseFork.sol";
import {PoolKey} from "../../src/bankr/IBankr.sol";
import {Merkle} from "../base/Merkle.sol";
import {IBankrFeeLedger, IBankrVestingEscrow} from "../../src/bankr/IBankrLaunch.sol";
import {
    TokenV4DealConfig,
    BnkrDealType,
    BnkrEvaluatorType,
    BnkrDealMessage,
    BnkrProposalType
} from "../../src/BnkrIndexTypes.sol";
import {BnkrFeeProxy} from "../../src/token/BnkrFeeProxy.sol";
import {BnkrTokenDealBase} from "../../src/deals/BnkrTokenDealBase.sol";
import {BnkrTokenV4Deal} from "../../src/deals/BnkrTokenV4Deal.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";
import {BankrLaunchV4, LaunchParams} from "../../script/common/BankrLaunchV4.sol";
import {evenUnlock} from "../../script/common/TimeUnlock.sol";

/// @notice The token deal for tokens Bankr launches through its own contracts
///         (Launch v4), against those contracts on a fork of Base. A creator
///         launches a token to a fee proxy; the DAC takes the proxy over and
///         governs what it earns: WETH fees, and the vested allocation.
contract TokenV4DealTest is TokenV4Fixture {
    BnkrFeeProxy proxy;
    address token;
    address treasury;

    DealHandle h;
    BnkrTokenV4Deal deal_;
    IndexHolderRewards rewards;

    function setUp() public {
        setUpV4();
        treasury = dac.getAssetController();
        proxy = createProxy(creator);
        token = launchFor(address(proxy), "COMV");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _createDeal(TokenV4DealConfig memory c) internal {
        h = createDeal(tokenDealParams(c));
        deal_ = BnkrTokenV4Deal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
    }

    function _allow() internal {
        vm.prank(creator);
        proxy.allow(address(dac));
    }

    function _activeDeal() internal {
        _createDeal(proxyLaunchConfig(token, address(proxy)));
        _allow();
        voteAndExecuteDacProposal(h.approvalProposalId);
    }

    function _expectCreateRevert(TokenV4DealConfig memory c, bytes4 err) internal {
        DealParams memory p = tokenDealParams(c);
        vm.expectRevert(err);
        vm.prank(agent);
        dealManager.createDealProposal(p);
    }

    function _expectActivationRevert(bytes4 err) internal {
        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(err);
        dac.executeDACProposal(h.approvalProposalId);
    }

    /// Several small round trips: the token's 2% wallet cap holds for its first day.
    function _trade() internal returns (uint256 wethIn) {
        for (uint256 i = 0; i < 5; i++) {
            tradeBothWays(token, 0.02 ether);
            wethIn += 0.02 ether;
        }
    }

    /*//////////////////////////////////////////////////////////////
                                THE PROXY
    //////////////////////////////////////////////////////////////*/

    function test_proxy_isALaunchRecipientBankrTakes_andCollectsForItselfOnly() public {
        // Bankr takes a contract as fee recipient only once it has restricted its claims.
        assertTrue(LEDGER.claimRestricted(address(proxy)));
        assertEq(address(proxy.LEDGER()), address(LEDGER));
        (uint8 kind,,) = proxy.launchOf(token);
        assertEq(kind, proxy.LAUNCH_BANKR());

        // The fee recipients' whole take: what the launch leaves after holders (11.67%) and auto-LP (30%).
        assertEq(proxy.feeShareOf(token), 0.5833e18);
        (uint256 total, uint256 released, uint256 available) = proxy.vestingOf(token, address(proxy));
        assertEq(total, BankrLaunchV4.VESTED);
        assertEq(released + available, 0);

        // Fees come in WETH: the quote. The token is no fee leg.
        uint256 wethIn = _trade();
        uint256 owed = _claimable();
        // Of a 1% fee each way, after Bankr's tenth and the holders' and auto-LP's parts.
        assertGt(owed, wethIn * 10_000 / 1e6 * 5833 / 10_000 * 50 / 100);
        proxy.collect(token);
        assertEq(bal(WETH, creator), owed);
        assertEq(bal(token, creator), 0);

        // Nobody else can have the ledger pay the proxy's fees anywhere.
        _trade();
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = creatorBucket(token);
        address[] memory accounts = new address[](1);
        accounts[0] = address(proxy);
        vm.prank(stranger);
        (bool ok,) = address(LEDGER).call(abi.encodeWithSignature("settle(bytes32[],address[])", ids, accounts));
        assertTrue(ok);
        assertEq(LEDGER.balances(address(proxy), WETH), 0, "a settle skips an account that restricted its claims");
    }

    /// The proxy also asks the quote whether it is a vested token. WETH's
    /// fallback deposits, so a static call to it fails by spending all the gas
    /// it is given: a collect must not hand it the transaction's.
    function test_proxy_aWethQuoteCostsACollectNoMoreThanItShould() public {
        _trade();
        uint256 before = gasleft();
        proxy.collect(token);
        assertLt(before - gasleft(), 500_000);
    }

    function test_proxy_releasesTheVestingAfterTheCliff_andCountsIt() public {
        vm.warp(block.timestamp + BankrLaunchV4.CLIFF + 30 days);
        (,, uint256 available) = proxy.vestingOf(token, address(proxy));
        assertApproxEqRel(available, BankrLaunchV4.VESTED * 60 / 365, 0.01e18);

        (,,, uint256 vested) = proxy.collect(token);
        assertEq(vested, available);
        assertEq(bal(token, creator), available);
        assertEq(proxy.vestedForwarded(token), available);
    }

    /*//////////////////////////////////////////////////////////////
                              FULL LIFECYCLE
    //////////////////////////////////////////////////////////////*/

    function test_lifecycle_attachFeesVestingRewards() public {
        _createDeal(proxyLaunchConfig(token, address(proxy)));
        assertEq(deal_.quote(), WETH);
        assertEq(deal_.token(), token);
        assertEq(rewards.index(), token);
        _expectActivationRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);

        _allow();
        dac.executeDACProposal(h.approvalProposalId);
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));
        assertEq(proxy.owner(), address(deal_));

        // Fees: a fifth to the token's holders, the rest to the treasury, in WETH.
        _trade();
        uint256 owed = proxy.feeShareOf(token) > 0 ? _claimable() : 0;
        assertGt(owed, 0);
        deal_.claim();
        uint256 toHolders = owed * 2_000 / 10_000;
        assertEq(rewards.budget(WETH), toHolders);
        assertEq(IERC20(WETH).balanceOf(treasury), owed - toHolders);
        assertEq(IDealCell(h.dealCell).getReturnedCapital(WETH), owed - toHolders);

        // The vested allocation reaches the treasury whole, after the cliff.
        vm.warp(block.timestamp + BankrLaunchV4.CLIFF + 30 days);
        deal_.claim();
        assertApproxEqRel(bal(token, treasury), BankrLaunchV4.VESTED * 60 / 365, 0.01e18);
        assertEq(rewards.budget(token), 0, "vested tokens are not fees");
    }

    function _claimable() internal view returns (uint256 weth) {
        (uint256 a, uint256 b) = LEDGER.claimable(creatorBucket(token), address(proxy));
        weth = WETH < token ? a : b;
    }

    /*//////////////////////////////////////////////////////////////
                              WHAT IT TAKES
    //////////////////////////////////////////////////////////////*/

    function test_create_refusesATokenBankrDidNotLaunch() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.token = WETH;
        _expectCreateRevert(c, BnkrTokenDealBase.PairMismatch.selector);
    }

    function test_create_takesTheQuoteTheTermsName_orAny() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.quote = address(USDC);
        _expectCreateRevert(c, BnkrTokenDealBase.PairMismatch.selector);

        // Zero takes whatever the pool is quoted in: a Bankr index, once Bankr lists one, as much as WETH.
        c.quote = address(0);
        _createDeal(c);
        assertEq(deal_.quote(), WETH);
    }

    function test_create_refusesAProxyNotOfThisModule() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.proxy = stranger;
        _expectCreateRevert(c, BnkrTokenDealBase.NotAFeeProxy.selector);
    }

    /// A launch that allows a community takeover lets Bankr's takeover authority
    /// move the creators' fees to somebody else. A deal on it would promise the
    /// DAC an income a third party can take away: refused when made, and when approved.
    function test_takeover_aTokenWhoseFeesCanBeTakenOverIsRefused() public {
        bytes memory eligible = abi.encodeCall(IBankrFeeLedger.ctoEligible, (creatorBucket(token)));
        vm.mockCall(address(LEDGER), eligible, abi.encode(true));
        _expectCreateRevert(proxyLaunchConfig(token, address(proxy)), BnkrTokenDealBase.TakeoverAllowed.selector);

        // Made while it was not, approved after it became so.
        vm.clearMockedCalls();
        _createDeal(proxyLaunchConfig(token, address(proxy)));
        _allow();
        vm.mockCall(address(LEDGER), eligible, abi.encode(true));
        _expectActivationRevert(BnkrTokenDealBase.TakeoverAllowed.selector);
    }

    function test_activate_requiresTheFeeShare() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.feeShare = 0.6e18;
        _createDeal(c);
        _allow();
        _expectActivationRevert(BnkrTokenDealBase.FeeShareMissing.selector);
    }

    function test_create_requiresTheVesting() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.vestingLocked = BankrLaunchV4.VESTED + 1;
        _expectCreateRevert(c, BnkrTokenDealBase.VestingMissing.selector);
    }

    function test_create_countsWhatHasNotVested_notWhatIsUnreleased() public {
        // Two months after the cliff opened, a sixth of the vest has vested.
        vm.warp(block.timestamp + BankrLaunchV4.CLIFF + 30 days);
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        _expectCreateRevert(c, BnkrTokenDealBase.VestingMissing.selector);

        // Terms for what is left pass, whether or not somebody had the vested part released.
        (uint256 total,, uint256 available) = proxy.vestingOf(token, address(proxy));
        c.vestingLocked = total - available;
        proxy.collect(token);
        _createDeal(c);
        assertEq(deal_.vestingLocked(), total - available);
    }

    /*//////////////////////////////////////////////////////////////
                  A TOKEN LAUNCHED TO THE CREATOR'S ACCOUNT
    //////////////////////////////////////////////////////////////*/

    /// The fee rights move to the proxy on the ledger, for good. The vesting
    /// stays with the account: Bankr's escrow lets only the account release
    /// it, and the proxy passes on what it released, by its allowance.
    function test_ownAccount_feesMoveForGood_vestingComesOnceReleased() public {
        address own = launchFor(creator, "OWNV");
        bytes32 bucket = creatorBucket(own);
        vm.prank(creator);
        LEDGER.updateBeneficiary(bucket, address(proxy));
        assertEq(LEDGER.getShares(bucket, address(proxy)), 0.5833e18);

        TokenV4DealConfig memory c = proxyLaunchConfig(own, address(proxy));
        c.feeShare = 0.5833e18;
        c.vestingRecipient = creator;
        _createDeal(c);
        _allow();
        // The allowance has to cover everything still locked.
        _expectActivationRevert(BnkrTokenDealBase.VestingNotCovered.selector);
        vm.prank(creator);
        IERC20(own).approve(address(proxy), BankrLaunchV4.VESTED);
        dac.executeDACProposal(h.approvalProposalId);

        // After the cliff nothing comes until the account releases its vest itself.
        vm.warp(block.timestamp + BankrLaunchV4.CLIFF + 30 days);
        deal_.claim();
        assertEq(bal(own, treasury), 0);

        IBankrVestingEscrow escrow = escrowOf(own);
        uint256 available = escrow.computeAvailableVestedAmount(creator);
        vm.prank(creator);
        escrow.release(available);
        deal_.claim();
        assertEq(bal(own, treasury), available);
        assertEq(IERC20(own).allowance(creator, address(proxy)), BankrLaunchV4.VESTED - available);
    }

    /*//////////////////////////////////////////////////////////////
                          HANDING THE PROXY BACK
    //////////////////////////////////////////////////////////////*/

    function test_locked_theProxyGoesBackToItsCreatorWhenTheDealEnds() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.governance = lockedGovernance();
        DealParams memory p = tokenDealParams(c);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        h = createDeal(p);
        deal_ = BnkrTokenV4Deal(h.dealAddr);
        stakeToDeal(agent, h.dealCell, 10_000);
        _allow();
        voteAndExecuteDacProposal(h.approvalProposalId);

        _trade();
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        dealManager.evaluateDeal{gas: 7_000_000}(h.dealId, 0);
        assertTrue(IDealCell(h.dealCell).isClosed());

        uint256 treasuryBefore = IERC20(WETH).balanceOf(treasury);
        deal_.reclaim();
        assertGt(IERC20(WETH).balanceOf(treasury), treasuryBefore, "what it earned to the last is the DAC's");
        assertEq(proxy.owner(), creator);
        assertFalse(proxy.attached());
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ENDED));
    }

    /// Bankr's ledger pays nothing out from inside an open Uniswap unlock. A
    /// `reclaim` sent from there does not go on without the fees: they would
    /// be the creator's, who gets the proxy back.
    function test_reclaim_fromInsideAnUnlock_passesNoFeesOver() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.governance = lockedGovernance();
        DealParams memory p = tokenDealParams(c);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        h = createDeal(p);
        deal_ = BnkrTokenV4Deal(h.dealAddr);
        stakeToDeal(agent, h.dealCell, 10_000);
        _allow();
        voteAndExecuteDacProposal(h.approvalProposalId);

        _trade();
        uint256 owed = _claimable();
        assertGt(owed, 0);
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        dealManager.evaluateDeal{gas: 7_000_000}(h.dealId, 0);

        InsideUnlock x = new InsideUnlock(POOL_MANAGER);
        vm.expectRevert();
        x.run(address(0), address(deal_), abi.encodeCall(deal_.reclaim, ()));
        assertEq(proxy.owner(), address(deal_), "the proxy has not moved");

        uint256 treasuryBefore = IERC20(WETH).balanceOf(treasury);
        deal_.reclaim();
        assertEq(proxy.owner(), creator);
        assertEq(IERC20(WETH).balanceOf(treasury) - treasuryBefore, owed - owed * 2_000 / 10_000);
        assertEq(_claimable(), 0, "nothing is left at the ledger for the creator");
    }

    function test_message_dacHandsTheProxyOn() public {
        _activeDeal();
        sendDacMessage(h.dealId, BnkrDealMessage.TRANSFER_PROXY, abi.encode(stranger));
        assertEq(proxy.owner(), stranger);
        vm.expectRevert(BnkrTokenDealBase.ProxyNotOwned.selector);
        deal_.claim();
    }
}

/// A plain token whose issuer can stop every transfer, or refuse one holder,
/// as the issuer of a stock token or of a stablecoin can.
contract StoppableToken is ERC20 {
    bool public stopped;
    mapping(address => bool) public refused;

    constructor() ERC20("Stoppable Quote", "STOP") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function stop(bool on) external {
        stopped = on;
    }

    function refuse(address holder, bool on) external {
        refused[holder] = on;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!stopped && !refused[from] && !refused[to], "cannot move");
        super._update(from, to, value);
    }
}

/// @notice A Launch v4 token quoted in a token Bankr has not listed. Every
///         registered launchpad allows that, so the quote can be any token at
///         all: one of its launcher's own making, or one whose issuer can
///         stop it. The fees come in the quote; the vested tokens do not, and
///         must not be held by it.
contract TokenV4OddQuoteTest is TokenV4Fixture {
    StoppableToken quote_;
    BnkrFeeProxy proxy;
    address token;
    address treasury;
    DealHandle h;
    BnkrTokenV4Deal deal_;

    function setUp() public {
        setUpV4();
        treasury = dac.getAssetController();
        quote_ = new StoppableToken();
        quote_.mint(address(trader), 1_000_000e18);
        trader.approveRouter(address(quote_), PERMIT2, address(ROUTER));

        proxy = createProxy(creator);
        LaunchParams memory p = BankrLaunchV4.params("Odd Quote", "ODDQ", pad, address(proxy), keccak256("ODDQ"));
        p.quote = address(quote_);
        // Auto-LP compounds at amounts only a listed quote has; a launch against any other goes without.
        p.econ.autoLpBps = 0;
        token = launch(p);
    }

    /// @dev A deal with locked roles that ends after forty days, for whatever the pool is quoted in.
    function _lockedDeal() internal {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.quote = address(0);
        c.governance = lockedGovernance();
        DealParams memory p = tokenDealParams(c);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 40 days, 1e18, true));
        h = createDeal(p);
        deal_ = BnkrTokenV4Deal(h.dealAddr);
        stakeToDeal(agent, h.dealCell, 10_000);
        vm.prank(creator);
        proxy.allow(address(dac));
        voteAndExecuteDacProposal(h.approvalProposalId);
    }

    function _trade() internal {
        PoolKey memory key = poolKey(token);
        for (uint256 i = 0; i < 5; i++) {
            uint256 before = bal(token, address(trader));
            trader.swap(ROUTER, key, address(quote_), 0.02e18, 0);
            trader.swap(ROUTER, key, token, uint128((bal(token, address(trader)) - before) / 2), 0);
        }
    }

    function _end() internal {
        vm.prank(agent);
        dealManager.evaluateDeal{gas: 7_000_000}(h.dealId, 0);
        assertTrue(IDealCell(h.dealCell).isClosed());
    }

    function test_aDealTakesAQuoteNobodyListed_whenItsTermsTakeAny() public {
        _lockedDeal();
        assertEq(deal_.quote(), address(quote_));
        _trade();
        deal_.claim();
        assertGt(bal(address(quote_), treasury), 0, "its fees reach the treasury");
        assertGt(bal(address(quote_), address(deal_.rewards())), 0, "and the holders");

        // Terms that name another quote are refused when the deal is proposed.
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        DealParams memory p = tokenDealParams(c); // names WETH
        vm.expectRevert(BnkrTokenDealBase.PairMismatch.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);
    }

    /// The issuer stops every transfer of the quote: its fees stay at Bankr's
    /// ledger, owed to the proxy. The claim of everything fails; the token's
    /// own claim passes the vested tokens on.
    function test_aQuoteThatIsStopped_doesNotHoldTheVestedTokens() public {
        _lockedDeal();
        _trade();
        vm.warp(block.timestamp + 41 days);
        quote_.stop(true);

        vm.expectRevert();
        deal_.claim();
        vm.expectRevert();
        deal_.claimFees();
        deal_.claimToken();
        assertGt(bal(token, treasury), 0, "the vested tokens reached the treasury");

        quote_.stop(false);
        deal_.claimFees();
        assertGt(bal(address(quote_), treasury), 0, "and the fees, once the quote moves again");
    }

    /// The issuer refuses one holder, here the DAC's treasury. The deal ends,
    /// and its last claim can never be made: `reclaim` does not go on without
    /// it, and the DAC releases the proxy by message.
    function test_aQuoteTheTreasuryCannotReceive_theDacReleasesTheEndedDealsProxy() public {
        _lockedDeal();
        _trade();
        vm.warp(block.timestamp + 41 days);
        quote_.refuse(treasury, true);

        deal_.claimToken();
        uint256 vested = bal(token, treasury);
        assertGt(vested, 0, "the vested tokens are not held");

        _end();
        vm.expectRevert();
        deal_.reclaim();
        assertEq(proxy.owner(), address(deal_));

        sendDacMessage(h.dealId, BnkrDealMessage.RELEASE_PROXY, "");
        assertEq(proxy.owner(), creator);
        assertFalse(proxy.attached());
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ENDED));
    }
}

/// @notice A Launch v4 token quoted in a stock token (AAPLc, a B20 precompile),
///         which Bankr lists as a quote since December 2026: after the block
///         the other suites are pinned to, so this one forks a later one.
contract TokenV4StockQuoteTest is TokenV4Fixture {
    /// 2026-12-04, 19:13 UTC: the US session is open.
    uint256 constant STOCK_QUOTE_BLOCK = 66_106_000;

    BnkrFeeProxy proxy;
    address token;
    address treasury;
    DealHandle h;
    BnkrTokenV4Deal deal_;
    IndexHolderRewards rewards;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("base"), STOCK_QUOTE_BLOCK);
        fundUsdc(founder, FOUNDER_COMMITMENT);
        deployDac(address(USDC), PERMIT2);
        BnkrModule memory m = deployBnkrModule(address(coreModule));
        module = m.module;
        proposalFactory = m.proposalFactory;
        approveModule(address(module));
        onboardAgent(agent, 100_000);

        vm.deal(launcher, 1 ether);
        vm.prank(launcher);
        pad = BankrLaunchV4.registerOpenPad();
        trader = newTrader(0);
        // Twenty AAPLc out of the PoolManager's holdings.
        vm.prank(POOL_MANAGER);
        IERC20(AAPL).transfer(address(trader), 20e8);
        trader.approveRouter(AAPL, PERMIT2, address(ROUTER));

        treasury = dac.getAssetController();
        proxy = createProxy(creator);
        LaunchParams memory p = BankrLaunchV4.params("Stock Quoted", "STQ", pad, address(proxy), keccak256("STQ"));
        p.quote = AAPL;
        p.expectedStartTick = -400_000; // inside Bankr's window for AAPLc at this block
        token = launch(p);
    }

    function test_feesInAStockToken_areSplitAndClaimedLikeAnyOther() public {
        TokenV4DealConfig memory c = proxyLaunchConfig(token, address(proxy));
        c.quote = AAPL;
        h = createDeal(tokenDealParams(c));
        deal_ = BnkrTokenV4Deal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
        vm.prank(creator);
        proxy.allow(address(dac));
        voteAndExecuteDacProposal(h.approvalProposalId);
        assertEq(deal_.quote(), AAPL);

        PoolKey memory key = poolKey(token);
        for (uint256 i = 0; i < 5; i++) {
            uint256 before = bal(token, address(trader));
            trader.swap(ROUTER, key, AAPL, 0.05e8, 0);
            trader.swap(ROUTER, key, token, uint128((bal(token, address(trader)) - before) / 2), 0);
        }

        uint256 treasuryBefore = bal(AAPL, treasury);
        deal_.claim();
        uint256 toHolders = bal(AAPL, address(rewards));
        uint256 toTreasury = bal(AAPL, treasury) - treasuryBefore;
        assertGt(toHolders, 0);
        assertApproxEqAbs(toHolders * 4, toTreasury, 4, "a fifth to the holders, the rest to the treasury");
        assertEq(bal(AAPL, address(deal_)) + bal(AAPL, address(proxy)), 0, "nothing stays on the way");

        // A holder is paid the stock token by Merkle claim.
        address holder = makeAddr("holder");
        address[] memory tokens = new address[](1);
        tokens[0] = AAPL;
        uint256[] memory totals = new uint256[](1);
        totals[0] = toHolders;
        vm.roll(block.number + 10);
        passAgentProposal(
            address(deal_),
            ProposalParams({
                typ: BnkrProposalType.PUBLISH_EPOCH,
                target: address(0),
                i: 0,
                data: abi.encode(
                    Merkle.leaf(holder, AAPL, toHolders),
                    rewards.nextFromBlock(),
                    uint64(block.number - 1),
                    tokens,
                    totals,
                    ""
                )
            })
        );
        skip(1 days + 1);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim({
            epochId: 1, account: holder, token: AAPL, amount: toHolders, proof: new bytes32[](0)
        });
        rewards.claim(claims);
        assertEq(bal(AAPL, holder), toHolders);
    }
}
