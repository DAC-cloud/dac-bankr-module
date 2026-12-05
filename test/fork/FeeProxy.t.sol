// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TokenFixture} from "./TokenFixture.sol";
import {AttachConfig, BnkrDealType} from "../../src/BnkrIndexTypes.sol";
import {BnkrFeeProxy} from "../../src/token/BnkrFeeProxy.sol";
import {IDopplerFees} from "../../src/bankr/IDoppler.sol";
import {PoolKey} from "../../src/bankr/IBankr.sol";
import {BnkrIndexModuleFactory} from "../../src/BnkrIndexModuleFactory.sol";
import {IDopplerToken, BankrLaunch} from "../../script/common/BankrLaunch.sol";

/// @notice The fee proxy on its own, against live Doppler contracts: what it
///         earns, who it pays, and who may take it over.
contract FeeProxyTest is TokenFixture {
    BnkrFeeProxy proxy;

    function setUp() public {
        setUpModule();
        setUpTrader();
        proxy = createProxy(creator);
    }

    /// @dev A real deal of this module, listed in the DAC and not approved yet.
    function _pendingDeal() internal returns (DealHandle memory) {
        AttachConfig memory c = AttachConfig({
            vault: BBULL,
            currentRebalancer: BBULL_OWNER,
            requireFeeRecipient: false,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 0,
            expectedComponents: new address[](0),
            rewards: defaultRewards(),
            governance: defaultGovernance()
        });
        return createDeal(dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0));
    }

    /*//////////////////////////////////////////////////////////////
                                 CREATION
    //////////////////////////////////////////////////////////////*/

    function test_Create_ModuleRecordsTheProxyAndTheCallerOwnsIt() public view {
        assertTrue(module.isFeeProxy(address(proxy)));
        assertFalse(module.isFeeProxy(creator));
        assertEq(proxy.owner(), creator);
        assertEq(proxy.MODULE(), address(module));
        assertEq(address(proxy.FEES()), address(FEES));
        assertFalse(proxy.attached());
    }

    /*//////////////////////////////////////////////////////////////
                  NEW TOKEN: THE PROXY IS THE LAUNCH RECIPIENT
    //////////////////////////////////////////////////////////////*/

    function test_Launch_ProxyHoldsTheFeeShareAndTheVesting() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");

        assertEq(FEES.getShares(poolId(address(token)), address(proxy)), CREATOR_SHARE);
        (uint256 vested, uint256 released) = token.vestingOf(address(proxy), 0);
        assertEq(vested, BankrLaunch.VESTED);
        assertEq(released, 0);
    }

    function test_Collect_PaysTheOwnerFeesInBothCurrencies() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");
        uint256 indexIn = buyIndex(300e6);
        skip(10 minutes);
        uint256 tokenSold = tradeBothWays(address(token), indexIn);

        // Anyone can trigger it; the owner is paid and the proxy keeps nothing.
        vm.prank(stranger);
        (address quote, uint256 quoteFees, uint256 tokenFees, uint256 vested) = proxy.collect(address(token));

        assertEq(quote, BBULL);
        assertEq(vested, 0);
        assertEq(bal(BBULL, creator), quoteFees);
        assertEq(token.balanceOf(creator), tokenFees);
        assertApproxEqRel(quoteFees, indexIn * 665 / 100_000, 0.1e18);
        assertApproxEqRel(tokenFees, tokenSold * 665 / 100_000, 0.1e18);
        assertEq(bal(BBULL, address(proxy)), 0);
        assertEq(token.balanceOf(address(proxy)), 0);
        assertEq(bal(BBULL, stranger), 0);
    }

    function test_Collect_ReleasesTheVestedTokensAfterTheCliff() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");

        vm.warp(token.vestingStart() + 30 days - 1);
        (,,, uint256 early) = proxy.collect(address(token));
        assertEq(early, 0);

        vm.warp(token.vestingStart() + 30 days);
        (,, uint256 tokenFees, uint256 vested) = proxy.collect(address(token));
        assertEq(vested, BankrLaunch.VESTED * 30 / 365);
        assertEq(tokenFees, 0);
        assertEq(token.balanceOf(creator), vested);

        vm.warp(token.vestingStart() + 365 days);
        proxy.collect(address(token));
        assertEq(token.balanceOf(creator), BankrLaunch.VESTED);
    }

    function test_Collect_CountsTokensSentToTheProxyAsFees() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");
        uint256 indexIn = buyIndex(300e6);
        skip(10 minutes);
        tradeBothWays(address(token), indexIn);
        uint256 gift = token.balanceOf(address(trader)) / 2;
        vm.prank(address(trader));
        IERC20(address(token)).transfer(address(proxy), gift);

        vm.warp(token.vestingStart() + 30 days);
        (,, uint256 tokenFees, uint256 vested) = proxy.collect(address(token));

        assertEq(vested, BankrLaunch.VESTED * 30 / 365);
        assertGt(tokenFees, gift);
        assertEq(token.balanceOf(creator), tokenFees + vested);
    }

    function test_Collect_VestedStaysVestedWhoeverReleasesIt() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");
        vm.warp(token.vestingStart() + 30 days);

        // Anybody can make the token release to the proxy ahead of the claim.
        vm.prank(stranger);
        token.releaseFor(address(proxy), 0);
        assertEq(token.balanceOf(address(proxy)), BankrLaunch.VESTED * 30 / 365);

        (,, uint256 tokenFees, uint256 vested) = proxy.collect(address(token));
        assertEq(vested, BankrLaunch.VESTED * 30 / 365);
        assertEq(tokenFees, 0);
        assertEq(proxy.vestedForwarded(address(token)), vested);
    }

    function test_Collect_ATokenQuotedInAnotherCannotUpsetItsVestingCount() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");
        // Launches are open to all, and a pool can be quoted in any token: here
        // a stranger's token is quoted in the one the proxy earns from.
        vm.prank(stranger);
        (address junk,,,,) =
            BankrLaunch.AIRLOCK.create(BankrLaunch.params("Junk", "JUNK", address(token), stranger, keccak256("junk")));

        vm.warp(token.vestingStart() + 30 days);
        uint256 vested = BankrLaunch.VESTED * 30 / 365;

        // Vested tokens are released to the proxy, then leave it as the "quote"
        // of the stranger's pool. The owner is paid either way...
        vm.startPrank(stranger);
        token.releaseFor(address(proxy), 0);
        proxy.collect(junk);
        vm.stopPrank();
        assertEq(token.balanceOf(creator), vested);
        assertEq(proxy.vestedForwarded(address(token)), vested);

        // ...and the token's own collection keeps working and counts nothing twice.
        (,, uint256 tokenFees, uint256 again) = proxy.collect(address(token));
        assertEq(again, 0);
        assertEq(tokenFees, 0);

        vm.warp(token.vestingStart() + 60 days);
        (,,, uint256 next) = proxy.collect(address(token));
        assertEq(next, BankrLaunch.VESTED * 60 / 365 - vested);
    }

    /// Doppler pays a pool that has left the locked state nothing more, for
    /// good. Nothing is asked of it then, and what has vested gets through.
    function test_Collect_APoolThatLeftTheLockedState_PassesTheVestedTokensOn() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");
        vm.warp(token.vestingStart() + 30 days);

        (address numeraire, uint256 onCurve, address hook, bytes memory data,, PoolKey memory key, int24 farTick) =
            FEES.getState(address(token));
        vm.mockCall(
            address(FEES),
            abi.encodeCall(IDopplerFees.getState, (address(token))),
            abi.encode(numeraire, onCurve, hook, data, uint8(3), key, farTick) // 3: exited
        );
        // Asked all the same, Doppler would refuse.
        vm.mockCallRevert(address(FEES), abi.encodeWithSelector(IDopplerFees.collectFees.selector), "");

        vm.expectEmit(address(proxy));
        emit BnkrFeeProxy.FeesNotCollected(address(token));
        (, uint256 quoteFees, uint256 tokenFees, uint256 vested) = proxy.collect(address(token));

        assertEq(quoteFees, 0);
        assertEq(tokenFees, 0);
        assertEq(vested, BankrLaunch.VESTED * 30 / 365);
        assertEq(token.balanceOf(creator), vested);
    }

    /// Any other failure to collect is a failure of the whole call: fees that
    /// were passed over in silence would be whoever owns the proxy next's.
    /// The token has a way of its own, which asks nothing of the fees.
    function test_Collect_AFailedCollectionIsNotPassedOver_TheTokenHasItsOwnWay() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");
        tradeBothWays(address(token), buyIndex(300e6));
        vm.warp(token.vestingStart() + 30 days);

        vm.mockCallRevert(address(FEES), abi.encodeWithSelector(IDopplerFees.collectFees.selector), "");
        vm.expectRevert();
        proxy.collect(address(token));
        vm.expectRevert();
        proxy.collectFees(address(token));

        (uint256 tokenFees, uint256 vested) = proxy.collectToken(address(token));
        assertEq(tokenFees, 0, "the fees are still at Doppler");
        assertEq(vested, BankrLaunch.VESTED * 30 / 365);
        assertEq(token.balanceOf(creator), vested);

        // Doppler pays again: the fees come, in both currencies, and nothing of the vesting twice.
        vm.clearMockedCalls();
        (address quote, uint256 quoteFees) = proxy.collectFees(address(token));
        assertEq(quote, BBULL);
        assertGt(quoteFees, 0);
        assertEq(IERC20(BBULL).balanceOf(creator), quoteFees);
        (tokenFees, vested) = proxy.collectToken(address(token));
        assertGt(tokenFees, 0, "the token's side of the fees waited in the proxy");
        assertEq(vested, 0);
    }

    function test_Collect_RefusesATokenDopplerDoesNotKnow() public {
        vm.expectRevert(BnkrFeeProxy.UnknownToken.selector);
        proxy.collect(address(USDC));
    }

    /*//////////////////////////////////////////////////////////////
                               TAKING IT OVER
    //////////////////////////////////////////////////////////////*/

    function test_Attach_OnlyADealOfTheAllowedDacFromThisModule() public {
        DealHandle memory h = _pendingDeal();

        // Nobody attaches before the owner names a DAC.
        vm.expectRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        vm.prank(h.dealAddr);
        proxy.attach(h.dealId);

        vm.prank(creator);
        proxy.allow(address(dac));
        assertEq(proxy.allowedDac(), address(dac));

        // Quoting a real deal id is not enough: the caller must be that deal.
        vm.expectRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        vm.prank(stranger);
        proxy.attach(h.dealId);

        // A deal id the DAC does not have.
        vm.expectRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        vm.prank(h.dealAddr);
        proxy.attach(h.dealId + 1);

        vm.prank(h.dealAddr);
        proxy.attach(h.dealId);
        assertEq(proxy.owner(), h.dealAddr);
        assertEq(proxy.previousOwner(), creator);
        assertTrue(proxy.attached());
    }

    function test_Attach_RefusesADealOfAnotherModule() public {
        // The same code deployed by a second module factory trusts only that factory's deals.
        BnkrIndexModuleFactory otherModule = new BnkrIndexModuleFactory(
            module.indexDealImpl(),
            module.managerDealImpl(),
            module.tokenDealImpl(),
            module.tokenV4DealImpl(),
            address(proposalFactory),
            address(module.evaluatorFactory()),
            address(coreModule),
            address(USDC),
            address(FEES),
            address(module.bankrLaunchFactory())
        );
        vm.prank(creator);
        BnkrFeeProxy other = BnkrFeeProxy(payable(otherModule.createFeeProxy()));
        vm.prank(creator);
        other.allow(address(dac));

        DealHandle memory h = _pendingDeal();
        vm.expectRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        vm.prank(h.dealAddr);
        other.attach(h.dealId);
    }

    function test_Attach_TheOfferCanBeWithdrawnBeforehand() public {
        DealHandle memory h = _pendingDeal();
        vm.startPrank(creator);
        proxy.allow(address(dac));
        proxy.allow(address(0));
        vm.stopPrank();

        vm.expectRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        vm.prank(h.dealAddr);
        proxy.attach(h.dealId);
    }

    function test_Attach_LocksThePreviousOwnerOut() public {
        IDopplerToken token = launchFor(address(proxy), "COMM");
        uint256 indexIn = buyIndex(300e6);
        skip(10 minutes);
        DealHandle memory h = _pendingDeal();
        vm.prank(creator);
        proxy.allow(address(dac));
        vm.prank(h.dealAddr);
        proxy.attach(h.dealId);

        vm.startPrank(creator);
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        proxy.allow(address(0));
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        proxy.transferOwnership(creator);
        vm.stopPrank();

        // Nobody attaches twice, not even the same deal.
        vm.expectRevert(BnkrFeeProxy.AlreadyAttached.selector);
        vm.prank(h.dealAddr);
        proxy.attach(h.dealId);

        // Everything now goes to the deal, and only the deal can trigger it.
        tradeBothWays(address(token), indexIn);
        vm.warp(token.vestingStart() + 30 days);
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        proxy.collect(address(token));
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        proxy.pullVested(address(token), creator);
        vm.prank(h.dealAddr);
        proxy.collect(address(token));
        assertGt(bal(BBULL, h.dealAddr), 0);
        assertGt(token.balanceOf(h.dealAddr), BankrLaunch.VESTED * 30 / 365);
        assertEq(bal(BBULL, creator), 0);
        assertEq(token.balanceOf(creator), 0);
    }

    function test_Ownership_OwnerCanHandTheProxyOn() public {
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        vm.prank(stranger);
        proxy.transferOwnership(stranger);

        vm.startPrank(creator);
        vm.expectRevert(BnkrFeeProxy.ZeroAddress.selector);
        proxy.transferOwnership(address(0));
        vm.expectRevert(BnkrFeeProxy.InvalidOwner.selector);
        proxy.transferOwnership(address(proxy));
        proxy.transferOwnership(stranger);
        vm.stopPrank();

        assertEq(proxy.owner(), stranger);
        // The proxy remembers who held it before: where a deal gives it back.
        assertEq(proxy.previousOwner(), creator);
        // The new owner decides which DAC may attach.
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        vm.prank(creator);
        proxy.allow(address(dac));
    }

    function test_Release_HandsTheProxyOnAsGoodAsNew() public {
        DealHandle memory h = _pendingDeal();
        vm.prank(creator);
        proxy.allow(address(dac));
        vm.prank(h.dealAddr);
        proxy.attach(h.dealId);
        assertTrue(proxy.attached());

        // Only the owner, which is the deal now.
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        vm.prank(creator);
        proxy.release(creator);
        vm.startPrank(h.dealAddr);
        vm.expectRevert(BnkrFeeProxy.ZeroAddress.selector);
        proxy.release(address(0));
        vm.expectRevert(BnkrFeeProxy.InvalidOwner.selector);
        proxy.release(address(proxy));
        proxy.release(creator);
        vm.stopPrank();

        assertEq(proxy.owner(), creator);
        assertEq(proxy.previousOwner(), h.dealAddr);
        assertFalse(proxy.attached());
        assertEq(proxy.allowedDac(), address(0));

        // The whole way is open again: name a DAC, and a deal of it can attach.
        vm.prank(creator);
        proxy.allow(address(dac));
        DealHandle memory next = _pendingDeal();
        vm.prank(next.dealAddr);
        proxy.attach(next.dealId);
        assertEq(proxy.owner(), next.dealAddr);
    }

    function test_Ownership_AnOfferDoesNotOutliveItsOwner() public {
        DealHandle memory h = _pendingDeal();
        vm.startPrank(creator);
        proxy.allow(address(dac));
        proxy.transferOwnership(stranger);
        vm.stopPrank();

        // The DAC the previous owner named cannot take the proxy from the new one.
        assertEq(proxy.allowedDac(), address(0));
        vm.expectRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        vm.prank(h.dealAddr);
        proxy.attach(h.dealId);
    }

    /*//////////////////////////////////////////////////////////////
              EXISTING TOKEN: THE RECIPIENT IS SOMEBODY'S ACCOUNT
    //////////////////////////////////////////////////////////////*/

    /// @dev The two ordinary transactions MAXI's creator sends.
    function _commitMaxi(uint256 allowance) internal {
        bytes32 id = poolId(address(MAXI));
        vm.startPrank(MAXI_CREATOR);
        FEES.collectFees(id);
        FEES.updateBeneficiary(id, address(proxy));
        IERC20(address(MAXI)).approve(address(proxy), allowance);
        vm.stopPrank();
    }

    function test_Existing_FeesMoveForGoodAndVestingComesByAllowance() public {
        _commitMaxi(BankrLaunch.VESTED);
        assertEq(FEES.getShares(poolId(address(MAXI)), address(proxy)), CREATOR_SHARE);

        tradeBothWays(address(MAXI), buyIndex(300e6));
        vm.warp(MAXI.vestingStart() + 30 days);
        uint256 creatorHeld = MAXI.balanceOf(MAXI_CREATOR);

        (, uint256 quoteFees, uint256 tokenFees, uint256 vested) = proxy.collect(address(MAXI));
        assertGt(quoteFees, 0);
        assertGt(tokenFees, 0);
        assertEq(vested, 0); // the proxy itself has no allocation in MAXI

        // One call releases the vested tokens to MAXI's creator and moves them on.
        (uint256 locked, uint256 allowance, uint256 pullable) = proxy.vestingCover(address(MAXI), MAXI_CREATOR);
        assertEq(locked, BankrLaunch.VESTED);
        assertEq(allowance, BankrLaunch.VESTED);
        assertEq(pullable, 0); // nothing released yet

        vm.prank(stranger);
        uint256 pulled = proxy.pullVested(address(MAXI), MAXI_CREATOR);
        assertEq(pulled, BankrLaunch.VESTED * 30 / 365);
        assertEq(MAXI.balanceOf(creator) - tokenFees, pulled);
        assertEq(MAXI.balanceOf(MAXI_CREATOR), creatorHeld);

        // The allowance went down with it and still covers exactly what is locked.
        (locked, allowance, pullable) = proxy.vestingCover(address(MAXI), MAXI_CREATOR);
        assertEq(allowance, locked);
        assertEq(pullable, 0);
        assertEq(proxy.pullVested(address(MAXI), MAXI_CREATOR), 0);
    }

    function test_Existing_ReleasedElsewhereIsStillPulled() public {
        _commitMaxi(BankrLaunch.VESTED);
        vm.warp(MAXI.vestingStart() + 30 days);

        // The creator, or anybody, releases without going through the proxy.
        MAXI.releaseFor(MAXI_CREATOR, 0);
        (,, uint256 pullable) = proxy.vestingCover(address(MAXI), MAXI_CREATOR);
        assertEq(pullable, BankrLaunch.VESTED * 30 / 365);

        assertEq(proxy.pullVested(address(MAXI), MAXI_CREATOR), pullable);
        assertEq(MAXI.balanceOf(creator), pullable);
    }

    function test_Existing_AWithdrawnAllowanceStopsThePullAndShows() public {
        _commitMaxi(BankrLaunch.VESTED);
        vm.warp(MAXI.vestingStart() + 30 days);
        vm.prank(MAXI_CREATOR);
        IERC20(address(MAXI)).approve(address(proxy), 0);

        assertEq(proxy.pullVested(address(MAXI), MAXI_CREATOR), 0);
        assertEq(MAXI.balanceOf(creator), 0);
        // What is locked is no longer covered.
        (uint256 locked, uint256 allowance,) = proxy.vestingCover(address(MAXI), MAXI_CREATOR);
        assertEq(allowance, 0);
        assertEq(locked, BankrLaunch.VESTED - BankrLaunch.VESTED * 30 / 365);
    }

    function test_Existing_AnAllowanceAboveTheAllocationIsRefused() public {
        // An unlimited approval would let the pull reach the account's other tokens.
        _commitMaxi(type(uint256).max);
        vm.warp(MAXI.vestingStart() + 30 days);

        vm.expectRevert(BnkrFeeProxy.AllowanceTooLarge.selector);
        proxy.pullVested(address(MAXI), MAXI_CREATOR);
    }

    function test_Existing_NeverPullsMoreThanTheAccountHolds() public {
        _commitMaxi(BankrLaunch.VESTED);
        vm.warp(MAXI.vestingStart() + 30 days);
        MAXI.releaseFor(MAXI_CREATOR, 0);

        // The creator moves most of the released tokens away first.
        uint256 held = MAXI.balanceOf(MAXI_CREATOR);
        vm.prank(MAXI_CREATOR);
        IERC20(address(MAXI)).transfer(stranger, held - 1e18);

        assertEq(proxy.pullVested(address(MAXI), MAXI_CREATOR), 1e18);
        assertEq(MAXI.balanceOf(MAXI_CREATOR), 0);
    }
}
