// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {TokenV4Fixture} from "./TokenV4Fixture.sol";
import {IBankrFeeLedger, IBankrVestingEscrow} from "../../src/bankr/IBankrLaunch.sol";
import {TokenV4DealConfig, BnkrDealType, BnkrEvaluatorType, BnkrDealMessage} from "../../src/BnkrIndexTypes.sol";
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

    function test_message_dacHandsTheProxyOn() public {
        _activeDeal();
        sendDacMessage(h.dealId, BnkrDealMessage.TRANSFER_PROXY, abi.encode(stranger));
        assertEq(proxy.owner(), stranger);
        vm.expectRevert(BnkrTokenDealBase.ProxyNotOwned.selector);
        deal_.claim();
    }
}

