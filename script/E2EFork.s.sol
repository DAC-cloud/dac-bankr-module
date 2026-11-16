// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DACCell} from "dac-cloud/kernel/DACCell.sol";
import {DACFactory} from "dac-cloud/kernel/DACFactory.sol";
import {DealManager} from "dac-cloud/kernel/DealManager.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {IVotes} from "dac-cloud/lib/IVotes.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IAgentToken} from "dac-cloud/interfaces/IAgentToken.sol";
import {DACConfig, CapitalCall, ProposalParams, DealParams} from "dac-cloud/interfaces/Structs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {CoreEvaluatorType} from "dac-cloud/modules/core/CoreModuleDeals.sol";
import {RevenueBasedEvaluator} from "dac-cloud/modules/core/evaluators/RevenueBasedEvaluator.sol";
import {RevenueSchedule} from "dac-cloud/modules/core/interfaces/Structs.sol";
import {Deployers, BaseMainnet} from "./common/Deployers.sol";
import {
    IIndexFactory,
    IRebalancer,
    IFeeSplitter,
    IIndexHook,
    IUniversalRouter,
    IPermit2Allowance,
    CreateParams,
    ModeConfig,
    Target,
    PoolKey
} from "../src/bankr/IBankr.sol";
import {BankrTrade} from "../src/bankr/BankrTrade.sol";
import {
    BankrAddresses,
    AttachConfig,
    RewardsConfig,
    GovernanceTerms,
    BnkrDealType,
    BnkrProposalType,
    BnkrDealMessage
} from "../src/BnkrIndexTypes.sol";
import {BnkrIndexManagerDeal} from "../src/deals/BnkrIndexManagerDeal.sol";
import {BnkrIndexDealBase} from "../src/deals/BnkrIndexDealBase.sol";
import {IndexHolderRewards} from "../src/rewards/IndexHolderRewards.sol";

