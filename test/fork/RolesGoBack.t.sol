// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader} from "./BaseFork.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {CreateParams, ModeConfig, IFeeSplitter} from "../../src/bankr/IBankr.sol";
import {
    AttachConfig,
    BnkrDealType,
    BnkrEvaluatorType,
    BnkrProposalType,
    BnkrDealMessage
} from "../../src/BnkrIndexTypes.sol";
import {TokenDealConfig} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexDealBase} from "../../src/deals/BnkrIndexDealBase.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {BnkrTokenDeal} from "../../src/deals/BnkrTokenDeal.sol";
import {BnkrTokenDealBase} from "../../src/deals/BnkrTokenDealBase.sol";
import {BnkrFeeProxy} from "../../src/token/BnkrFeeProxy.sol";
import {IDopplerToken} from "../../script/common/BankrLaunch.sol";
import {TokenFixture} from "./TokenFixture.sol";
import {evenUnlock} from "../../script/common/TimeUnlock.sol";

/// @notice Where an index's roles go when a deal lets go of them.
///
///         Bankr keeps an index's two roles apart, the rebalancer and the fee
///         recipient, and each goes back to whoever held it. And "whoever held
///         it" can be another deal: one the DAC moved the index on from. Such a
///         deal takes the index back, so the DAC is in charge of it again.
contract RolesGoBackTest is BnkrFixture {
    address indexOwner = makeAddr("index-owner");
    address manager = makeAddr("index-rebalancer");
    address feeOwner = makeAddr("index-fee-owner");
    address vault;

    DealHandle h;
    BnkrIndexManagerDeal deal_;

    function setUp() public {
        setUpModule();
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _config(address from, bool locked) internal view returns (AttachConfig memory c) {
        (address[] memory components,) = stockBasket();
        c = AttachConfig({
            vault: vault,
            currentRebalancer: from,
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 6000,
            expectedComponents: components,
            rewards: defaultRewards(),
            governance: locked ? lockedGovernance() : defaultGovernance()
        });
    }

    /// @dev A manager deal that ends 30 days after the DAC's approval.
    function _deal(address from, bool locked) internal returns (DealHandle memory handle) {
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(_config(from, locked)), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        handle = createDeal(p);
        stakeToDeal(agent, handle.dealCell, 10_000);
    }

    function _close(DealHandle memory handle) internal {
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        dealManager.evaluateDeal(handle.dealId, 0);
        assertTrue(IDealCell(handle.dealCell).isClosed());
    }

    function _expectMessageRefused(uint256 dealId, bytes4 kind, bytes memory data, bytes4 err) internal {
        vm.prank(founder);
        uint256 id = dac.createManagementProposal(
            ProposalParams({
                typ: DACManagementProposalType.DEAL_MESSAGE,
                target: address(0),
                i: 0,
                data: abi.encode(dealId, kind, data)
            })
        );
        voteDacProposal(id, true);
        vm.expectRevert(err);
        dac.executeDACProposal(id);
    }

    /// A Bankr index whose creator named one party to manage it and another to earn its fees.
    function _splitRolesIndex() internal {
        (address[] memory components, uint16[] memory weights) = stockBasket();
        fundUsdc(manager, 151_500_324);
        vm.startPrank(manager);
        USDC.approve(address(FACTORY), 151_500_324);
        vault = FACTORY.createIndex(
            CreateParams({
                name: "Split Roles Index",
                symbol: "DACXR",
                components: components,
                weightsBps: weights,
                rebalance: ModeConfig({mode: 1, rule: 0, driftBps: 0}),
                rebalancer: manager,
                feeRecipient: feeOwner,
                payToken: address(USDC),
                deadMintAmount: 1_500_324,
                creatorBuyAmount: 150e6,
                creatorBuyMinShares: 98e18,
                salt: keccak256("DACXR"),
                feeBps: 50,
                holderShareBps: 0
            })
        );
        vm.stopPrank();
        assertEq(REBALANCER.rebalancerOf(vault), manager);
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), feeOwner);
    }

    /// @dev A deal for the split-roles index; each party hands over its own role, as the terms ask.
    function _splitRolesDeal(bool locked) internal {
        _splitRolesIndex();
        h = _deal(manager, locked);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        assertEq(deal_.handoverFrom(), manager);
        assertEq(deal_.feeFrom(), feeOwner, "noted when the deal was made");

        vm.prank(manager);
        REBALANCER.transferRebalancer(vault, address(deal_));
        vm.prank(feeOwner);
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
    }

    /*//////////////////////////////////////////////////////////////
                      A LOCKED DEAL THAT FOLLOWED A DEAL
    //////////////////////////////////////////////////////////////*/

    /// The DAC moves an index from one deal to the next by its own messages; the
    /// party handing it over is then the earlier deal. A next deal with locked
    /// roles gives the index back there when it ends, and the earlier deal takes it.
    function test_anIndexThatPassedFromADealToALockedDeal_comesBackToTheFirst() public {
        vault = createStockIndexAs(indexOwner, "DACXV");

        // 1. The first deal takes the index from its owner. Roles not locked.
        DealHandle memory first = _deal(indexOwner, false);
        BnkrIndexManagerDeal firstDeal = BnkrIndexManagerDeal(first.dealAddr);
        vm.startPrank(indexOwner);
        REBALANCER.transferRebalancer(vault, first.dealAddr);
        FEE_SPLITTER.setCreatorRecipient(vault, first.dealAddr);
        vm.stopPrank();
        voteAndExecuteDacProposal(first.approvalProposalId);

        // 2. The DAC replaces it by a deal with locked roles that ends after 30 days.
        DealHandle memory second = _deal(first.dealAddr, true);
        BnkrIndexManagerDeal secondDeal = BnkrIndexManagerDeal(second.dealAddr);
        sendDacMessage(first.dealId, BnkrDealMessage.TRANSFER_REBALANCER, abi.encode(second.dealAddr));
        sendDacMessage(first.dealId, BnkrDealMessage.SET_FEE_RECIPIENT, abi.encode(second.dealAddr));
        voteAndExecuteDacProposal(second.approvalProposalId);
        assertEq(REBALANCER.rebalancerOf(vault), second.dealAddr);
        assertEq(secondDeal.handoverFrom(), first.dealAddr, "whoever handed the index over is a deal");
        assertEq(secondDeal.feeFrom(), first.dealAddr);

        // 3. It runs its course, the kernel closes it, and anyone sends the index back.
        _close(second);
        secondDeal.reclaim();
        assertEq(uint8(secondDeal.status()), uint8(BnkrIndexDealBase.Status.ENDED));
        assertEq(REBALANCER.pendingRebalancerOf(vault), first.dealAddr);
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), first.dealAddr);

        // 4. The first deal takes it. Anyone can trigger that: it is the index's
        //    own rebalancer that offered it, to the deal the DAC approved for it.
        vm.prank(makeAddr("anyone"));
        firstDeal.takeBack();
        assertEq(REBALANCER.rebalancerOf(vault), first.dealAddr);

        // 5. The index is the DAC's to direct again, through the deal it approved
        //    for it; its fees are paid to that deal, which passes them on.
        assertEq(uint8(firstDeal.status()), uint8(BnkrIndexDealBase.Status.ACTIVE));
        sendDacMessage(first.dealId, BnkrDealMessage.SET_MODE, abi.encode(ModeConfig({mode: 0, rule: 0, driftBps: 0})));
        sendDacMessage(first.dealId, BnkrDealMessage.TRANSFER_REBALANCER, abi.encode(indexOwner));
        assertEq(REBALANCER.pendingRebalancerOf(vault), indexOwner);
    }

    /// Taking the index back is no second way in. Bankr lets only the index's
    /// rebalancer offer the role, and the deal accepts it only while it is
    /// active: a deal the DAC has not approved still takes its index inside
    /// that approval alone, with the terms checked there.
    function test_takeBack_onlyAnActiveDeal_andOnlyWhatTheIndexsRebalancerOffers() public {
        vault = createStockIndexAs(indexOwner, "DACXV");
        h = _deal(indexOwner, true);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);

        // Waiting for the DAC, with the owner's offer standing: not this way.
        vm.startPrank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(deal_));
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        vm.stopPrank();
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.takeBack();
        assertEq(REBALANCER.rebalancerOf(vault), indexOwner);

        // Active, and nothing offered: Bankr refuses.
        voteAndExecuteDacProposal(h.approvalProposalId);
        vm.expectRevert();
        deal_.takeBack();

        // Ended: it gave the index back and takes it no more.
        _close(h);
        deal_.reclaim();
        vm.prank(indexOwner);
        REBALANCER.acceptRebalancer(vault);
        vm.prank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(deal_));
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.takeBack();
    }

    /// A deal that was called off before the DAC approved it takes nothing either.
    function test_takeBack_notADealThatWasCalledOff() public {
        vault = createStockIndexAs(indexOwner, "DACXV");
        h = _deal(indexOwner, false);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        vm.prank(indexOwner);
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));

        vm.prank(indexOwner);
        REBALANCER.transferRebalancer(vault, address(deal_));
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.takeBack();
    }

    /*//////////////////////////////////////////////////////////////
                    TWO ROLES THAT CAME FROM TWO PARTIES
    //////////////////////////////////////////////////////////////*/

    function test_locked_atTheDealsEnd_eachRoleGoesBackToWhoHeldIt() public {
        _splitRolesDeal(true);
        voteAndExecuteDacProposal(h.approvalProposalId);
        assertEq(deal_.handoverFrom(), manager);
        assertEq(deal_.feeFrom(), feeOwner);

        _close(h);
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ENDED));
        assertEq(REBALANCER.pendingRebalancerOf(vault), manager, "the rebalancer role is offered back to its holder");
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), feeOwner, "and the fee role is its owner's again");
    }

    function test_pending_theRebalancerCallsTheDealOff_theFeeRoleAndItsFeesGoToTheirOwner() public {
        _splitRolesDeal(false);

        // The index trades while the DAC votes: the creator's fees accrue to the deal.
        Trader t = newTrader(2_000e6);
        buy(t, vault, 2_000e6);
        uint256 accrued = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        assertGt(accrued, 0);

        vm.prank(manager);
        deal_.reclaim();

        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), feeOwner, "the fee role is its owner's again");
        assertEq(USDC.balanceOf(feeOwner), accrued, "with the fees it had earned meanwhile");
        assertEq(USDC.balanceOf(manager), 0);
        assertEq(REBALANCER.rebalancerOf(vault), manager, "the rebalancer never gave up its own role");
    }

    /// A deal that was called off holds nothing, and can still be handed
    /// something: Bankr moves the fee role in one step, to any address. It
    /// goes back the same way, whoever asks, with what it earned meanwhile.
    function test_calledOff_aRoleThatReachesTheDealAfterwards_goesBackToo() public {
        _splitRolesIndex();
        h = _deal(manager, false);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);

        vm.prank(manager);
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));

        // The fee owner has not noticed, and hands its role over all the same.
        vm.prank(feeOwner);
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        Trader t = newTrader(2_000e6);
        buy(t, vault, 2_000e6);
        uint256 accrued = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        assertGt(accrued, 0);

        // The deal still cannot run, or pay the DAC what was never the DAC's.
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.claimFees();
        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        dac.executeDACProposal(h.approvalProposalId);

        vm.prank(makeAddr("anyone"));
        deal_.reclaim();
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), feeOwner, "the role is its owner's again");
        assertEq(USDC.balanceOf(feeOwner), accrued, "with the fees");
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));
    }

    function test_pending_theFeeOwnerCallsTheDealOff_onceItHasHandedItsRoleOver() public {
        _splitRolesIndex();
        h = _deal(manager, false);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        vm.prank(manager);
        REBALANCER.transferRebalancer(vault, address(deal_));

        // Nothing of the fee owner's is here yet: the deal is not its to call off.
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        vm.prank(feeOwner);
        deal_.reclaim();

        vm.prank(feeOwner);
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        vm.prank(feeOwner);
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), feeOwner);

        // Called off for good: the DAC's approval finds nothing to activate.
        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert();
        dac.executeDACProposal(h.approvalProposalId);
    }

    /// Bankr moves the fee role in one step, so once the deal holds it the deal
    /// cannot see who gave it. It notes the holder when it is made and when it
    /// activates; a holder that came in between has it noted before handing over.
    function test_theFeeRoleChangedHandsBeforeTheHandover_theDealNotesItsNewHolder() public {
        _splitRolesIndex();
        h = _deal(manager, false);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        assertEq(deal_.feeFrom(), feeOwner);

        address heir = makeAddr("fee-heir");
        vm.prank(feeOwner);
        FEE_SPLITTER.setCreatorRecipient(vault, heir);

        // Anybody can have it noted: it is Bankr's own record that is read.
        vm.prank(makeAddr("anyone"));
        assertEq(deal_.noteFeeRecipient(), heir);
        assertEq(deal_.feeFrom(), heir);

        vm.prank(heir);
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        // While the deal holds the role there is nothing to note, and nothing changes.
        assertEq(deal_.noteFeeRecipient(), address(deal_));
        assertEq(deal_.feeFrom(), heir);

        vm.prank(heir);
        deal_.reclaim();
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), heir);
    }

    /// A deal that does not ask for the fee role notes its holder at activation,
    /// should it be given the role later.
    function test_theFeeRoleGivenToARunningDeal_goesBackToWhoGaveIt() public {
        _splitRolesIndex();
        AttachConfig memory c = _config(manager, true);
        c.requireFeeRecipient = false;
        DealParams memory p = dealParams(BnkrDealType.BNKR_INDEX_MANAGER, abi.encode(c), 0);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        h = createDeal(p);
        deal_ = BnkrIndexManagerDeal(h.dealAddr);
        stakeToDeal(agent, h.dealCell, 10_000);

        // The fee role passes to an heir before the DAC approves; the deal takes the index alone.
        address heir = makeAddr("fee-heir");
        vm.prank(feeOwner);
        FEE_SPLITTER.setCreatorRecipient(vault, heir);
        vm.prank(manager);
        REBALANCER.transferRebalancer(vault, address(deal_));
        voteAndExecuteDacProposal(h.approvalProposalId);
        assertEq(deal_.feeFrom(), heir, "noted at the activation");

        vm.prank(heir);
        FEE_SPLITTER.setCreatorRecipient(vault, address(deal_));
        _close(h);
        deal_.reclaim();
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), heir);
        assertEq(REBALANCER.pendingRebalancerOf(vault), manager);
    }

    /// Bankr refuses a fee recipient that could never claim. Should the noted
    /// party have become one, giving the index back must not fail on it: the
    /// fee role then goes with the index.
    function test_aFeeRecipientBankrRefuses_doesNotKeepTheIndexFromGoingBack() public {
        _splitRolesDeal(true);
        voteAndExecuteDacProposal(h.approvalProposalId);
        _close(h);

        vm.mockCallRevert(
            address(FEE_SPLITTER),
            abi.encodeCall(IFeeSplitter.setCreatorRecipient, (vault, feeOwner)),
            abi.encodeWithSignature("InvalidPayee()")
        );
        deal_.reclaim();
        assertEq(REBALANCER.pendingRebalancerOf(vault), manager);
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), manager, "with the index, rather than nowhere");
    }
}

