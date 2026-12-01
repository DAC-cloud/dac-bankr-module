// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseFork, Trader} from "./BaseFork.sol";
import {DacFixture} from "../base/DacFixture.sol";
import {BaseMainnet} from "../../script/common/Deployers.sol";
import {DealParams, ProposalParams} from "dac-cloud/interfaces/Structs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {CoreEvaluatorType} from "dac-cloud/modules/core/CoreModuleDeals.sol";
import {RevenueBasedEvaluator} from "dac-cloud/modules/core/evaluators/RevenueBasedEvaluator.sol";
import {RevenueSchedule} from "dac-cloud/modules/core/interfaces/Structs.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {CreateParams, ModeConfig, Target} from "../../src/bankr/IBankr.sol";
import {
    BankrAddresses,
    RewardsConfig,
    GovernanceTerms,
    AttachConfig,
    CreateConfig,
    BnkrDealType,
    BnkrProposalType
} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexModuleFactory} from "../../src/BnkrIndexModuleFactory.sol";
import {BnkrIndexProposalFactory} from "../../src/governance/BnkrIndexProposalFactory.sol";
import {BnkrIndexDealBase} from "../../src/deals/BnkrIndexDealBase.sol";
import {BnkrRewardsDealBase} from "../../src/deals/BnkrRewardsDealBase.sol";
import {BnkrIndexDeal} from "../../src/deals/BnkrIndexDeal.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {IndexHolderRewards, IndexHolderRewardsFactory} from "../../src/rewards/IndexHolderRewards.sol";

