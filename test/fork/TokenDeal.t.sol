// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TokenFixture} from "./TokenFixture.sol";
import {InsideUnlock} from "./BaseFork.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {AbstractDealManagementType} from "dac-cloud/kernel/governance/AbstractDealManagementProposals.sol";
import {VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {BnkrEvaluatorType, TimeUnlockConfig} from "../../src/BnkrIndexTypes.sol";
import {BnkrRewardsDealBase} from "../../src/deals/BnkrRewardsDealBase.sol";
import {TokenDealConfig, BnkrDealType, BnkrProposalType, BnkrDealMessage} from "../../src/BnkrIndexTypes.sol";
import {BnkrTokenDeal} from "../../src/deals/BnkrTokenDeal.sol";
import {BnkrTokenDealBase} from "../../src/deals/BnkrTokenDealBase.sol";
import {BnkrFeeProxy} from "../../src/token/BnkrFeeProxy.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";
import {IDopplerToken, BankrLaunch} from "../../script/common/BankrLaunch.sol";
import {Merkle} from "../base/Merkle.sol";
import {evenUnlock} from "../../script/common/TimeUnlock.sol";

/// @notice The token deal against live Doppler and Bankr contracts, in a DAC
///         whose main token is its own. A creator launches a token to a fee
///         proxy; the DAC takes the proxy over and governs what it earns.
contract TokenDealTest is TokenFixture {
    address keeper = makeAddr("keeper");
    address holder = makeAddr("holder");

    BnkrFeeProxy proxy;
    IDopplerToken token;
    address tokenAddr;
    address treasury;
    /// Index tokens bought up front: the index needs fresh prices, the token's pool does not.
    uint256 indexHeld;

    DealHandle h;
    BnkrTokenDeal deal_;
    IndexHolderRewards rewards;

    function setUp() public {
        setUpModule();
        setUpTrader();
        treasury = dac.getAssetController();

        proxy = createProxy(creator);
        token = launchFor(address(proxy), "COMM");
        tokenAddr = address(token);
        indexHeld = buyIndex(900e6);
        // Let the launch protections run out (80% opening fee, 2% balance cap).
        skip(10 minutes);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _createDeal(TokenDealConfig memory c) internal {
        h = createDeal(tokenDealParams(c));
        deal_ = BnkrTokenDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
    }

    function _allow() internal {
        vm.prank(creator);
        proxy.allow(address(dac));
    }

    function _activate() internal {
        voteAndExecuteDacProposal(h.approvalProposalId);
    }

    function _activeDeal() internal {
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        _allow();
        _activate();
    }

    /// @dev Trades a third of the index bought in `setUp`, both ways.
    function _trade() internal returns (uint256 indexIn, uint256 tokenSold) {
        indexIn = indexHeld / 3;
        tokenSold = tradeBothWays(tokenAddr, indexIn);
    }

    function _expectCreateRevert(TokenDealConfig memory c, bytes4 err) internal {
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

    /// @dev A second token, launched to the creator's own account the usual way.
    function _launchToCreator() internal returns (IDopplerToken t) {
        t = launchFor(creator, "OWN");
        skip(10 minutes);
    }

    function _allowanceConfig(address t) internal view returns (TokenDealConfig memory c) {
        c = proxyLaunchConfig(t, address(proxy));
        c.vestingRecipient = creator;
    }

    /*//////////////////////////////////////////////////////////////
                              FULL LIFECYCLE
    //////////////////////////////////////////////////////////////*/

    function test_lifecycle_attachFeesVestingRewards() public {
        // 1. Before any DAC is involved the creator is paid.
        (uint256 indexIn,) = _trade();
        proxy.collect(tokenAddr);
        assertApproxEqRel(bal(BBULL, creator), indexIn * 665 / 100_000, 0.1e18);
        uint256 creatorIndex = bal(BBULL, creator);
        uint256 creatorToken = token.balanceOf(creator);

        // 2. An agent proposes the deal. The creator has not named this DAC, so
        //    the DAC cannot activate it, and nothing has changed hands.
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.PENDING));
        assertEq(rewards.index(), tokenAddr);
        assertFalse(deal_.mainTokenWrapsToken());
        _expectActivationRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        assertEq(proxy.owner(), creator);

        // 3. The creator names the DAC; the same approval now takes the proxy over.
        _allow();
        dac.executeDACProposal(h.approvalProposalId);
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));
        assertEq(proxy.owner(), address(deal_));
        assertTrue(proxy.attached());

        // 4. Trading fees: a fifth to the token's holders, the rest to the treasury, in kind.
        (indexIn,) = _trade();
        vm.prank(keeper);
        deal_.claim();
        uint256 indexToHolders = bal(BBULL, address(rewards));
        uint256 indexToTreasury = bal(BBULL, treasury);
        uint256 tokenToHolders = token.balanceOf(address(rewards));
        uint256 tokenToTreasury = token.balanceOf(treasury);
        assertApproxEqRel(indexToHolders + indexToTreasury, indexIn * 665 / 100_000, 0.1e18);
        assertApproxEqAbs(indexToHolders, (indexToHolders + indexToTreasury) / 5, 1);
        assertApproxEqAbs(tokenToHolders, (tokenToHolders + tokenToTreasury) / 5, 1);
        assertGt(tokenToTreasury, 0);
        // Returned through the DealCell: this is what an evaluator counts as revenue.
        assertEq(IDealCell(h.dealCell).getReturnedCapital(BBULL), indexToTreasury);
        assertEq(IDealCell(h.dealCell).getReturnedCapital(tokenAddr), tokenToTreasury);
        // Nothing stays on the deal or the proxy, and the creator earns nothing more.
        assertEq(bal(BBULL, address(deal_)) + token.balanceOf(address(deal_)), 0);
        assertEq(bal(BBULL, address(proxy)) + token.balanceOf(address(proxy)), 0);
        assertEq(bal(BBULL, creator), creatorIndex);
        assertEq(token.balanceOf(creator), creatorToken);

        // 5. The vested allocation goes to the treasury whole.
        vm.warp(token.vestingStart() + 30 days);
        deal_.claim();
        assertEq(token.balanceOf(treasury) - tokenToTreasury, BankrLaunch.VESTED * 30 / 365);
        assertEq(token.balanceOf(address(rewards)), tokenToHolders);

        // 6. The holders' share is paid out by a Merkle epoch, like for an index.
        skipBlocks(10);
        bytes32[] memory leaves = new bytes32[](2);
        leaves[0] = Merkle.leaf(holder, BBULL, indexToHolders);
        leaves[1] = Merkle.leaf(holder, tokenAddr, tokenToHolders);
        address[] memory tokens = new address[](2);
        tokens[0] = BBULL;
        tokens[1] = tokenAddr;
        uint256[] memory totals = new uint256[](2);
        totals[0] = indexToHolders;
        totals[1] = tokenToHolders;
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.PUBLISH_EPOCH,
                target: address(0),
                i: 0,
                data: abi.encode(
                    Merkle.root(leaves),
                    rewards.nextFromBlock(),
                    uint64(block.number - 1),
                    tokens,
                    totals,
                    "ipfs://allocations"
                )
            })
        );
        skip(1 days + 1);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](2);
        claims[0] = IndexHolderRewards.Claim(1, holder, BBULL, indexToHolders, Merkle.proof(leaves, 0));
        claims[1] = IndexHolderRewards.Claim(1, holder, tokenAddr, tokenToHolders, Merkle.proof(leaves, 1));
        vm.prank(keeper);
        rewards.claim(claims);
        assertEq(bal(BBULL, holder), indexToHolders);
        assertEq(token.balanceOf(holder), tokenToHolders);
    }

    /*//////////////////////////////////////////////////////////////
                                 CREATION
    //////////////////////////////////////////////////////////////*/

    function test_create_recordsTheTerms() public {
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));

        assertEq(deal_.token(), tokenAddr);
        assertEq(address(deal_.proxy()), address(proxy));
        assertEq(deal_.index(), BBULL);
        assertEq(deal_.feeShare(), CREATOR_SHARE);
        assertEq(deal_.vestingRecipient(), address(0));
        assertEq(deal_.vestingLocked(), BankrLaunch.VESTED);
        assertEq(deal_.holderFeeShareBps(), 2_000);
        assertEq(rewards.claimDelay(), 1 days);
        assertEq(deal_.managedEntity(), tokenAddr);
        assertEq(deal_.moduleFactory(), address(module));
    }

    function test_create_refusesAnAddressThatIsNotAModuleProxy() public {
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, creator);
        _expectCreateRevert(c, BnkrTokenDealBase.NotAFeeProxy.selector);
    }

    function test_create_refusesATokenNotPairedWithTheIndex() public {
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, address(proxy));
        c.index = BSTACK;
        _expectCreateRevert(c, BnkrTokenDealBase.PairMismatch.selector);

        // A token Doppler has no pool for.
        c = proxyLaunchConfig(address(USDC), address(proxy));
        _expectCreateRevert(c, BnkrTokenDealBase.PairMismatch.selector);
    }

    function test_create_refusesBadTerms() public {
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, address(proxy));
        c.feeShare = 0;
        _expectCreateRevert(c, DACErrorsLib.ConfigMismatchParams.selector);

        c = proxyLaunchConfig(tokenAddr, address(proxy));
        c.feeShare = 1e18 + 1;
        _expectCreateRevert(c, DACErrorsLib.ConfigMismatchParams.selector);

        c = proxyLaunchConfig(tokenAddr, address(proxy));
        c.holderFeeShareBps = 5_001;
        _expectCreateRevert(c, DACErrorsLib.ConfigMismatchParams.selector);
    }

    function test_create_takesNoFunding() public {
        DealParams memory p =
            dealParams(BnkrDealType.BNKR_TOKEN, abi.encode(proxyLaunchConfig(tokenAddr, address(proxy))), 100e6);
        vm.expectRevert(DACErrorsLib.ConfigMismatchParams.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);
    }

    /*//////////////////////////////////////////////////////////////
                                ACTIVATION
    //////////////////////////////////////////////////////////////*/

    function test_activate_requiresTheFeeShare() public {
        // Launched to the creator's own account; the fee rights never moved to the proxy.
        IDopplerToken own = _launchToCreator();
        TokenDealConfig memory c = proxyLaunchConfig(address(own), address(proxy));
        c.vestingLocked = 0;
        _createDeal(c);
        _allow();

        _expectActivationRevert(BnkrTokenDealBase.FeeShareMissing.selector);
        // The whole approval rolled back, the takeover included.
        assertEq(proxy.owner(), creator);
        assertFalse(proxy.attached());
    }

    function test_create_requiresTheVesting() public {
        // The fee rights are there, but the vesting is with the creator, not the
        // proxy. Terms nobody can meet are refused before anybody votes on them.
        IDopplerToken own = _launchToCreator();
        bytes32 id = poolId(address(own));
        vm.prank(creator);
        FEES.updateBeneficiary(id, address(proxy));

        _expectCreateRevert(proxyLaunchConfig(address(own), address(proxy)), BnkrTokenDealBase.VestingMissing.selector);
    }

    function test_activate_feesOnlyWhenTheTermsAskForNoVesting() public {
        IDopplerToken own = _launchToCreator();
        bytes32 id = poolId(address(own));
        vm.prank(creator);
        FEES.updateBeneficiary(id, address(proxy));
        TokenDealConfig memory c = proxyLaunchConfig(address(own), address(proxy));
        c.vestingLocked = 0;
        _createDeal(c);
        _allow();

        _activate();
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));
    }

    function test_activate_countsWhatHasNotVested_soNobodyCanFailItByReleasingEarly() public {
        // A deal proposed after the cliff, for what will still be unvested by day 50.
        vm.warp(token.vestingStart() + 45 days);
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, address(proxy));
        c.vestingLocked = BankrLaunch.VESTED - BankrLaunch.VESTED * 50 / 365;
        _createDeal(c);
        _allow();

        // Anybody can make the token release what has vested so far.
        vm.prank(stranger);
        token.releaseFor(address(proxy), 0);
        uint256 releasedEarly = token.balanceOf(address(proxy));
        assertEq(releasedEarly, BankrLaunch.VESTED * 45 / 365);

        _activate();
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));

        // What was released ahead of the takeover still reaches the treasury as vested tokens.
        deal_.claim();
        assertGe(token.balanceOf(treasury), releasedEarly);
        assertEq(token.balanceOf(address(rewards)), 0);
    }

    function test_create_refusesTermsThatPromiseMoreThanIsLeft() public {
        vm.warp(token.vestingStart() + 45 days);
        // The whole allocation, when part of it has vested already.
        _expectCreateRevert(proxyLaunchConfig(tokenAddr, address(proxy)), BnkrTokenDealBase.VestingMissing.selector);
    }

    function test_activate_onlyOnce() public {
        _activeDeal();
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));
        // The kernel never repeats the approval; the proxy would refuse a second takeover anyway.
        vm.expectRevert(BnkrFeeProxy.AlreadyAttached.selector);
        vm.prank(address(deal_));
        proxy.attach(h.dealId);
    }

    function test_activate_refusesAProxyHandedOverWithoutAttaching() public {
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        // The creator skips `allow` and gives the proxy straight to the deal.
        // Such a proxy still pays out for anybody who asks, so income could be
        // pushed to the deal outside `claim`, past the split.
        vm.prank(creator);
        proxy.transferOwnership(address(deal_));

        _expectActivationRevert(BnkrTokenDealBase.ProxyNotAttached.selector);

        // The proxy does not stay in a deal nobody approved: whoever handed it
        // over takes it back. Nobody else can, before the approval deadline.
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        vm.prank(stranger);
        deal_.reclaim();

        vm.prank(creator);
        deal_.reclaim();
        assertEq(proxy.owner(), creator);
        assertFalse(proxy.attached());

        // A deal that gave the proxy back never activates, even with the proxy offered again.
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.RECLAIMED));
        _allow();
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        dac.executeDACProposal(h.approvalProposalId);
    }

    function test_reclaim_byAnyoneOnceTheApprovalDeadlineHasPassed() public {
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        vm.prank(creator);
        proxy.transferOwnership(address(deal_));

        vm.warp(IDealCell(h.dealCell).approveDeadline() + 1);
        vm.prank(stranger);
        deal_.reclaim();
        assertEq(proxy.owner(), creator, "the destination is fixed");
    }

    function test_reclaim_onlyADealThatHoldsTheProxy() public {
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        vm.expectRevert(BnkrTokenDealBase.ProxyNotOwned.selector);
        vm.prank(creator);
        deal_.reclaim();
    }

    /*//////////////////////////////////////////////////////////////
                     EXISTING TOKEN: THE ALLOWANCE ROUTE
    //////////////////////////////////////////////////////////////*/

    function test_allowance_feesAndVestingReachTheTreasury() public {
        IDopplerToken own = _launchToCreator();
        address ownAddr = address(own);
        bytes32 id = poolId(ownAddr);

        // The creator's two ordinary transactions.
        vm.startPrank(creator);
        FEES.updateBeneficiary(id, address(proxy));
        IERC20(ownAddr).approve(address(proxy), BankrLaunch.VESTED);
        vm.stopPrank();

        _createDeal(_allowanceConfig(ownAddr));
        _allow();
        _activate();

        tradeBothWays(ownAddr, indexHeld / 3);
        vm.warp(own.vestingStart() + 30 days);
        uint256 creatorHeld = own.balanceOf(creator);
        deal_.claim();

        uint256 vested = BankrLaunch.VESTED * 30 / 365;
        uint256 toHolders = own.balanceOf(address(rewards));
        // The treasury got the vested tokens whole plus its four fifths of the fees.
        assertGt(toHolders, 0);
        assertApproxEqAbs(own.balanceOf(treasury), vested + toHolders * 4, 4);
        assertEq(own.balanceOf(creator), creatorHeld);
        assertGt(bal(BBULL, treasury), 0);
    }

    function test_allowance_activationNeedsTheWholeRemainderCovered() public {
        IDopplerToken own = _launchToCreator();
        address ownAddr = address(own);
        bytes32 id = poolId(ownAddr);
        vm.startPrank(creator);
        FEES.updateBeneficiary(id, address(proxy));
        IERC20(ownAddr).approve(address(proxy), BankrLaunch.VESTED - 1);
        vm.stopPrank();
        _createDeal(_allowanceConfig(ownAddr));
        _allow();

        _expectActivationRevert(BnkrTokenDealBase.VestingNotCovered.selector);

        // An unlimited approval is not accepted either: the pull would refuse it later.
        vm.prank(creator);
        IERC20(ownAddr).approve(address(proxy), type(uint256).max);
        vm.expectRevert(BnkrTokenDealBase.VestingNotCovered.selector);
        dac.executeDACProposal(h.approvalProposalId);

        vm.prank(creator);
        IERC20(ownAddr).approve(address(proxy), BankrLaunch.VESTED);
        dac.executeDACProposal(h.approvalProposalId);
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));
    }

    function test_allowance_withdrawnLaterTheFeesStillCome() public {
        IDopplerToken own = _launchToCreator();
        address ownAddr = address(own);
        bytes32 id = poolId(ownAddr);
        vm.startPrank(creator);
        FEES.updateBeneficiary(id, address(proxy));
        IERC20(ownAddr).approve(address(proxy), BankrLaunch.VESTED);
        vm.stopPrank();
        _createDeal(_allowanceConfig(ownAddr));
        _allow();
        _activate();

        // The creator goes back on the vesting. The fee rights cannot be taken back.
        vm.prank(creator);
        IERC20(ownAddr).approve(address(proxy), 0);
        tradeBothWays(ownAddr, indexHeld / 3);
        vm.warp(own.vestingStart() + 30 days);
        deal_.claim();

        uint256 toHolders = own.balanceOf(address(rewards));
        assertGt(toHolders, 0);
        assertApproxEqAbs(own.balanceOf(treasury), toHolders * 4, 4); // fees only
        (uint256 locked, uint256 allowance,) = proxy.vestingCover(ownAddr, creator);
        assertGt(locked, 0);
        assertEq(allowance, 0);
    }

    function test_allowance_raisedTooHighLaterTheFeesStillCome() public {
        IDopplerToken own = _launchToCreator();
        address ownAddr = address(own);
        bytes32 id = poolId(ownAddr);
        vm.startPrank(creator);
        FEES.updateBeneficiary(id, address(proxy));
        IERC20(ownAddr).approve(address(proxy), BankrLaunch.VESTED);
        vm.stopPrank();
        _createDeal(_allowanceConfig(ownAddr));
        _allow();
        _activate();

        // The proxy refuses an allowance above the allocation. The account must
        // not be able to use that refusal to hold the deal's fees back.
        vm.prank(creator);
        IERC20(ownAddr).approve(address(proxy), type(uint256).max);
        tradeBothWays(ownAddr, indexHeld / 3);
        vm.warp(own.vestingStart() + 30 days);

        vm.expectEmit(address(deal_));
        emit BnkrTokenDealBase.VestedPullFailed(creator);
        deal_.claim();

        uint256 toHolders = own.balanceOf(address(rewards));
        assertGt(toHolders, 0);
        assertApproxEqAbs(own.balanceOf(treasury), toHolders * 4, 4); // fees only
        assertGt(bal(BBULL, treasury), 0);

        // Once the allowance is back in range the vested tokens follow.
        vm.prank(creator);
        IERC20(ownAddr).approve(address(proxy), BankrLaunch.VESTED);
        deal_.claim();
        assertApproxEqAbs(own.balanceOf(treasury), BankrLaunch.VESTED * 30 / 365 + toHolders * 4, 4);
    }

    /*//////////////////////////////////////////////////////////////
                                  INCOME
    //////////////////////////////////////////////////////////////*/

    function test_claim_onlyWhileActive() public {
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.claim();
    }

    function test_claim_nobodyCanPushIncomePastTheSplit() public {
        _activeDeal();
        _trade();
        vm.warp(token.vestingStart() + 30 days);

        // Once a deal owns the proxy, only the deal can make it pay out...
        vm.expectRevert(BnkrFeeProxy.NotOwner.selector);
        vm.prank(stranger);
        proxy.collect(tokenAddr);

        // ...and vested tokens released ahead of the claim are still vested tokens.
        vm.prank(stranger);
        token.releaseFor(address(proxy), 0);
        deal_.claim();

        uint256 toHolders = token.balanceOf(address(rewards));
        assertGt(toHolders, 0);
        assertApproxEqAbs(token.balanceOf(treasury), BankrLaunch.VESTED * 30 / 365 + toHolders * 4, 4);
    }

    function test_claim_withNothingNewDoesNothing() public {
        _activeDeal();
        deal_.claim();
        assertEq(bal(BBULL, treasury), 0);
        assertEq(token.balanceOf(treasury), 0);
    }

    /*//////////////////////////////////////////////////////////////
                          STAKED-AGENT GOVERNANCE
    //////////////////////////////////////////////////////////////*/

    function test_proposal_holderShareAndFunding() public {
        _activeDeal();

        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.SET_HOLDER_FEE_SHARE, target: address(0), i: bytes32(uint256(5_000)), data: ""
            })
        );
        assertEq(deal_.holderFeeShareBps(), 5_000);
        _trade();
        deal_.claim();
        assertApproxEqAbs(bal(BBULL, address(rewards)), bal(BBULL, treasury), 1);

        // Tokens somebody sent to the deal can be added to the holders' budget.
        fundUsdc(address(deal_), 250e6);
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.FUND_REWARDS, target: address(USDC), i: bytes32(uint256(250e6)), data: ""
            })
        );
        assertEq(USDC.balanceOf(address(rewards)), 250e6);
    }

    function test_proposal_indexActionsAreNotThisDealsBusiness() public {
        _activeDeal();
        vm.expectRevert();
        vm.prank(agent);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.CANCEL_PLAN, target: address(0), i: 0, data: ""})
            );
    }

    function test_proposal_transferProxyEndsTheIncome() public {
        _activeDeal();
        address successor = makeAddr("successor");

        passAgentProposal(
            h.dealAddr, ProposalParams({typ: BnkrProposalType.TRANSFER_PROXY, target: successor, i: 0, data: ""})
        );
        assertEq(proxy.owner(), successor);

        vm.expectRevert(BnkrTokenDealBase.ProxyNotOwned.selector);
        deal_.claim();

        // The new owner is paid from now on.
        _trade();
        vm.prank(successor);
        proxy.collect(tokenAddr);
        assertGt(bal(BBULL, successor), 0);
    }

    function test_proposal_transferProxyNeedsATarget() public {
        _activeDeal();
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        vm.prank(agent);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.TRANSFER_PROXY, target: address(0), i: 0, data: ""})
            );
    }

    /*//////////////////////////////////////////////////////////////
                       THE WAIT BEFORE EXECUTION
    //////////////////////////////////////////////////////////////*/

    function _proposeAndPass(ProposalParams memory params) internal returns (uint256 id, IVoting proposal) {
        vm.prank(agent);
        id = Deal(h.dealAddr).createStakedAgentProposal(params);
        skip(1);
        proposal = IVoting(Deal(h.dealAddr).getProposal(id));
        vm.prank(agent);
        proposal.vote(true);
    }

    function _holderShareParams(uint256 bps) internal pure returns (ProposalParams memory) {
        return
            ProposalParams({typ: BnkrProposalType.SET_HOLDER_FEE_SHARE, target: address(0), i: bytes32(bps), data: ""});
    }

    function _transferProxyParams(address to) internal pure returns (ProposalParams memory) {
        return ProposalParams({typ: BnkrProposalType.TRANSFER_PROXY, target: to, i: 0, data: ""});
    }

    function test_delay_handingTheProxyOnWaits() public {
        _activeDeal();
        assertEq(deal_.executionDelay(), EXECUTION_DELAY);
        (uint256 id,) = _proposeAndPass(_transferProxyParams(stranger));
        uint256 executableAt = block.timestamp + EXECUTION_DELAY;

        // Passed by the agents a moment ago. It cannot be undone, so it waits:
        // this is the DAC's time to veto it.
        vm.expectRevert(abi.encodeWithSelector(BnkrRewardsDealBase.ExecutionDelayNotPassed.selector, executableAt));
        Deal(h.dealAddr).executeStakedAgentProposal(id);

        vm.warp(executableAt - 1);
        vm.expectRevert(abi.encodeWithSelector(BnkrRewardsDealBase.ExecutionDelayNotPassed.selector, executableAt));
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(proxy.owner(), address(deal_));

        // Refusing it early cost the proposal nothing: it executes when its time comes.
        vm.warp(executableAt);
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(proxy.owner(), stranger);
    }

    function test_delay_theDacCanVetoDuringTheWait() public {
        _activeDeal();
        (uint256 id,) = _proposeAndPass(_transferProxyParams(stranger));

        vm.prank(founder);
        uint256 veto = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.CAST_VETO_DEAL, target: address(0), i: 0, data: abi.encode(h.dealId, id)
            })
        );
        voteAndExecuteDacProposal(veto);

        // The wait is over, and the proposal is held for good.
        skip(EXECUTION_DELAY);
        vm.expectRevert(DACErrorsLib.ProposalNotExecutable.selector);
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(proxy.owner(), address(deal_));
    }

    function test_delay_managingTheRewardsDoesNotWait() public {
        _activeDeal();
        _trade();
        deal_.claim();
        skipBlocks(10);

        // Whatever a later proposal or the DAC can put right is executable in
        // the moment it has passed: the holders' share...
        (uint256 id,) = _proposeAndPass(_holderShareParams(3_000));
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(deal_.holderFeeShareBps(), 3_000);

        // ...publishing an epoch, which has its own challenge window...
        uint256 budget = bal(BBULL, address(rewards));
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(stranger, BBULL, budget);
        (id,) = _proposeAndPass(publishEpochParams(rewards, Merkle.root(leaves), BBULL, budget));
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(rewards.epochCount(), 1);

        // ...and cancelling it.
        (id,) = _proposeAndPass(
            ProposalParams({typ: BnkrProposalType.CANCEL_EPOCH, target: address(0), i: bytes32(uint256(1)), data: ""})
        );
        Deal(h.dealAddr).executeStakedAgentProposal(id);
        assertEq(rewards.budget(BBULL), budget);
    }

    function test_create_refusesAnEvaluatorThatReadsAnIndexesPrice() public {
        // A token deal manages no index: the two index evaluators have nothing to ask it.
        bytes4[2] memory kinds = [BnkrEvaluatorType.INDEX_PRICE, BnkrEvaluatorType.INDEX_BASKET];
        for (uint256 i = 0; i < kinds.length; i++) {
            DealParams memory p = tokenDealParams(proxyLaunchConfig(tokenAddr, address(proxy)));
            p.evaluatorModuleFactory = address(module);
            p.evaluatorSelector = kinds[i];
            vm.expectRevert(DACErrorsLib.EvaluatorNotCompatible.selector);
            vm.prank(agent);
            dealManager.createDealProposal(p);
        }
    }

    function test_create_needsTheDacsVeto_unlessTheProxyIsLocked() public {
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, address(proxy));
        DealParams memory p = tokenDealParams(c);
        p.vetoEnabled = false;
        vm.expectRevert(BnkrRewardsDealBase.VetoRequired.selector);
        vm.prank(agent);
        dealManager.createDealProposal(p);

        // With a locked proxy there is no handover to veto.
        c.governance = lockedGovernance();
        p = tokenDealParams(c);
        p.vetoEnabled = false;
        vm.prank(agent);
        (,, address dealAddr,) = dealManager.createDealProposal(p);
        assertTrue(BnkrTokenDeal(dealAddr).rolesLocked());
    }

    function test_create_refusesNoWaitOrOneThatCannotFit() public {
        // The kernel lets a passed proposal be executed for one day here.
        uint256 window = dac.getVotingConfig().executionValidityDuration;
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, address(proxy));

        c.governance.executionDelay = 0;
        _expectCreateRevert(c, BnkrRewardsDealBase.InvalidExecutionDelay.selector);

        // More than half the window would leave less time to execute than was waited.
        c.governance.executionDelay = uint64(window / 2 + 1);
        _expectCreateRevert(c, BnkrRewardsDealBase.InvalidExecutionDelay.selector);

        c.governance.executionDelay = uint64(window / 2);
        _createDeal(c);
        assertEq(deal_.executionDelay(), window / 2);

        // A deal that can never hand the proxy on has nothing that waits, so it states no delay.
        c.governance = lockedGovernance();
        _createDeal(c);
        assertTrue(deal_.rolesLocked());
    }

    function test_delay_aHandoverThatWouldExpireBeforeItsWaitIsRefusedWhenMade() public {
        _activeDeal();

        // The agents shorten how long a passed proposal stays executable, to
        // less than twice the wait.
        VotingConfig memory voting = Deal(h.dealAddr).votingConfig();
        voting.executionValidityDuration = uint256(EXECUTION_DELAY) * 2 - 1;
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: AbstractDealManagementType.UPDATE_VOTING_CONFIG, target: address(0), i: 0, data: abi.encode(voting)
            })
        );

        // A proposal that has to wait is refused at once, with the reason...
        vm.expectRevert(BnkrRewardsDealBase.ExecutionWindowTooShort.selector);
        vm.prank(agent);
        Deal(h.dealAddr).createStakedAgentProposal(_transferProxyParams(stranger));

        // ...while the day-to-day goes on, and the agents can put the window back.
        passAgentProposal(h.dealAddr, _holderShareParams(3_000));
        assertEq(deal_.holderFeeShareBps(), 3_000);
        voting.executionValidityDuration = 1 days;
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: AbstractDealManagementType.UPDATE_VOTING_CONFIG, target: address(0), i: 0, data: abi.encode(voting)
            })
        );
        passAgentProposal(h.dealAddr, _transferProxyParams(stranger));
        assertEq(proxy.owner(), stranger);
    }

    /*//////////////////////////////////////////////////////////////
                               LOCKED ROLES
    //////////////////////////////////////////////////////////////*/

    /// @dev An active deal whose rewards unlock over 30 days, after which the kernel closes it.
    function _activeDealThatCloses(bool lockRoles) internal {
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, address(proxy));
        if (lockRoles) c.governance = lockedGovernance();
        DealParams memory p = tokenDealParams(c);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        h = createDeal(p);
        deal_ = BnkrTokenDeal(h.dealAddr);
        rewards = deal_.rewards();
        stakeToDeal(agent, h.dealCell, 10_000);
        _allow();
        _activate();
    }

    function _close() internal {
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        dealManager.evaluateDeal(h.dealId, 0);
        assertTrue(IDealCell(h.dealCell).isClosed());
    }

    function test_locked_nobodyCanHandTheProxyOn() public {
        _activeDealThatCloses(true);
        assertTrue(deal_.rolesLocked());
        assertEq(deal_.handoverFrom(), creator);

        // The agents have no such proposal...
        vm.expectRevert(DACErrorsLib.ProposalNotSupported.selector);
        vm.prank(agent);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({typ: BnkrProposalType.TRANSFER_PROXY, target: stranger, i: 0, data: ""})
            );
        // ...and the DAC no such message.
        _expectMessageRejected(BnkrDealMessage.TRANSFER_PROXY, abi.encode(stranger));

        // The rest of the deal works as ever.
        passAgentProposal(h.dealAddr, _holderShareParams(3_000));
        _trade();
        deal_.claim();
        assertGt(bal(BBULL, treasury), 0);
    }

    function test_locked_theProxyGoesBackToItsCreatorWhenTheDealEnds() public {
        _activeDealThatCloses(true);
        _trade();

        // While the deal runs it keeps the proxy.
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        vm.prank(creator);
        deal_.reclaim();

        _close();
        uint256 treasuryBefore = bal(BBULL, treasury);

        // Anybody can send it back: the destination is fixed.
        vm.prank(stranger);
        deal_.reclaim();

        assertEq(proxy.owner(), creator);
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ENDED));
        // What the token earned while the deal ran went to the DAC first.
        assertGt(bal(BBULL, treasury), treasuryBefore);
        assertGt(token.balanceOf(treasury), BankrLaunch.VESTED * 30 / 365);
        assertEq(bal(BBULL, creator), 0);

        // From here on the income is the creator's again, and the deal's is over.
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.claim();
        vm.expectRevert(BnkrTokenDealBase.ProxyNotOwned.selector);
        deal_.reclaim();

        // The proxy came back as good as new: anyone can trigger a payout to its
        // owner, and the owner can name a DAC again.
        assertFalse(proxy.attached());
        _trade();
        vm.prank(stranger);
        proxy.collect(tokenAddr);
        assertGt(bal(BBULL, creator), 0);
        vm.prank(creator);
        proxy.allow(address(dac));
        assertEq(proxy.allowedDac(), address(dac));
    }

    function test_locked_theHoldersRewardsGoOnAfterTheDealHasEnded() public {
        _activeDealThatCloses(true);
        _trade();
        _close();
        skipBlocks(10);

        // Giving the proxy back collects the last fees: the holders' share of
        // them arrives in the rewards contract in that very call.
        deal_.reclaim();
        uint256 budget = bal(BBULL, address(rewards));
        assertGt(budget, 0);
        assertEq(rewards.budget(BBULL), budget);

        // The DAC publishes it; no agent is needed. And it can still withdraw an epoch.
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(holder, BBULL, budget);
        bytes memory epoch = publishEpochParams(rewards, Merkle.root(leaves), BBULL, budget).data;
        sendDacMessage(h.dealId, BnkrDealMessage.PUBLISH_EPOCH, epoch);
        sendDacMessage(h.dealId, BnkrDealMessage.CANCEL_EPOCH, abi.encode(uint256(1)));
        assertEq(rewards.budget(BBULL), budget);

        // The agents' say ended with the deal: whoever of them stayed, with
        // whatever stake, proposes nothing any more.
        skipBlocks(10);
        ProposalParams memory byAgents = publishEpochParams(rewards, Merkle.root(leaves), BBULL, budget);
        vm.expectRevert(DACErrorsLib.DealIsClosed.selector);
        vm.prank(agent);
        Deal(h.dealAddr).createStakedAgentProposal(byAgents);

        // The DAC publishes again, and the holder is paid.
        sendDacMessage(h.dealId, BnkrDealMessage.PUBLISH_EPOCH, byAgents.data);
        skip(1 days);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(2, holder, BBULL, budget, new bytes32[](0));
        rewards.claim(claims);
        assertEq(bal(BBULL, holder), budget);

        // Nothing but the rewards: the ended deal takes no other order.
        _expectMessageRejected(BnkrDealMessage.TRANSFER_PROXY, abi.encode(stranger));
    }

    function test_unlocked_aClosedDealKeepsTheProxyUntilGovernanceMovesIt() public {
        _activeDealThatCloses(false);
        _close();

        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.reclaim();

        // The DAC can still hand it on, and until then the income keeps coming.
        _trade();
        deal_.claim();
        assertGt(bal(BBULL, treasury), 0);
        sendDacMessage(h.dealId, BnkrDealMessage.TRANSFER_PROXY, abi.encode(creator));
        assertEq(proxy.owner(), creator);
    }

    /*//////////////////////////////////////////////////////////////
                            DAC-LEVEL MESSAGES
    //////////////////////////////////////////////////////////////*/

    function test_message_dacHandsTheProxyToAFollowingDeal() public {
        _activeDeal();
        DealHandle memory first = h;

        // A second deal for the same token and proxy.
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        // It cannot take the proxy by itself: the first deal owns it.
        _expectActivationRevert(BnkrFeeProxy.AlreadyAttached.selector);

        // The DAC tells the first deal to hand it over; the second then activates.
        sendDacMessage(first.dealId, BnkrDealMessage.TRANSFER_PROXY, abi.encode(h.dealAddr));
        assertEq(proxy.owner(), h.dealAddr);
        dac.executeDACProposal(h.approvalProposalId);
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));

        _trade();
        deal_.claim();
        assertGt(IDealCell(h.dealCell).getReturnedCapital(BBULL), 0);
        assertEq(IDealCell(first.dealCell).getReturnedCapital(BBULL), 0);
    }

    function test_message_cancelsAnEpoch() public {
        _activeDeal();
        _trade();
        deal_.claim();
        skipBlocks(10);
        uint256 budget = bal(BBULL, address(rewards));
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(stranger, BBULL, budget);
        passAgentProposal(h.dealAddr, publishEpochParams(rewards, Merkle.root(leaves), BBULL, budget));
        assertEq(rewards.budget(BBULL), 0);

        sendDacMessage(h.dealId, BnkrDealMessage.CANCEL_EPOCH, abi.encode(uint256(1)));
        assertEq(rewards.budget(BBULL), budget);
    }

    function test_message_dacPublishesAnEpochWithoutAnyAgent() public {
        _activeDeal();
        _trade();
        deal_.claim();
        skipBlocks(10);

        // The deal's agents may all have left; the DAC's own voters still can pay the holders.
        uint256 budget = bal(BBULL, address(rewards));
        bytes32[] memory leaves = new bytes32[](1);
        leaves[0] = Merkle.leaf(holder, BBULL, budget);
        sendDacMessage(
            h.dealId,
            BnkrDealMessage.PUBLISH_EPOCH,
            publishEpochParams(rewards, Merkle.root(leaves), BBULL, budget).data
        );

        assertEq(rewards.epochCount(), 1);
        assertEq(rewards.budget(BBULL), 0);
        skip(1 days + 1);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(1, holder, BBULL, budget, new bytes32[](0));
        rewards.claim(claims);
        assertEq(bal(BBULL, holder), budget);
    }

    function test_message_unknownOrEarlyIsRejected() public {
        _createDeal(proxyLaunchConfig(tokenAddr, address(proxy)));
        _allow();

        // Before activation the deal takes no orders.
        _expectMessageRejected(BnkrDealMessage.TRANSFER_PROXY, abi.encode(stranger));

        _activate();
        // A kind this deal does not know, such as one meant for an index deal.
        _expectMessageRejected(BnkrDealMessage.CANCEL_PLAN, "");
    }

    /*//////////////////////////////////////////////////////////////
                    EACH CURRENCY HAS A WAY OF ITS OWN
    //////////////////////////////////////////////////////////////*/

    /// The fees come in the index and in the token, the vested tokens in the
    /// token alone. A currency that cannot be passed on (its issuer refuses a
    /// holder, say) fails the claim of everything at once, and has no hold on
    /// the other: each can be claimed alone.
    function test_claim_aCurrencyThatCannotMove_doesNotHoldTheOther() public {
        _activeDeal();
        _trade();
        vm.warp(token.vestingStart() + 30 days);

        // The index cannot reach the holders' rewards contract.
        vm.mockCallRevert(BBULL, abi.encodeWithSelector(IERC20.transfer.selector, address(rewards)), "refused");
        vm.expectRevert();
        deal_.claim();
        vm.expectRevert();
        deal_.claimFees();

        // The vested tokens are passed on all the same.
        deal_.claimToken();
        assertEq(token.balanceOf(treasury), BankrLaunch.VESTED * 30 / 365, "the vested tokens, whole");
        assertEq(bal(BBULL, treasury), 0);

        // Once the index moves again its fees follow; the token's side of them
        // came into the proxy with that claim, and goes on with the next.
        vm.clearMockedCalls();
        deal_.claimFees();
        assertGt(bal(BBULL, treasury), 0);
        assertGt(bal(BBULL, address(rewards)), 0);
        deal_.claimToken();
        assertGt(token.balanceOf(address(rewards)), 0, "the holders' share of the fees paid in the token");
    }

    /// Whoever sends a transaction decides what it runs inside. Uniswap pays
    /// nothing out from inside an open unlock, so a `reclaim` sent from there
    /// would find no fees to claim. It does not go on without them: they would
    /// be the creator's, who gets the proxy back.
    function test_reclaim_fromInsideAnUnlock_passesNoFeesOver() public {
        _activeDealThatCloses(true);
        _trade(); // fees accrue; nobody claims
        _close();

        InsideUnlock x = new InsideUnlock(POOL_MANAGER);
        vm.expectRevert();
        x.run(address(0), address(deal_), abi.encodeCall(deal_.reclaim, ()));
        assertEq(proxy.owner(), address(deal_), "the proxy has not moved");
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ACTIVE));

        uint256 treasuryBefore = bal(BBULL, treasury);
        deal_.reclaim();
        assertGt(bal(BBULL, treasury), treasuryBefore, "the last fees went to the DAC");
        assertGt(bal(BBULL, address(rewards)), 0, "and to the holders");
        assertEq(proxy.owner(), creator);
        proxy.collect(tokenAddr);
        assertEq(bal(BBULL, creator), 0, "nothing was left for the creator to collect");
    }

    /// `reclaim` does not go on without its last claim. Where that claim can
    /// never be made, the deal would keep the proxy for good: the DAC releases
    /// it by message, and gives up what the proxy still holds.
    function test_locked_whereTheLastClaimCannotBeMade_theDacReleasesTheProxy() public {
        _activeDealThatCloses(true);
        _trade();

        // Only a deal with locked roles that has ended takes this message.
        _expectMessageRejected(BnkrDealMessage.RELEASE_PROXY, "");
        _close();

        vm.mockCallRevert(BBULL, abi.encodeWithSelector(IERC20.transfer.selector, address(rewards)), "refused");
        vm.expectRevert();
        deal_.reclaim();
        assertEq(proxy.owner(), address(deal_));

        // What can be claimed still is: here, the token.
        deal_.claimToken();
        assertGt(token.balanceOf(treasury), 0);

        sendDacMessage(h.dealId, BnkrDealMessage.RELEASE_PROXY, "");
        assertEq(proxy.owner(), creator, "back with its creator");
        assertFalse(proxy.attached(), "as good as new");
        assertEq(uint8(deal_.status()), uint8(BnkrTokenDealBase.Status.ENDED));

        // Once only: the deal has ended.
        _expectMessageRejected(BnkrDealMessage.RELEASE_PROXY, "");
    }

    function test_message_releaseProxy_notForADealThatCanHandItsProxyOn() public {
        _activeDealThatCloses(false);
        _close();
        _expectMessageRejected(BnkrDealMessage.RELEASE_PROXY, "");
        // Such a deal's proxy leaves by the DAC's handover.
        sendDacMessage(h.dealId, BnkrDealMessage.TRANSFER_PROXY, abi.encode(stranger));
        assertEq(proxy.owner(), stranger);
    }

    function _expectMessageRejected(bytes4 kind, bytes memory data) internal {
        vm.prank(founder);
        uint256 id = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.DEAL_MESSAGE,
                target: address(0),
                i: 0,
                data: abi.encode(h.dealId, kind, data)
            })
        );
        voteDacProposal(id, true);
        vm.expectRevert(DACErrorsLib.MessageNotAccepted.selector);
        dac.executeDACProposal(id);
    }
}