/// @notice The same for a token's fee proxy. A deal that took the proxy over
///         from its creator gives it back free, as good as new. One that was
///         handed it by an earlier deal gives it back as it came, still taken
///         over: freed, it would pay out to that deal at anybody's call, past
///         the split between the holders and the treasury, and no deal could
///         ever take it over again.
contract ProxyGoesBackTest is TokenFixture {
    BnkrFeeProxy proxy;
    IDopplerToken token;
    address tokenAddr;
    address treasury;
    uint256 indexHeld;

    function setUp() public {
        setUpModule();
        setUpTrader();
        treasury = dac.getAssetController();
        proxy = createProxy(creator);
        token = launchFor(address(proxy), "COMM");
        tokenAddr = address(token);
        indexHeld = buyIndex(900e6);
        skip(10 minutes);
    }

    function _lockedDeal() internal returns (DealHandle memory handle) {
        TokenDealConfig memory c = proxyLaunchConfig(tokenAddr, address(proxy));
        c.governance = lockedGovernance();
        DealParams memory p = tokenDealParams(c);
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(evenUnlock(0, 30 days, 1e18, true));
        handle = createDeal(p);
        stakeToDeal(agent, handle.dealCell, 10_000);
    }

    function _close(DealHandle memory handle) internal {
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.prank(agent);
        dealManager.evaluateDeal(handle.dealId, 0);
        assertTrue(IDealCell(handle.dealCell).isClosed());
    }

    function test_aLockedDealThatFollowedADeal_givesTheProxyBackStillTakenOver() public {
        // The first deal takes the proxy over from its creator. Roles not locked.
        DealHandle memory first = createDeal(tokenDealParams(proxyLaunchConfig(tokenAddr, address(proxy))));
        BnkrTokenDeal firstDeal = BnkrTokenDeal(first.dealAddr);
        stakeToDeal(agent, first.dealCell, 10_000);
        vm.prank(creator);
        proxy.allow(address(dac));
        voteAndExecuteDacProposal(first.approvalProposalId);
        assertEq(proxy.owner(), first.dealAddr);
        assertTrue(firstDeal.tookOver());

        // The DAC hands it on to a deal with locked roles, which then activates.
        DealHandle memory second = _lockedDeal();
        BnkrTokenDeal secondDeal = BnkrTokenDeal(second.dealAddr);
        sendDacMessage(first.dealId, BnkrDealMessage.TRANSFER_PROXY, abi.encode(second.dealAddr));
        voteAndExecuteDacProposal(second.approvalProposalId);
        assertEq(secondDeal.handoverFrom(), first.dealAddr, "whoever held it before: the first deal");
        assertFalse(secondDeal.tookOver(), "it was handed a proxy already taken over");

        // The second deal runs its course and ends.
        _close(second);
        secondDeal.reclaim();
        assertEq(uint8(secondDeal.status()), uint8(BnkrTokenDealBase.Status.ENDED));
        assertEq(proxy.owner(), first.dealAddr);
        assertTrue(proxy.attached(), "still taken over");

        // Nobody but its owner makes it pay out...
        tradeBothWays(tokenAddr, indexHeld / 3);
        vm.expectRevert();
        vm.prank(stranger);
        proxy.collect(tokenAddr);

        // ...and its owner is a deal again, which splits the income as before.
        uint256 treasuryBefore = bal(BBULL, treasury);
        firstDeal.claim();
        assertGt(bal(BBULL, treasury), treasuryBefore, "the treasury's share arrives");
        assertEq(bal(BBULL, first.dealAddr), 0, "nothing is left on the deal");
        assertEq(bal(tokenAddr, first.dealAddr), 0);

        // The DAC can move it on again.
        sendDacMessage(first.dealId, BnkrDealMessage.TRANSFER_PROXY, abi.encode(creator));
        assertEq(proxy.owner(), creator);
    }

    function test_aLockedDealThatTookTheProxyFromItsCreator_givesItBackFree() public {
        DealHandle memory only = _lockedDeal();
        BnkrTokenDeal deal_ = BnkrTokenDeal(only.dealAddr);
        vm.prank(creator);
        proxy.allow(address(dac));
        voteAndExecuteDacProposal(only.approvalProposalId);
        assertTrue(deal_.tookOver());

        _close(only);
        deal_.reclaim();
        assertEq(proxy.owner(), creator);
        assertFalse(proxy.attached(), "as good as new: its creator can name another DAC");
    }
}