/// @notice The whole story as real transactions against a local anvil fork of
///         Base mainnet, in stages (run by script/e2e-fork.sh, which advances the
///         clock between them: a vote needs a later timestamp than its proposal).
///
///         Kernel and module are deployed, a DAC is founded, a founder creates a
///         stock index in Bankr's own flow and hands it to a manager deal, the DAC
///         activates the deal, the public trades, fees flow, the agents propose a
///         stock swap and the DAC cancels it by message. The script then hands
///         over to the CLI and the allocations API, which build, publish and
///         claim a holder-rewards epoch; `verify` reads the end state back.
contract E2EFork is Script, Deployers {
    // anvil's development accounts 0..3, derived from its well-known mnemonic
    string constant MNEMONIC = "test test test test test test test test test test test junk";
    uint256 immutable FOUNDER_KEY = vm.deriveKey(MNEMONIC, 0);
    uint256 immutable AGENT_KEY = vm.deriveKey(MNEMONIC, 1);
    uint256 immutable OWNER_KEY = vm.deriveKey(MNEMONIC, 2);
    uint256 immutable TRADER_KEY = vm.deriveKey(MNEMONIC, 3);

    string constant STATE = "deployments/e2e-fork.json";

    IERC20 constant USDC = IERC20(BaseMainnet.USDC);
    address constant NVDA = 0xb20000000000000000000078ee7ce2fE4908108C;
    address constant AMZN = 0xb200000000000000000000d9192b6B456483C2E8;
    address constant MSFT = 0xB200000000000000000000Ab99cFa739E253872B;
    address constant GOOGL = 0xb2000000000000000000002D0BA3164cc74f58B7;
    address constant META = 0xb2000000000000000000008bC8786B856E61707C;
    address constant AAPL = 0xb200000000000000000000C2e324d24d7eEcd1fb;

    uint256 constant FOUNDER_COMMITMENT = 2_000e6;
    uint64 constant EXECUTION_DELAY = 6 hours; // how long handing a role to somebody else waits
    uint256 constant DEAL_FUNDING = 500e6;

    // Persisted between stages
    address coreModule;
    address dacFactory;
    address module;
    address proposalFactory;
    address dac;
    address vault;
    address dealCell;
    address deal;
    uint256 dealId;
    uint256 addModuleId;
    uint256 mintAgentId;
    uint256 approvalId;
    uint256 rebalanceId;
    uint256 messageId;

    BankrAddresses bankr;

    function setUp() public {
        bankr = BaseMainnet.bankr(address(0));
        if (vm.exists(STATE)) {
            string memory json = vm.readFile(STATE);
            coreModule = vm.parseJsonAddress(json, ".coreModule");
            dacFactory = vm.parseJsonAddress(json, ".dacFactory");
            module = vm.parseJsonAddress(json, ".module");
            proposalFactory = vm.parseJsonAddress(json, ".proposalFactory");
            dac = vm.parseJsonAddress(json, ".dac");
            vault = vm.parseJsonAddress(json, ".vault");
            dealCell = vm.parseJsonAddress(json, ".dealCell");
            deal = vm.parseJsonAddress(json, ".deal");
            dealId = vm.parseJsonUint(json, ".dealId");
            addModuleId = vm.parseJsonUint(json, ".addModuleId");
            mintAgentId = vm.parseJsonUint(json, ".mintAgentId");
            approvalId = vm.parseJsonUint(json, ".approvalId");
            rebalanceId = vm.parseJsonUint(json, ".rebalanceId");
            messageId = vm.parseJsonUint(json, ".messageId");
        }
    }

    function _save() internal {
        string memory o = "state";
        vm.serializeAddress(o, "coreModule", coreModule);
        vm.serializeAddress(o, "dacFactory", dacFactory);
        vm.serializeAddress(o, "module", module);
        vm.serializeAddress(o, "proposalFactory", proposalFactory);
        vm.serializeAddress(o, "dac", dac);
        vm.serializeAddress(o, "vault", vault);
        vm.serializeAddress(o, "dealCell", dealCell);
        vm.serializeAddress(o, "deal", deal);
        vm.serializeUint(o, "dealId", dealId);
        vm.serializeUint(o, "addModuleId", addModuleId);
        vm.serializeUint(o, "mintAgentId", mintAgentId);
        vm.serializeUint(o, "approvalId", approvalId);
        vm.serializeUint(o, "rebalanceId", rebalanceId);
        vm.writeJson(vm.serializeUint(o, "messageId", messageId), STATE);
    }

    /*//////////////////////////////////////////////////////////////
                                  STAGES
    //////////////////////////////////////////////////////////////*/

    /// Kernel, module and a DAC whose treasury holds real USDC.
    function stage1() external {
        address founder = vm.addr(FOUNDER_KEY);
        vm.startBroadcast(FOUNDER_KEY);

        Kernel memory k = deployKernel(BaseMainnet.PERMIT2);
        BnkrModule memory m = deployBnkrModule(address(k.coreModule));

        (address dacAddr, address mainToken,) = k.dacFactory
            .deployDAC(
                DACConfig({
                    symbol: "DAC",
                    name: "Index DAC",
                    description: "DAC that governs Bankr indexes",
                    mainTokenMaxSupply: 1_000_000_000e18,
                    defaultQuorum: MathLib.atScale(50),
                    founder: founder,
                    founderAllocation: 200_000_000e18,
                    treasuryToken: address(USDC),
                    founderCommitment: FOUNDER_COMMITMENT,
                    dividendsEnabled: false
                }),
                "e2e-index-dac",
                address(0)
            );
        USDC.approve(DACCell(dacAddr).getAssetController(), FOUNDER_COMMITMENT);
        DACCell(dacAddr)
            .fulfillCapitalCall(
                CapitalCall({
                    treasuryToken: address(USDC),
                    nonce: 0,
                    tokenRecipient: founder,
                    tokenAmount: 200_000_000e18,
                    cashAmount: FOUNDER_COMMITMENT
                })
            );
        IVotes(mainToken).delegate(founder);
        vm.stopBroadcast();

        coreModule = address(k.coreModule);
        dacFactory = address(k.dacFactory);
        module = address(m.module);
        proposalFactory = address(m.proposalFactory);
        dac = dacAddr;
        _save();
    }

    /// The DAC is asked to approve the module and to admit an agent.
    function stage2() external {
        vm.startBroadcast(FOUNDER_KEY);
        addModuleId = DACCell(dac)
            .createManagementProposal(
                ProposalParams({typ: DACManagementProposalType.ADD_MODULE, target: module, i: 0, data: ""})
            );
        mintAgentId = DACCell(dac)
            .createManagementProposal(
                ProposalParams({
                    typ: DACManagementProposalType.MINT_AGENT_TOKENS,
                    target: vm.addr(AGENT_KEY),
                    i: bytes32(uint256(100_000)),
                    data: ""
                })
            );
        vm.stopBroadcast();
        _save();
    }

    /// Both pass. A founder creates a stock index the usual way; the agent opens a
    /// manager deal for it; the founder offers the roles.
    function stage3() external {
        vm.startBroadcast(FOUNDER_KEY);
        _voteAndExecuteDac(addModuleId);
        _voteAndExecuteDac(mintAgentId);
        vm.stopBroadcast();

        vm.startBroadcast(OWNER_KEY);
        (address[] memory components, uint16[] memory weights) = _basket();
        USDC.approve(bankr.factory, 151_500_324);
        vault = IIndexFactory(bankr.factory)
            .createIndex(
                CreateParams({
                    name: "DAC Stocks Index (fork)",
                    symbol: "DACXE",
                    components: components,
                    weightsBps: weights,
                    rebalance: ModeConfig({mode: 1, rule: 0, driftBps: 0}),
                    rebalancer: address(0),
                    feeRecipient: address(0),
                    payToken: address(USDC),
                    deadMintAmount: 1_500_324,
                    creatorBuyAmount: 150e6,
                    creatorBuyMinShares: 98e18,
                    salt: "e2e-fork",
                    feeBps: 50,
                    holderShareBps: 0
                })
            );
        vm.stopBroadcast();

        vm.startBroadcast(AGENT_KEY);
        vm.recordLogs();
        (dealId, dealCell, deal,) =
            DealManager(DACCell(dac).getDealManager()).createDealProposal(_dealParams(components));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 dealCreated = keccak256("DealCreated(address,uint256,uint256,address,bytes4,address,address)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == dealCreated) approvalId = uint256(logs[i].topics[3]);
        }
        IAgentToken(DACCell(dac).getAgentToken()).stakeToDeal(dealCell, 10_000);
        vm.stopBroadcast();

        vm.startBroadcast(OWNER_KEY);
        IRebalancer(bankr.rebalancer).transferRebalancer(vault, deal);
        IFeeSplitter(bankr.feeSplitter).setCreatorRecipient(vault, deal);
        vm.stopBroadcast();
        _save();
    }

    /// The DAC activates the deal, which takes the role and invests its funding.
    /// The public buys and simply holds, fees are collected, and the agent
    /// proposes a stock swap.
    function stage4() external {
        vm.startBroadcast(FOUNDER_KEY);
        _voteAndExecuteDac(approvalId);
        vm.stopBroadcast();

        vm.startBroadcast(TRADER_KEY);
        USDC.approve(bankr.permit2, type(uint256).max);
        IPermit2Allowance(bankr.permit2).approve(address(USDC), bankr.router, type(uint160).max, type(uint48).max);
        (PoolKey memory key,) = IIndexHook(bankr.hook).poolsOf(vault);
        BankrTrade.swapExactIn(
            IUniversalRouter(bankr.router), key, address(USDC), 5_000e6, 0, block.timestamp + 1 hours
        );

        BnkrIndexDealBase(deal).claimFees();
        vm.stopBroadcast();

        vm.startBroadcast(AGENT_KEY);
        rebalanceId = Deal(deal)
            .createStakedAgentProposal(
                ProposalParams({
                    typ: BnkrProposalType.PROPOSE_REBALANCE, target: address(0), i: 0, data: abi.encode(_swapTargets())
                })
            );
        vm.stopBroadcast();
        _save();
    }

    /// The agents pass the swap; Bankr starts its 48-hour notice. Main-token
    /// holders decide to stop it.
    function stage5() external {
        vm.startBroadcast(AGENT_KEY);
        IVoting(Deal(deal).getProposal(rebalanceId)).vote(true);
        Deal(deal).executeStakedAgentProposal(rebalanceId);
        vm.stopBroadcast();

        vm.startBroadcast(FOUNDER_KEY);
        messageId = DACCell(dac)
            .createManagementProposal(
                ProposalParams({
                    typ: DACManagementProposalType.DEAL_MESSAGE,
                    target: address(0),
                    i: 0,
                    data: abi.encode(dealId, BnkrDealMessage.CANCEL_PLAN, bytes(""))
                })
            );
        vm.stopBroadcast();
        _save();
    }

    /// Reads the state after stage 5: the plan is in notice.
    function check5() external view {
        require(IRebalancer(bankr.rebalancer).planOf(vault).status == 1, "plan should be in notice");
        console2.log("plan in notice, starts at", IRebalancer(bankr.rebalancer).planOf(vault).startAt);
    }

    /// The DAC's message cancels the plan.
    function stage6() external {
        vm.startBroadcast(FOUNDER_KEY);
        _voteAndExecuteDac(messageId);
        vm.stopBroadcast();
    }

    /// Final state, read back from the chain, after the CLI published an epoch
    /// and a keeper claimed it for the holder.
    function verify() external view {
        BnkrIndexDealBase d = BnkrIndexDealBase(deal);
        IndexHolderRewards rewards = d.rewards();
        address trader = vm.addr(TRADER_KEY);
        uint256 returned = IDealCell(dealCell).getReturnedCapital(address(USDC));

        require(uint8(d.status()) == uint8(BnkrIndexDealBase.Status.ACTIVE), "deal not active");
        require(IRebalancer(bankr.rebalancer).rebalancerOf(vault) == deal, "deal is not the rebalancer");
        require(IFeeSplitter(bankr.feeSplitter).creatorRecipientOf(vault) == deal, "deal is not the fee recipient");
        require(d.investedShares() > 0 && d.pendingInvestment() == 0, "funding not invested");
        require(returned > 0, "no fees returned to the DAC");
        require(IRebalancer(bankr.rebalancer).planOf(vault).status == 6, "plan not cancelled");

        // The holder never staked or signed anything: the index token is still in
        // its wallet, and the reward arrived there.
        require(rewards.epochCount() == 1, "no epoch published");
        require(rewards.claimed(1, trader, address(USDC)), "holder's allocation not claimed");
        require(IERC20(vault).balanceOf(trader) > 3_000e18, "holder no longer holds the index");
        require(USDC.balanceOf(trader) > 0, "holder received nothing");

        console2.log("index vault              ", vault);
        console2.log("manager deal             ", deal);
        console2.log("holder rewards           ", address(rewards));
        console2.log("DAC shares in the index  ", d.investedShares());
        console2.log("USDC fees to treasury    ", returned);
        console2.log("USDC set aside in epoch 1", rewards.epochTotal(1, address(USDC)));
        console2.log("USDC paid to the holder  ", USDC.balanceOf(trader));
        console2.log("index shares the holder still holds", IERC20(vault).balanceOf(trader));
        console2.log("E2E OK");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _voteAndExecuteDac(uint256 id) internal {
        IVoting(DACCell(dac).getProposalVoting(id)).vote(true);
        DACCell(dac).executeDACProposal(id);
    }

    function _basket() internal pure returns (address[] memory components, uint16[] memory weights) {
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

    function _swapTargets() internal pure returns (Target[] memory targets) {
        targets = new Target[](5);
        targets[0] = Target({token: NVDA, weightBps: 2500});
        targets[1] = Target({token: AMZN, weightBps: 2000});
        targets[2] = Target({token: MSFT, weightBps: 2000});
        targets[3] = Target({token: GOOGL, weightBps: 2000});
        targets[4] = Target({token: AAPL, weightBps: 1500});
    }

    function _dealParams(address[] memory components) internal view returns (DealParams memory) {
        RevenueSchedule memory schedule = RevenueSchedule({
            token: address(USDC),
            duration: 30 days,
            revenueProjectionMode: 0,
            revenueProjection: 20e6,
            curveCoeffs: new int256[](2),
            requirementCurveCoeffs: new int256[](1),
            maxCycleUnlockPercent: 10e16,
            minCycleRevenuePercent: 0,
            graceCycles: 0,
            penaltyPerMiss: 0,
            evaluationStart: 0,
            autoClose: false,
            excludePrincipal: false
        });
        schedule.curveCoeffs[1] = 1e18;
        schedule.requirementCurveCoeffs[0] = 1e18;

        AttachConfig memory attach = AttachConfig({
            vault: vault,
            currentRebalancer: vm.addr(OWNER_KEY),
            requireFeeRecipient: true,
            expectedFeeBps: 50,
            expectedCreatorShareBps: 6000,
            expectedComponents: components,
            rewards: RewardsConfig({holderFeeShareBps: 2_000, investToleranceBps: 200, claimDelay: 1 hours}),
            governance: GovernanceTerms({executionDelay: EXECUTION_DELAY, lockRoles: false})
        });

        return DealParams({
            dealKind: BnkrDealType.BNKR_INDEX_MANAGER,
            name: "DACX index",
            description: "DAC-governed Bankr stock index",
            linkHash: "",
            moduleFactory: module,
            governanceFactory: proposalFactory,
            dealTarget: address(0),
            proposer: vm.addr(AGENT_KEY),
            vetoEnabled: true,
            fundingToken: address(USDC),
            fundingAmount: DEAL_FUNDING,
            rewardsLimit: 1_000_000e18,
            dealRewardPoolPercent: 25e16,
            approveDeadline: block.timestamp + 7 days,
            evaluationDeadline: block.timestamp + 60 days,
            dealDeadline: block.timestamp + 365 days,
            dealConfig: abi.encode(attach),
            evaluatorSelector: CoreEvaluatorType.REVENUE_EVALUATOR,
            evaluatorConfig: abi.encode(
                RevenueBasedEvaluator.Config({rewardShare: MathLib.atScale(90), schedule: schedule})
            ),
            evaluatorModuleFactory: coreModule,
            agentsLimit: 0,
            minimalStake: 0
        });
    }
}