/// @notice Base mainnet fork with the DAC kernel, one DAC whose treasury holds
///         real USDC, and the Bankr index module approved in it.
abstract contract BnkrFixture is BaseFork, DacFixture {
    BnkrIndexModuleFactory internal module;
    BnkrIndexProposalFactory internal proposalFactory;

    address internal agent = makeAddr("agent");

    uint256 internal constant REWARDS_LIMIT = 1_000_000e18;
    uint64 internal constant EXECUTION_DELAY = 1 hours; // how long handing a role on waits in these tests
    uint256 internal constant POOL_PERCENT = 25e16; // 25% of every unlock goes to index holders
    uint256 internal constant REVENUE_PROJECTION = 20e6; // USDC of fees expected per 30-day cycle
    uint256 internal constant CYCLE_UNLOCK = 10e16; // a cycle on target unlocks 10% of the rewards

    function setUpModule() internal {
        forkBase();
        fundUsdc(founder, FOUNDER_COMMITMENT);
        deployDac(address(USDC), PERMIT2);
        // Every fork suite runs on the kernel deployed on Base, never on one of its own.
        require(address(dacFactory) == BaseMainnet.DAC_FACTORY, "not the deployed DAC kernel");

        BnkrModule memory m = deployBnkrModule(address(coreModule));
        module = m.module;
        proposalFactory = m.proposalFactory;

        approveModule(address(module));
        onboardAgent(agent, 100_000);
    }

    /*//////////////////////////////////////////////////////////////
                               DEAL PARAMS
    //////////////////////////////////////////////////////////////*/

    function defaultRewards() internal pure returns (RewardsConfig memory) {
        return RewardsConfig({holderFeeShareBps: 2_000, investToleranceBps: 200, claimDelay: 1 days});
    }

    function defaultGovernance() internal pure returns (GovernanceTerms memory) {
        return GovernanceTerms({executionDelay: EXECUTION_DELAY, lockRoles: false});
    }

    /// @dev With locked roles no proposal waits, so the delay says nothing.
    function lockedGovernance() internal pure returns (GovernanceTerms memory) {
        return GovernanceTerms({executionDelay: 0, lockRoles: true});
    }

    /// @dev Only a proposal that hands a role to somebody else waits.
    function executionDelayOf(address dealAddr, bytes4 typ) internal view override returns (uint256) {
        bool waits = typ == BnkrProposalType.SET_FEE_RECIPIENT || typ == BnkrProposalType.TRANSFER_REBALANCER
            || typ == BnkrProposalType.TRANSFER_PROXY;
        return waits ? BnkrRewardsDealBase(dealAddr).executionDelay() : 0;
    }

    /// @dev Core revenue evaluator on returned USDC fees, with a fixed projection:
    ///      the deal may hold no capital at all, so nothing can be derived from it.
    function revenueEvaluatorConfig() internal pure returns (bytes memory) {
        RevenueSchedule memory schedule = RevenueSchedule({
            token: address(USDC),
            duration: 30 days,
            revenueProjectionMode: 0,
            revenueProjection: REVENUE_PROJECTION,
            curveCoeffs: new int256[](2),
            requirementCurveCoeffs: new int256[](1),
            maxCycleUnlockPercent: CYCLE_UNLOCK,
            minCycleRevenuePercent: 0,
            graceCycles: 0,
            penaltyPerMiss: 0,
            evaluationStart: 0,
            autoClose: false,
            excludePrincipal: false
        });
        schedule.curveCoeffs[1] = 1e18; // unlock in proportion to revenue against the projection
        schedule.requirementCurveCoeffs[0] = 1e18;
        return abi.encode(RevenueBasedEvaluator.Config({rewardShare: MathLib.atScale(90), schedule: schedule}));
    }

    function dealParams(bytes4 kind, bytes memory dealConfig, uint256 funding)
        internal
        view
        returns (DealParams memory)
    {
        return DealParams({
            dealKind: kind,
            name: "Index deal",
            description: "DAC-governed Bankr index",
            linkHash: "",
            moduleFactory: address(module),
            governanceFactory: address(proposalFactory),
            dealTarget: address(0),
            proposer: agent,
            vetoEnabled: true,
            fundingToken: address(USDC),
            fundingAmount: funding,
            rewardsLimit: REWARDS_LIMIT,
            dealRewardPoolPercent: POOL_PERCENT,
            approveDeadline: block.timestamp + 7 days,
            evaluationDeadline: block.timestamp + 60 days,
            dealDeadline: block.timestamp + 365 days,
            dealConfig: dealConfig,
            evaluatorSelector: CoreEvaluatorType.REVENUE_EVALUATOR,
            evaluatorConfig: revenueEvaluatorConfig(),
            evaluatorModuleFactory: address(coreModule),
            agentsLimit: 0,
            minimalStake: 0
        });
    }

    /*//////////////////////////////////////////////////////////////
                                 INDEXES
    //////////////////////////////////////////////////////////////*/

    function stockBasket() internal pure returns (address[] memory components, uint16[] memory weights) {
        components = new address[](5);
        components[0] = NVDA;
        components[1] = AMZN;
        components[2] = MSFT;
        components[3] = GOOGL;
        components[4] = META;
        weights = new uint16[](5);
        weights[0] = 2500;
        weights[1] = 2000;
        weights[2] = 2000;
        weights[3] = 2000;
        weights[4] = 1500;
    }

    /// @dev META out, AAPL in: a 15% swap.
    function stockSwapTargets() internal pure returns (Target[] memory targets) {
        targets = new Target[](5);
        targets[0] = Target({token: NVDA, weightBps: 2500});
        targets[1] = Target({token: AMZN, weightBps: 2000});
        targets[2] = Target({token: MSFT, weightBps: 2000});
        targets[3] = Target({token: GOOGL, weightBps: 2000});
        targets[4] = Target({token: AAPL, weightBps: 1500});
    }

    /// @dev What a founder does in Bankr's own flow: a Manual stock index with a
    ///      150 USDC seed buy, 0.5% fee, no Bankr-native holder share.
    function createStockIndexAs(address owner, string memory symbol) internal returns (address vault) {
        (address[] memory components, uint16[] memory weights) = stockBasket();
        fundUsdc(owner, 151_500_324);
        vm.startPrank(owner);
        USDC.approve(address(FACTORY), 151_500_324);
        vault = FACTORY.createIndex(
            CreateParams({
                name: "DAC Stocks Index",
                symbol: symbol,
                components: components,
                weightsBps: weights,
                rebalance: ModeConfig({mode: 1, rule: 0, driftBps: 0}),
                rebalancer: address(0),
                feeRecipient: address(0),
                payToken: address(USDC),
                deadMintAmount: 1_500_324,
                creatorBuyAmount: 150e6,
                creatorBuyMinShares: 98e18,
                salt: keccak256(bytes(symbol)),
                feeBps: 50,
                holderShareBps: 0
            })
        );
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function agentVoters() internal view returns (address[] memory voters) {
        voters = new address[](1);
        voters[0] = agent;
    }

    /// @dev The agent is the only staker, so its vote alone carries any quorum.
    function passAgentProposal(address dealAddr, ProposalParams memory params) internal returns (uint256) {
        return passDealProposal(dealAddr, agent, agentVoters(), params);
    }

    function sendDacMessage(uint256 dealId, bytes4 kind, bytes memory data) internal returns (uint256) {
        return passDacProposal(
            ProposalParams({
                typ: DACManagementProposalType.DEAL_MESSAGE,
                target: address(0),
                i: 0,
                data: abi.encode(dealId, kind, data)
            })
        );
    }

    /// @dev `PUBLISH_EPOCH` for a single reward token, covering every finished block.
    function publishEpochParams(IndexHolderRewards r, bytes32 root, address token, uint256 total)
        internal
        view
        returns (ProposalParams memory)
    {
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory totals = new uint256[](1);
        totals[0] = total;
        return ProposalParams({
            typ: BnkrProposalType.PUBLISH_EPOCH,
            target: address(0),
            i: 0,
            data: abi.encode(root, r.nextFromBlock(), uint64(block.number - 1), tokens, totals, "ipfs://allocations")
        });
    }

    /// @dev Time passes on the chain: both the clock and the block number move.
    function skipBlocks(uint256 blocks) internal {
        vm.roll(block.number + blocks);
        vm.warp(block.timestamp + blocks * 2);
    }
}
