// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TokenFixture} from "./TokenFixture.sol";
import {DACCell} from "dac-cloud/kernel/DACCell.sol";
import {DealManager} from "dac-cloud/kernel/DealManager.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {DealParams, ProposalParams, ExistingDACConfig} from "dac-cloud/interfaces/Structs.sol";
import {GovernanceStrategyConfig} from "dac-cloud/interfaces/GovernanceStructs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {AgentToken} from "dac-cloud/kernel/tokens/AgentToken.sol";
import {WrappedMainToken} from "dac-cloud/kernel/tokens/WrappedMainToken.sol";
import {ExistingTokenAssetController} from "dac-cloud/kernel/controllers/ExistingTokenAssetController.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {TokenDealConfig, TimeUnlockConfig, BnkrEvaluatorType, BnkrProposalType} from "../../src/BnkrIndexTypes.sol";
import {BnkrTokenDeal} from "../../src/deals/BnkrTokenDeal.sol";
import {BnkrFeeProxy} from "../../src/token/BnkrFeeProxy.sol";
import {IndexHolderRewards} from "../../src/rewards/IndexHolderRewards.sol";
import {IDopplerToken, BankrLaunch} from "../../script/common/BankrLaunch.sol";
import {Merkle} from "../base/Merkle.sol";

/// @notice The product, start to finish, against live contracts: a creator
///         launches a token paired with an index, the token's community forms a
///         DAC on that very token, and the DAC takes over what the token earns.
///
///         Such a DAC cannot mint its main token: agent rewards are paid from
///         its treasury. The trading fees and the vested allocation are what
///         fills it.
contract TokenDacTest is TokenFixture {
    uint256 constant WARMUP = 1 hours;
    uint256 constant SEED = 100_000_000e18;
    uint256 constant REWARDS = 60_000_000e18;

    address member = makeAddr("member"); // a holder who wraps the token to vote
    address keeper = makeAddr("keeper");

    BnkrFeeProxy proxy;
    IDopplerToken token;
    address tokenAddr;
    uint256 indexHeld;

    // The community's DAC, whose main token is the launched token, wrapped.
    DACCell cdac;
    WrappedMainToken wrapped;
    AgentToken cAgentToken;
    DealManager cDealManager;
    ExistingTokenAssetController treasury;

    uint256 dealId;
    address dealCell;
    BnkrTokenDeal deal_;
    IndexHolderRewards rewards;
    uint256 approvalProposalId;

    function setUp() public {
        setUpModule();
        setUpTrader();

        // The creator: a proxy first, then the launch that names it.
        proxy = createProxy(creator);
        token = launchFor(address(proxy), "COMM");
        tokenAddr = address(token);
        indexHeld = buyIndex(2_000e6);
        skip(10 minutes);

        // People buy the token. Two of them matter here.
        trader.approveRouter(tokenAddr, PERMIT2, address(ROUTER));
        trader.swap(ROUTER, poolKey(tokenAddr), BBULL, uint128(indexHeld / 2), 0);
        indexHeld -= indexHeld / 2;
        vm.startPrank(address(trader));
        IERC20(tokenAddr).transfer(creator, SEED);
        IERC20(tokenAddr).transfer(member, 400_000_000e18);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                           THE COMMUNITY'S DAC
    //////////////////////////////////////////////////////////////*/

    /// @dev The kernel's existing-token flow, voted on-chain with the wrapped token.
    function _createCommunityDac() internal {
        ExistingDACConfig memory config = ExistingDACConfig({
            symbol: "COMM",
            name: "Community Token",
            description: "The token's holders run the BBULL index",
            underlyingToken: tokenAddr,
            treasurySeedAmount: SEED,
            governanceOracle: address(0),
            dividendsEnabled: false,
            governanceStrategy: GovernanceStrategyConfig({
                quorumPercent: MathLib.atScale(50),
                highQuorumPercent: MathLib.atScale(75),
                blockingPercent: MathLib.atScale(20),
                duration: 7 days,
                qualification: 0,
                executionValidityDuration: 1 days,
                oraclePublishDeadline: 0,
                fallbackWarmupDuration: WARMUP,
                fallbackDuration: 3 days,
                blockingOnAllProposals: false,
                blockingOnHighQuorum: true,
                oraclePrimaryEnabled: false,
                voteRetentionPercent: 0,
                voteLockDuration: 0
            })
        });

        vm.startPrank(creator);
        IERC20(tokenAddr).approve(address(dacFactory), SEED);
        (address dacAddr, address wrappedAddr, address agentAddr) =
            dacFactory.deployExistingTokenDAC(abi.encode(config), "community");
        vm.stopPrank();

        cdac = DACCell(dacAddr);
        wrapped = WrappedMainToken(wrappedAddr);
        cAgentToken = AgentToken(agentAddr);
        cDealManager = DealManager(cdac.getDealManager());
        treasury = ExistingTokenAssetController(cdac.getAssetController());

        // A holder wraps to vote.
        vm.startPrank(member);
        IERC20(tokenAddr).approve(wrappedAddr, 300_000_000e18);
        wrapped.wrap(300_000_000e18);
        vm.stopPrank();
        skip(1);
    }

    /// @dev With no oracle a proposal waits out a warm-up, then wrapped holders vote.
    function _vote(uint256 id) internal {
        skip(WARMUP + 1);
        address voting = cdac.getProposalVoting(id);
        vm.prank(member);
        IVoting(voting).vote(true);
    }

    function _voteAndExecute(uint256 id) internal {
        _vote(id);
        cdac.executeDACProposal(id);
    }

    function _pass(ProposalParams memory params) internal {
        vm.prank(member);
        uint256 id = cdac.createManagementProposal(params);
        _voteAndExecute(id);
    }

    function _setUpDacForDeals() internal {
        _createCommunityDac();
        _pass(ProposalParams({typ: DACManagementProposalType.ADD_MODULE, target: address(module), i: 0, data: ""}));
        _pass(
            ProposalParams({
                typ: DACManagementProposalType.MINT_AGENT_TOKENS, target: agent, i: bytes32(uint256(100_000)), data: ""
            })
        );
    }

    /// @dev The agent proposes the token deal. Its rewards come from the
    ///      treasury and unlock with time: all of them over 60 days.
    function _proposeDeal() internal {
        DealParams memory p = tokenDealParams(proxyLaunchConfig(tokenAddr, address(proxy)));
        p.rewardsLimit = REWARDS;
        p.evaluatorModuleFactory = address(module);
        p.evaluatorSelector = BnkrEvaluatorType.TIME_UNLOCK;
        p.evaluatorConfig = abi.encode(
            TimeUnlockConfig({start: 0, cliff: 0, duration: 60 days, rewardShare: 1e18, closeWhenDone: false})
        );

        vm.recordLogs();
        vm.prank(agent);
        address dealAddr;
        (dealId, dealCell, dealAddr,) = cDealManager.createDealProposal(p);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 dealCreated = keccak256("DealCreated(address,uint256,uint256,address,bytes4,address,address)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == dealCreated) approvalProposalId = uint256(logs[i].topics[3]);
        }
        deal_ = BnkrTokenDeal(dealAddr);
        rewards = deal_.rewards();

        vm.prank(agent);
        cAgentToken.stakeToDeal(dealCell, 10_000);
    }

    function _activeDeal() internal {
        _setUpDacForDeals();
        vm.prank(creator);
        proxy.allow(address(cdac));
        _proposeDeal();
        _voteAndExecute(approvalProposalId);
    }

    /*//////////////////////////////////////////////////////////////
                                  TESTS
    //////////////////////////////////////////////////////////////*/

    function test_dac_isCreatedOnTheToken() public {
        _createCommunityDac();

        assertEq(address(wrapped.underlying()), tokenAddr);
        assertEq(cdac.getMainToken(), address(wrapped));
        // The treasury starts with the seed, wrapped one to one.
        assertEq(treasury.treasuryBalance(address(wrapped)), SEED);
        assertEq(token.balanceOf(address(wrapped)), SEED + 300_000_000e18);
        // Votes come from wrapping; the treasury's own tokens do not vote.
        assertEq(wrapped.getVotes(member), 300_000_000e18);
        assertEq(treasury.totalReleasedVotable(), 300_000_000e18);
    }

    function test_lifecycle_communityTakesOverTheTokensIncome() public {
        // 1. Before the DAC exists, the creator is paid through the proxy.
        proxy.collect(tokenAddr);
        uint256 creatorIndex = bal(BBULL, creator);
        assertGt(creatorIndex, 0);

        // 2. The DAC is formed, approves the module and admits an agent.
        _setUpDacForDeals();

        // 3. The agent proposes the deal. The community votes yes, but the
        //    creator has not named this DAC yet, so it cannot go through.
        _proposeDeal();
        assertTrue(deal_.mainTokenWrapsToken());
        _vote(approvalProposalId);
        vm.expectRevert(BnkrFeeProxy.NotADealOfTheAllowedDac.selector);
        cdac.executeDACProposal(approvalProposalId);

        // 4. The creator names the DAC; the approval now takes the proxy over
        //    and reserves the agents' rewards out of the treasury.
        vm.prank(creator);
        proxy.allow(address(cdac));
        cdac.executeDACProposal(approvalProposalId);
        assertEq(proxy.owner(), address(deal_));
        assertEq(treasury.freeBalance(address(wrapped)), SEED - REWARDS);

        // 5. Trading fees. The holders' fifth stays in the token itself; the
        //    treasury's part of the token arrives wrapped, the index part in kind.
        uint256 indexIn = indexHeld / 2;
        tradeBothWays(tokenAddr, indexIn);
        vm.prank(keeper);
        deal_.claim();
        uint256 tokenToHolders = token.balanceOf(address(rewards));
        uint256 wrappedFees = treasury.treasuryBalance(address(wrapped)) - SEED;
        assertGt(tokenToHolders, 0);
        assertApproxEqAbs(wrappedFees, tokenToHolders * 4, 4);
        assertEq(token.balanceOf(address(treasury)), 0);
        assertApproxEqRel(
            treasury.treasuryBalance(BBULL) + bal(BBULL, address(rewards)), indexIn * 665 / 100_000, 0.1e18
        );
        assertEq(bal(BBULL, creator), creatorIndex);
        // The deal holds nothing afterwards, and never held a vote.
        assertEq(wrapped.balanceOf(address(deal_)), 0);
        assertEq(wrapped.getVotes(address(deal_)), 0);
        assertEq(wrapped.delegates(address(deal_)), address(0));

        // 6. The vested allocation: all of it into the treasury, as main token.
        vm.warp(token.vestingStart() + 30 days);
        deal_.claim();
        uint256 vested = BankrLaunch.VESTED * 30 / 365;
        assertEq(treasury.treasuryBalance(address(wrapped)), SEED + wrappedFees + vested);
        assertEq(treasury.freeBalance(address(wrapped)), SEED - REWARDS + wrappedFees + vested);
        assertEq(IDealCell(dealCell).getReturnedCapital(address(wrapped)), wrappedFees + vested);
        assertEq(token.balanceOf(address(rewards)), tokenToHolders);
        // The treasury's tokens stay out of the vote.
        assertEq(treasury.totalReleasedVotable(), 300_000_000e18);

        // 7. The agents' rewards are paid from that treasury. About half the
        //    60-day unlock has passed; a quarter of it is the holders' pool.
        vm.prank(agent);
        cDealManager.evaluateDeal(dealId, 0);
        uint256 unlocked = cDealManager.state(dealCell).rewardsUnlocked;
        assertApproxEqRel(unlocked, REWARDS / 2, 0.05e18);
        vm.prank(agent);
        IDealCell(dealCell).claimMainToken(0);
        assertApproxEqRel(wrapped.balanceOf(agent), unlocked * 3 / 4, 1e12);
        deal_.distributeRewardPool(0);
        assertApproxEqRel(rewards.budget(address(wrapped)), unlocked / 4, 1e12);

        // 8. An agent can turn the reward back into the token itself.
        uint256 reward = wrapped.balanceOf(agent);
        vm.prank(agent);
        wrapped.unwrap(reward);
        assertEq(token.balanceOf(agent), reward);
    }

    function test_holders_arePaidInTheTokenAndTheIndex() public {
        _activeDeal();
        tradeBothWays(tokenAddr, indexHeld / 2);
        deal_.claim();
        uint256 tokenBudget = rewards.budget(tokenAddr);
        uint256 indexBudget = rewards.budget(BBULL);

        skipBlocks(10);
        bytes32[] memory leaves = new bytes32[](2);
        leaves[0] = Merkle.leaf(member, tokenAddr, tokenBudget);
        leaves[1] = Merkle.leaf(member, BBULL, indexBudget);
        address[] memory tokens = new address[](2);
        tokens[0] = tokenAddr;
        tokens[1] = BBULL;
        uint256[] memory totals = new uint256[](2);
        totals[0] = tokenBudget;
        totals[1] = indexBudget;

        uint64 from = rewards.nextFromBlock();
        vm.prank(agent);
        uint256 proposalId = Deal(address(deal_))
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.PUBLISH_EPOCH,
                    target: address(0),
                    i: 0,
                    data: abi.encode(
                        Merkle.root(leaves), from, uint64(block.number - 1), tokens, totals, "ipfs://allocations"
                    )
                })
            );
        skip(1);
        address voting = Deal(address(deal_)).getProposal(proposalId);
        vm.prank(agent);
        IVoting(voting).vote(true);
        Deal(address(deal_)).executeStakedAgentProposal(proposalId);

        skip(1 days + 1);
        uint256 held = token.balanceOf(member);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](2);
        claims[0] = IndexHolderRewards.Claim(1, member, tokenAddr, tokenBudget, Merkle.proof(leaves, 0));
        claims[1] = IndexHolderRewards.Claim(1, member, BBULL, indexBudget, Merkle.proof(leaves, 1));
        vm.prank(keeper);
        rewards.claim(claims);
        assertEq(token.balanceOf(member) - held, tokenBudget);
        assertEq(bal(BBULL, member), indexBudget);
    }

    function test_rewards_cannotExceedWhatTheTreasuryHolds() public {
        _setUpDacForDeals();
        vm.prank(creator);
        proxy.allow(address(cdac));

        // More than the seed: a DAC on an existing token cannot mint the difference.
        DealParams memory p = tokenDealParams(proxyLaunchConfig(tokenAddr, address(proxy)));
        p.rewardsLimit = SEED + 1;
        vm.recordLogs();
        vm.prank(agent);
        (, address cell,,) = cDealManager.createDealProposal(p);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 dealCreated = keccak256("DealCreated(address,uint256,uint256,address,bytes4,address,address)");
        uint256 approval;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == dealCreated) approval = uint256(logs[i].topics[3]);
        }
        vm.prank(agent);
        cAgentToken.stakeToDeal(cell, 10_000);

        _vote(approval);
        vm.expectRevert();
        cdac.executeDACProposal(approval);
        assertEq(proxy.owner(), creator);
    }
}
