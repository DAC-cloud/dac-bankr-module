// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader, BankrErrors, InsideUnlock} from "./BaseFork.sol";
import {DealParams, ProposalParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {IDealCellAdapter} from "dac-cloud/kernel/interfaces/IDealCellAdapter.sol";
import {AbstractDealManagementType} from "dac-cloud/kernel/governance/AbstractDealManagementProposals.sol";
import {CreateParams, ModeConfig, PlanView, IIndexVault} from "../../src/bankr/IBankr.sol";
import {CreateConfig, RewardsConfig, BnkrDealType, BnkrProposalType} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexModuleFactory} from "../../src/BnkrIndexModuleFactory.sol";
import {BnkrIndexDealBase} from "../../src/deals/BnkrIndexDealBase.sol";
import {BnkrRewardsDealBase} from "../../src/deals/BnkrRewardsDealBase.sol";
import {BnkrIndexDeal} from "../../src/deals/BnkrIndexDeal.sol";
import {BnkrIndexLib} from "../../src/libraries/BnkrIndexLib.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";

/// @notice The creation deal against live Bankr contracts: a sponsor pays, and the
///         index comes into existence in the same transaction as the deal.
contract IndexDealTest is BnkrFixture {
    address sponsor = makeAddr("sponsor");

    DealHandle h;
    BnkrIndexDeal deal_;
    address vault;

    uint256 constant DEAD_MINT = 1_500_324;
    uint256 constant CREATOR_BUY = 150e6;
    uint256 constant COST = DEAD_MINT + CREATOR_BUY;
    // creatorBuy x (1 - 0.5% fee) / deadMint: fixed by the two amounts, not by prices.
    uint256 constant SEED_SHARES = 99_478512641269485791;

    function setUp() public {
        setUpModule();
        fundUsdc(sponsor, 1_000e6);
        vm.prank(sponsor);
        USDC.approve(address(module), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _config(string memory symbol) internal view returns (CreateConfig memory c) {
        (address[] memory components, uint16[] memory weights) = stockBasket();
        c = CreateConfig({
            name: "DAC Stocks Index",
            symbol: symbol,
            components: components,
            weightsBps: weights,
            feeBps: 50,
            holderShareBps: 0,
            deadMintAmount: DEAD_MINT,
            creatorBuyAmount: CREATOR_BUY,
            creatorBuyMinShares: SEED_SHARES * 99 / 100,
            salt: keccak256(bytes(symbol)),
            sponsor: sponsor,
            rewards: defaultRewards(),
            governance: defaultGovernance()
        });
    }

    function _authorize(uint256 amount) internal {
        vm.prank(sponsor);
        module.authorizeSponsorship(address(dac), agent, amount);
    }

    function _createDeal(uint256 funding) internal {
        _authorize(COST);
        h = createDeal(dealParams(BnkrDealType.BNKR_INDEX, abi.encode(_config("DACXC")), funding));
        deal_ = BnkrIndexDeal(h.dealAddr);
        vault = deal_.vault();
        stakeToDeal(agent, h.dealCell, 10_000);
    }

    /*//////////////////////////////////////////////////////////////
                                 CREATION
    //////////////////////////////////////////////////////////////*/

    function test_indexIsCreatedInsideCreateDealProposal() public {
        _authorize(COST);
        uint256 sponsorBefore = USDC.balanceOf(sponsor);
        assertEq(FACTORY.symbolOwner("DACXC"), address(0));

        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(_config("DACXC")), 500e6);
        vm.prank(agent);
        uint256 gasBefore = gasleft();
        (, address dealCell, address dealAddr,) = dealManager.createDealProposal(params);
        emit log_named_uint("createDealProposal gas, index creation included (5 stocks)", gasBefore - gasleft());

        deal_ = BnkrIndexDeal(dealAddr);
        vault = deal_.vault();

        // The ticker is taken in the transaction that made it public.
        assertEq(FACTORY.symbolOwner("DACXC"), vault);
        assertTrue(FACTORY.isVault(vault));
        assertEq(IIndexVault(vault).seedHolder(), dealAddr);

        // The deal holds both roles from the first block, in Manual mode...
        assertEq(REBALANCER.rebalancerOf(vault), dealAddr);
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), dealAddr);
        assertEq(REBALANCER.modeOf(vault).current.mode, 1);
        assertEq(HOOK.feeBpsOf(vault), 50);

        // ...but it is not active: the DAC has not voted yet.
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.PENDING));
        assertFalse(IDealCell(dealCell).isApproved());

        // The sponsor paid exactly the creation cost and owns the seed.
        assertEq(sponsorBefore - USDC.balanceOf(sponsor), COST);
        assertEq(module.sponsorship(sponsor, address(dac), agent), 0, "authorization used up");
        assertEq(deal_.handoverFrom(), sponsor);
        assertEq(deal_.seedShares(), SEED_SHARES);
        assertEq(IERC20(vault).balanceOf(dealAddr), SEED_SHARES);
        assertEq(USDC.balanceOf(dealAddr), 0);

        // The holders' rewards contract is in place: it knows its index and its deal.
        IndexHolderRewards rewards = deal_.rewards();
        assertEq(rewards.index(), vault);
        assertEq(rewards.deal(), dealAddr);
        assertEq(rewards.claimDelay(), 1 days);
    }

    function test_tickerCannotBeTakenOnceTheDealExists() public {
        _createDeal(0);

        address squatter = makeAddr("squatter");
        (address[] memory components, uint16[] memory weights) = stockBasket();
        fundUsdc(squatter, COST);
        vm.startPrank(squatter);
        USDC.approve(address(FACTORY), COST);
        vm.expectPartialRevert(BankrErrors.SYMBOL_TAKEN);
        FACTORY.createIndex(
            CreateParams({
                name: "Squat",
                symbol: "DACXC",
                components: components,
                weightsBps: weights,
                rebalance: ModeConfig({mode: 1, rule: 0, driftBps: 0}),
                rebalancer: address(0),
                feeRecipient: address(0),
                payToken: address(USDC),
                deadMintAmount: DEAD_MINT,
                creatorBuyAmount: CREATOR_BUY,
                creatorBuyMinShares: 1,
                salt: "squat",
                feeBps: 50,
                holderShareBps: 0
            })
        );
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                  THE SPONSOR'S MONEY ONLY MOVES AS AUTHORIZED
    //////////////////////////////////////////////////////////////*/

    function test_sponsorship_needsAnAuthorizationForThisDacAndAgent() public {
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(_config("DACXC")), 0);
        uint256 sponsorBefore = USDC.balanceOf(sponsor);

        // The token allowance alone is not enough.
        vm.prank(agent);
        vm.expectRevert(BnkrIndexModuleFactory.SponsorshipNotAuthorized.selector);
        dealManager.createDealProposal(params);

        // Authorized for another agent, or for another DAC.
        vm.startPrank(sponsor);
        module.authorizeSponsorship(address(dac), makeAddr("another-agent"), COST);
        module.authorizeSponsorship(makeAddr("another-dac"), agent, COST);
        vm.stopPrank();
        vm.prank(agent);
        vm.expectRevert(BnkrIndexModuleFactory.SponsorshipNotAuthorized.selector);
        dealManager.createDealProposal(params);

        // Authorized for less than the cost.
        _authorize(COST - 1);
        vm.prank(agent);
        vm.expectRevert(BnkrIndexModuleFactory.SponsorshipNotAuthorized.selector);
        dealManager.createDealProposal(params);

        assertEq(USDC.balanceOf(sponsor), sponsorBefore);
        assertEq(FACTORY.symbolOwner("DACXC"), address(0));
    }

    function test_sponsorship_cannotBeSpentByCallingTheFactoryDirectly() public {
        // A valid authorization exists...
        _authorize(COST);
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(_config("DACXC")), 0);
        uint256 sponsorBefore = USDC.balanceOf(sponsor);

        // ...but only the DAC's own DealManager can have a deal deployed: an
        // attacker asking the factory directly, with its own DealCell, gets nothing.
        address attacker = makeAddr("attacker");
        VotingConfig memory votingConfig = dac.getVotingConfig();
        vm.prank(attacker);
        vm.expectRevert(BnkrIndexModuleFactory.NotDealManager.selector);
        module.deployDeal(1, params, address(dac), attacker, votingConfig);

        assertEq(USDC.balanceOf(sponsor), sponsorBefore);
        assertEq(module.sponsorship(sponsor, address(dac), agent), COST, "still there for the real deal");
    }

    function test_sponsorship_isUsedOnce() public {
        _createDeal(0);
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(_config("DACXD")), 0);
        vm.prank(agent);
        vm.expectRevert(BnkrIndexModuleFactory.SponsorshipNotAuthorized.selector);
        dealManager.createDealProposal(params);
    }

    function test_creation_rejectsBadTerms() public {
        _authorize(COST * 3);

        // Funding that could not be invested into the index.
        DealParams memory params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(_config("DACXC")), 100e6);
        params.fundingToken = WETH;
        vm.prank(agent);
        vm.expectRevert(DACErrorsLib.InvalidToken.selector);
        dealManager.createDealProposal(params);

        // A holder fee share above the cap.
        CreateConfig memory c = _config("DACXC");
        c.rewards.holderFeeShareBps = 5_001;
        params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(c), 0);
        vm.prank(agent);
        vm.expectRevert(DACErrorsLib.ConfigMismatchParams.selector);
        dealManager.createDealProposal(params);

        // A deal that can hand its index on, in which the DAC would have no veto.
        params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(_config("DACXC")), 0);
        params.vetoEnabled = false;
        vm.prank(agent);
        vm.expectRevert(BnkrRewardsDealBase.VetoRequired.selector);
        dealManager.createDealProposal(params);

        // All reverted whole: no index, no money moved.
        assertEq(FACTORY.symbolOwner("DACXC"), address(0));
        assertEq(module.sponsorship(sponsor, address(dac), agent), COST * 3);

        // With locked roles there is no handover to veto, and the same terms pass.
        c = _config("DACXC");
        c.governance = lockedGovernance();
        params = dealParams(BnkrDealType.BNKR_INDEX, abi.encode(c), 0);
        params.vetoEnabled = false;
        vm.prank(agent);
        (,, address dealAddr,) = dealManager.createDealProposal(params);
        assertTrue(BnkrIndexDeal(dealAddr).rolesLocked());
    }

    /*//////////////////////////////////////////////////////////////
                      ACTIVATION, INVESTMENT AND THE SEED
    //////////////////////////////////////////////////////////////*/

    function test_activation_investsDacFunding_andTheSeedStaysTheSponsors() public {
        _createDeal(500e6);
        voteAndExecuteDacProposal(h.approvalProposalId);

        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ACTIVE));
        uint256 invested = deal_.investedShares();
        assertGt(invested, 300e18);
        assertEq(IERC20(vault).balanceOf(address(deal_)), SEED_SHARES + invested, "two pools, tracked apart");

        // Bankr locks everything the creator holds for 24 hours.
        vm.expectPartialRevert(BankrErrors.SEED_LOCKED);
        deal_.claimSeed();

        vm.warp(deal_.seedUnlockAt() + 1);
        vm.prank(makeAddr("anyone"));
        deal_.claimSeed();
        assertEq(IERC20(vault).balanceOf(sponsor), SEED_SHARES);
        assertEq(IERC20(vault).balanceOf(address(deal_)), invested, "the DAC's shares stay with the deal");
        assertEq(deal_.seedShares(), 0);

        vm.expectRevert(BnkrRewardsDealBase.NothingToDo.selector);
        deal_.claimSeed();
    }

    function test_activeDeal_governsItsIndex() public {
        _createDeal(0);
        voteAndExecuteDacProposal(h.approvalProposalId);

        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(stockSwapTargets())
            })
        );
        PlanView memory plan = REBALANCER.planOf(vault);
        assertEq(plan.status, 1);
        assertEq(plan.targets[4].token, AAPL);

        // Fees from the public reach the treasury.
        Trader buyer = newTrader(10_000e6);
        buy(buyer, vault, 10_000e6);
        deal_.claimFees();
        // The creation buy's fee (0.45) and the public's (30), less the holders' 20%.
        assertEq(IDealCell(h.dealCell).getReturnedCapital(address(USDC)), 30.45e6 * 8_000 / 10_000);
    }

    /*//////////////////////////////////////////////////////////////
                    NEVER ACTIVATED: THE SPONSOR GETS IT BACK
    //////////////////////////////////////////////////////////////*/

    function test_reclaim_handsTheIndexToTheSponsor() public {
        _createDeal(0);

        // Only the sponsor, until the approval deadline.
        vm.expectRevert(DACErrorsLib.NotAuthorized.selector);
        deal_.reclaim();

        vm.prank(sponsor);
        deal_.reclaim();
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.RECLAIMED));

        // Fee recipient at once, with the creation buy's fee; rebalancer once accepted.
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), sponsor);
        assertEq(USDC.balanceOf(sponsor), 1_000e6 - COST + 0.45e6);
        assertEq(REBALANCER.pendingRebalancerOf(vault), sponsor);
        vm.prank(sponsor);
        REBALANCER.acceptRebalancer(vault);
        assertEq(REBALANCER.rebalancerOf(vault), sponsor);

        // The DAC can no longer activate the deal.
        voteDacProposal(h.approvalProposalId, true);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        dac.executeDACProposal(h.approvalProposalId);

        // The seed follows once Bankr's lock is over.
        vm.warp(deal_.seedUnlockAt() + 1);
        deal_.claimSeed();
        assertEq(IERC20(vault).balanceOf(sponsor), SEED_SHARES);
        assertEq(IERC20(vault).balanceOf(address(deal_)), 0);
    }

    function test_reclaim_byAnyoneOnceTheApprovalDeadlineHasPassed() public {
        _createDeal(0);
        vm.warp(IDealCell(h.dealCell).approveDeadline() + 1);

        vm.prank(makeAddr("anyone"));
        deal_.reclaim();
        assertEq(REBALANCER.pendingRebalancerOf(vault), sponsor);
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), sponsor);
    }

    function test_reclaim_isClosedOnceActive() public {
        _createDeal(0);
        voteAndExecuteDacProposal(h.approvalProposalId);

        vm.prank(sponsor);
        vm.expectRevert(DACErrorsLib.NotAllowed.selector);
        deal_.reclaim();
    }

    /*//////////////////////////////////////////////////////////////
                    THE SEED IS NOT THE DAC'S CAPITAL
    //////////////////////////////////////////////////////////////*/

    /// The deal holds the sponsor's seed shares until they are claimed. Were the
    /// index's own token a funding token of the deal, the kernel's capital
    /// return would sweep everything the deal holds of it into the treasury,
    /// the seed included. So no tranche is ever asked for in that token, and
    /// the seed stays the sponsor's whatever the agents and the DAC agree on.
    function test_noTrancheInTheIndexsOwnToken_soTheSeedIsNeverSweptAsCapital() public {
        _createDeal(0);
        voteAndExecuteDacProposal(h.approvalProposalId);
        assertEq(IERC20(vault).balanceOf(address(deal_)), SEED_SHARES, "the sponsor's seed, held by the deal");

        // One wei of the index in the DAC's treasury would have been enough to fund such a tranche.
        Trader t = newTrader(10e6);
        buy(t, vault, 10e6);
        t.exec(vault, abi.encodeCall(IERC20.transfer, (address(dac), 1)));
        dac.recoverERC20(vault);

        vm.expectRevert(DACErrorsLib.InvalidToken.selector);
        vm.prank(agent);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: AbstractDealManagementType.REQUEST_TRANCHE,
                    target: vault,
                    i: bytes32(uint256(1)),
                    data: abi.encode(uint256(0))
                })
            );

        // A tranche in the DAC's own funding token is asked for as before.
        vm.prank(agent);
        Deal(h.dealAddr)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: AbstractDealManagementType.REQUEST_TRANCHE,
                    target: address(USDC),
                    i: bytes32(uint256(1_000e6)),
                    data: abi.encode(uint256(0))
                })
            );
        assertEq(IDealCell(h.dealCell).fundingTokens().length, 0, "and the index token is no funding token");

        // With early returns allowed and a capital return made, the seed is still there for the sponsor.
        passAgentProposal(
            h.dealAddr,
            ProposalParams({
                typ: AbstractDealManagementType.TOGGLE_EARLY_RETURNS, target: address(0), i: 0, data: abi.encode(true)
            })
        );
        vm.warp(uint256(deal_.seedUnlockAt()) + 1);
        vm.prank(agent);
        IDealCellAdapter(h.dealCell).withdrawCapital();
        assertEq(IERC20(vault).balanceOf(address(deal_)), SEED_SHARES);
        deal_.claimSeed();
        assertEq(IERC20(vault).balanceOf(sponsor), SEED_SHARES);
    }

    /// The DAC's funding is invested inside the approval, at the index's value.
    /// Whoever executes the approval cannot have Bankr report none: not from
    /// inside a Uniswap unlock in which the index is being redeemed.
    function test_approve_notWhileTheIndexIsMidTrade() public {
        _createDeal(500e6);
        Trader t = newTrader(10e6);
        buy(t, vault, 10e6);
        InsideUnlock x = new InsideUnlock(POOL_MANAGER);
        t.exec(vault, abi.encodeCall(IERC20.transfer, (address(x), 1)));
        voteDacProposal(h.approvalProposalId, true);

        vm.expectRevert(BnkrIndexLib.IndexUnsettled.selector);
        x.run(vault, address(dac), abi.encodeCall(dac.executeDACProposal, (h.approvalProposalId)));
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.PENDING));

        dac.executeDACProposal(h.approvalProposalId);
        assertEq(uint8(deal_.status()), uint8(BnkrIndexDealBase.Status.ACTIVE));
        assertEq(deal_.pendingInvestment(), 0, "invested in the approval");
        assertGt(deal_.investedShares(), 0);
    }
}
