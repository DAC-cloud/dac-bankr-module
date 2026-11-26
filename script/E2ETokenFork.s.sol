// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DACCell} from "dac-cloud/kernel/DACCell.sol";
import {DACFactory} from "dac-cloud/kernel/DACFactory.sol";
import {DealManager} from "dac-cloud/kernel/DealManager.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {IAgentToken} from "dac-cloud/interfaces/IAgentToken.sol";
import {ProposalParams, DealParams, ExistingDACConfig} from "dac-cloud/interfaces/Structs.sol";
import {GovernanceStrategyConfig} from "dac-cloud/interfaces/GovernanceStructs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {WrappedMainToken} from "dac-cloud/kernel/tokens/WrappedMainToken.sol";
import {ExistingTokenAssetController} from "dac-cloud/kernel/controllers/ExistingTokenAssetController.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {Deployers, BaseMainnet} from "./common/Deployers.sol";
import {BankrLaunch} from "./common/BankrLaunch.sol";
import {IIndexHook, IUniversalRouter, IPermit2Allowance, PoolKey} from "../src/bankr/IBankr.sol";
import {IDopplerFees, DopplerPool} from "../src/bankr/IDoppler.sol";
import {BankrTrade} from "../src/bankr/BankrTrade.sol";
import {
    BankrAddresses,
    TokenDealConfig,
    GovernanceTerms,
    TimeUnlockConfig,
    BnkrDealType,
    BnkrEvaluatorType
} from "../src/BnkrIndexTypes.sol";
import {BnkrTokenDeal} from "../src/deals/BnkrTokenDeal.sol";
import {BnkrFeeProxy} from "../src/token/BnkrFeeProxy.sol";
import {IndexHolderRewards} from "../src/rewards/IndexHolderRewards.sol";
import {evenUnlock} from "./common/TimeUnlock.sol";

/// @notice The token product as real transactions against a local anvil fork of
///         Base mainnet, in stages (run by script/e2e-token-fork.sh, which also
///         moves the clock and drives the CLI and the allocations API).
///
///         A creator makes a fee proxy and a token is launched to it, paired
///         with a live Bankr index. People trade it. The creator forms a DAC on
///         the token and names it on the proxy. An agent proposes the token
///         deal, the token's holders approve it, and from then on the trading
///         fees and the vested allocation belong to the DAC.
contract E2ETokenFork is Script, Deployers {
    // anvil's development accounts 0..5, derived from its well-known mnemonic
    string constant MNEMONIC = "test test test test test test test test test test test junk";
    uint256 immutable CREATOR_KEY = vm.deriveKey(MNEMONIC, 0);
    uint256 immutable AGENT_KEY = vm.deriveKey(MNEMONIC, 1);
    uint256 immutable MEMBER_KEY = vm.deriveKey(MNEMONIC, 2);
    uint256 immutable TRADER_KEY = vm.deriveKey(MNEMONIC, 3);
    uint256 immutable BANKR_KEY = vm.deriveKey(MNEMONIC, 4);

    string constant STATE = "deployments/e2e-token-fork.json";

    IERC20 constant USDC = IERC20(BaseMainnet.USDC);
    IDopplerFees constant FEES = IDopplerFees(BaseMainnet.DOPPLER_FEES);
    // A live crypto index, so the run does not depend on stock-market hours.
    address constant BBULL = 0x4dA646F0D27bEc4731e92429e5073E89C94585B4;

    uint256 constant SEED = 100_000_000e18; // the creator's tokens that start the treasury
    uint256 constant MEMBER_TOKENS = 300_000_000e18;
    uint256 constant MEMBER_WRAPS = 200_000_000e18;
    uint256 constant REWARDS = 60_000_000e18; // agents' rewards, reserved out of the treasury
    uint256 constant WARMUP = 60; // seconds a DAC proposal waits before the vote

    // Persisted between stages
    address coreModule;
    address dacFactory;
    address module;
    address proposalFactory;
    address proxy; // written by the shell script: the CLI creates it
    address token;
    address dac;
    address wrapped;
    address dealCell;
    address deal;
    uint256 dealId;
    uint256 addModuleId;
    uint256 mintAgentId;
    uint256 approvalId;

    BankrAddresses bankr;

    function setUp() public {
        bankr = BaseMainnet.bankr(address(0));
        if (vm.exists(STATE)) {
            string memory json = vm.readFile(STATE);
            coreModule = vm.parseJsonAddress(json, ".coreModule");
            dacFactory = vm.parseJsonAddress(json, ".dacFactory");
            module = vm.parseJsonAddress(json, ".module");
            proposalFactory = vm.parseJsonAddress(json, ".proposalFactory");
            proxy = vm.parseJsonAddress(json, ".proxy");
            token = vm.parseJsonAddress(json, ".token");
            dac = vm.parseJsonAddress(json, ".dac");
            wrapped = vm.parseJsonAddress(json, ".wrapped");
            dealCell = vm.parseJsonAddress(json, ".dealCell");
            deal = vm.parseJsonAddress(json, ".deal");
            dealId = vm.parseJsonUint(json, ".dealId");
            addModuleId = vm.parseJsonUint(json, ".addModuleId");
            mintAgentId = vm.parseJsonUint(json, ".mintAgentId");
            approvalId = vm.parseJsonUint(json, ".approvalId");
        }
    }

    function _save() internal {
        string memory o = "state";
        vm.serializeAddress(o, "coreModule", coreModule);
        vm.serializeAddress(o, "dacFactory", dacFactory);
        vm.serializeAddress(o, "module", module);
        vm.serializeAddress(o, "proposalFactory", proposalFactory);
        vm.serializeAddress(o, "proxy", proxy);
        vm.serializeAddress(o, "token", token);
        vm.serializeAddress(o, "dac", dac);
        vm.serializeAddress(o, "wrapped", wrapped);
        vm.serializeAddress(o, "dealCell", dealCell);
        vm.serializeAddress(o, "deal", deal);
        vm.serializeUint(o, "dealId", dealId);
        vm.serializeUint(o, "addModuleId", addModuleId);
        vm.serializeUint(o, "mintAgentId", mintAgentId);
        vm.writeJson(vm.serializeUint(o, "approvalId", approvalId), STATE);
    }

    /*//////////////////////////////////////////////////////////////
                                  STAGES
    //////////////////////////////////////////////////////////////*/

    /// The DAC kernel and the module. No DAC yet: it comes after the token.
    function stage1() external {
        vm.startBroadcast(CREATOR_KEY);
        Kernel memory k = deployKernel(BaseMainnet.PERMIT2);
        BnkrModule memory m = deployBnkrModule(address(k.coreModule));
        vm.stopBroadcast();

        coreModule = address(k.coreModule);
        dacFactory = address(k.dacFactory);
        module = address(m.module);
        proposalFactory = address(m.proposalFactory);
        _save();
    }

    /// A trader buys the index while its prices are fresh, and the token is
    /// launched the way Bankr launches one, naming the proxy as fee recipient.
    function stage2() external {
        vm.startBroadcast(TRADER_KEY);
        _approveRouter(address(USDC));
        (PoolKey memory indexPool,) = IIndexHook(bankr.hook).poolsOf(BBULL);
        BankrTrade.swapExactIn(
            IUniversalRouter(bankr.router), indexPool, address(USDC), 3_000e6, 0, block.timestamp + 1 hours
        );
        vm.stopBroadcast();

        vm.startBroadcast(BANKR_KEY);
        (token,,,,) =
            BankrLaunch.AIRLOCK.create(BankrLaunch.params("Community Token", "COMME", BBULL, proxy, "e2e-token"));
        vm.stopBroadcast();
        _save();
    }

    /// The launch protections have run out. People buy the token with the index;
    /// some of it ends up with the creator and with a holder who will vote.
    function stage3() external {
        vm.startBroadcast(TRADER_KEY);
        _approveRouter(BBULL);
        _approveRouter(token);
        uint256 indexHeld = IERC20(BBULL).balanceOf(vm.addr(TRADER_KEY));
        _swap(BBULL, indexHeld / 2);
        IERC20(token).transfer(vm.addr(CREATOR_KEY), SEED);
        IERC20(token).transfer(vm.addr(MEMBER_KEY), MEMBER_TOKENS);
        // And somebody sells, so fees accrue in the token as well.
        _swap(token, IERC20(token).balanceOf(vm.addr(TRADER_KEY)) / 10);
        vm.stopBroadcast();
    }

    /// The creator forms a DAC on the token itself; a holder wraps to vote.
    function stage4() external {
        ExistingDACConfig memory config = ExistingDACConfig({
            symbol: "COMME",
            name: "Community Token",
            description: "The token's holders run the BBULL index",
            underlyingToken: token,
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

        vm.startBroadcast(CREATOR_KEY);
        IERC20(token).approve(dacFactory, SEED);
        (dac, wrapped,) = DACFactory(dacFactory).deployExistingTokenDAC(abi.encode(config), "e2e-community");
        vm.stopBroadcast();

        vm.startBroadcast(MEMBER_KEY);
        IERC20(token).approve(wrapped, MEMBER_WRAPS);
        WrappedMainToken(wrapped).wrap(MEMBER_WRAPS);
        vm.stopBroadcast();
        _save();
    }

    /// The DAC is asked to approve the module and to admit an agent.
    function stage5() external {
        vm.startBroadcast(MEMBER_KEY);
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

    /// Both pass.
    function stage6() external {
        vm.startBroadcast(MEMBER_KEY);
        _voteAndExecuteDac(addModuleId);
        _voteAndExecuteDac(mintAgentId);
        vm.stopBroadcast();
    }

    /// The agent proposes the token deal: everything the proxy holds, a fifth of
    /// the fees to holders, and rewards for the agents that unlock over 60 days.
    function stage7() external {
        vm.startBroadcast(AGENT_KEY);
        vm.recordLogs();
        (dealId, dealCell, deal,) = DealManager(DACCell(dac).getDealManager()).createDealProposal(_dealParams());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 dealCreated = keccak256("DealCreated(address,uint256,uint256,address,bytes4,address,address)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == dealCreated) approvalId = uint256(logs[i].topics[3]);
        }
        IAgentToken(DACCell(dac).getAgentToken()).stakeToDeal(dealCell, 10_000);
        vm.stopBroadcast();
        _save();
    }

    /// The holders approve it. The approval itself takes the proxy over.
    function stage8() external {
        vm.startBroadcast(MEMBER_KEY);
        _voteAndExecuteDac(approvalId);
        vm.stopBroadcast();
    }

    /// More trading, both ways, now for the DAC's account.
    function stage9() external {
        vm.startBroadcast(TRADER_KEY);
        _swap(BBULL, IERC20(BBULL).balanceOf(vm.addr(TRADER_KEY)) / 2);
        _swap(token, IERC20(token).balanceOf(vm.addr(TRADER_KEY)) / 10);
        vm.stopBroadcast();
    }

    /// A month later: the agent has its unlocked rewards evaluated and claims them.
    function stage10() external {
        vm.startBroadcast(AGENT_KEY);
        DealManager(DACCell(dac).getDealManager()).evaluateDeal(dealId, 0);
        IDealCell(dealCell).claimMainToken(0);
        vm.stopBroadcast();
    }

    /// Two months in, every reward is unlocked and the kernel closes the deal.
    /// The kernel wants five million of gas in hand for the deal's close hook,
    /// whatever the hook then uses. A wallet's estimate finds that; forge sets a
    /// limit from the gas its simulation used, so this call names its own.
    function stage11() external {
        vm.startBroadcast(AGENT_KEY);
        DealManager(DACCell(dac).getDealManager()).evaluateDeal{gas: 7_000_000}(dealId, 0);
        vm.stopBroadcast();
        require(IDealCell(dealCell).isClosed(), "the deal should be closed");
    }

    /// Final state, read back from the chain.
    function verify() external view {
        BnkrTokenDeal d = BnkrTokenDeal(deal);
        IndexHolderRewards rewards = d.rewards();
        ExistingTokenAssetController treasury = ExistingTokenAssetController(DACCell(dac).getAssetController());
        address member = vm.addr(MEMBER_KEY);
        address agent = vm.addr(AGENT_KEY);
        bytes32 poolId = DopplerPool.id(_poolKey());
        uint256 vestedSoFar = BnkrFeeProxy(payable(proxy)).vestedForwarded(token);
        uint256 returnedWrapped = IDealCell(dealCell).getReturnedCapital(wrapped);

        // The deal ran with locked roles, was closed, and gave the proxy back to its creator.
        require(d.rolesLocked() && IDealCell(dealCell).isClosed(), "deal should be locked and closed");
        require(uint8(d.status()) == uint8(BnkrTokenDeal.Status.ENDED), "proxy not given back");
        require(!BnkrFeeProxy(payable(proxy)).attached(), "the proxy should have come back free of the takeover");
        require(
            BnkrFeeProxy(payable(proxy)).owner() == vm.addr(CREATOR_KEY), "the creator does not own the proxy again"
        );
        require(FEES.getShares(poolId, proxy) == 0.95e18, "proxy lost the fee share");
        require(d.mainTokenWrapsToken(), "the DAC's main token should wrap the token");

        // Fees and vested tokens reached the treasury, the token as main token.
        require(vestedSoFar > BankrLaunch.VESTED * 30 / 365, "vested tokens not collected");
        require(returnedWrapped > vestedSoFar, "treasury did not get fees and vesting");
        require(IDealCell(dealCell).getReturnedCapital(BBULL) > 0, "no index fees returned to the DAC");
        require(IERC20(token).balanceOf(address(treasury)) == 0, "raw token left in the treasury");
        require(IERC20(token).balanceOf(deal) + IERC20(BBULL).balanceOf(deal) == 0, "income stuck on the deal");

        // The holder wrapped two thirds of its tokens to vote and was still paid for all of them.
        require(rewards.epochCount() == 1, "no epoch published");
        require(
            rewards.claimed(1, member, token) && rewards.claimed(1, member, BBULL), "holder's allocation not claimed"
        );
        require(IERC20(BBULL).balanceOf(member) > 0, "holder received no index tokens");
        require(IERC20(token).balanceOf(member) > MEMBER_TOKENS - MEMBER_WRAPS, "holder received no tokens");
        require(WrappedMainToken(wrapped).balanceOf(member) == MEMBER_WRAPS, "holder's wrapped tokens moved");

        // The agent was paid out of the treasury, in the DAC's main token.
        require(WrappedMainToken(wrapped).balanceOf(agent) > 0, "agent received no reward");

        console2.log("token                         ", token);
        console2.log("fee proxy                     ", proxy);
        console2.log("community DAC                 ", dac);
        console2.log("token deal                    ", deal);
        console2.log("vested tokens collected       ", vestedSoFar);
        console2.log("main token returned to the DAC", returnedWrapped);
        console2.log("index tokens returned         ", IDealCell(dealCell).getReturnedCapital(BBULL));
        console2.log("treasury, main token          ", treasury.treasuryBalance(wrapped));
        console2.log("holder paid, index tokens     ", IERC20(BBULL).balanceOf(member));
        console2.log("holder paid, tokens           ", IERC20(token).balanceOf(member) - (MEMBER_TOKENS - MEMBER_WRAPS));
        console2.log("agent reward, main token      ", WrappedMainToken(wrapped).balanceOf(agent));
        console2.log("proxy back with its creator   ", BnkrFeeProxy(payable(proxy)).owner());
        console2.log("E2E OK");
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _poolKey() internal view returns (PoolKey memory key) {
        (,,,,, key,) = FEES.getState(token);
    }

    function _approveRouter(address asset) internal {
        IERC20(asset).approve(bankr.permit2, type(uint256).max);
        IPermit2Allowance(bankr.permit2).approve(asset, bankr.router, type(uint160).max, type(uint48).max);
    }

    /// @dev A trade on the token's own pool.
    function _swap(address tokenIn, uint256 amountIn) internal {
        BankrTrade.swapExactIn(
            IUniversalRouter(bankr.router), _poolKey(), tokenIn, uint128(amountIn), 0, block.timestamp + 1 hours
        );
    }

    function _voteAndExecuteDac(uint256 id) internal {
        IVoting(DACCell(dac).getProposalVoting(id)).vote(true);
        DACCell(dac).executeDACProposal(id);
    }

    function _dealParams() internal view returns (DealParams memory) {
        TokenDealConfig memory config = TokenDealConfig({
            token: token,
            proxy: proxy,
            index: BBULL,
            feeShare: 0.95e18,
            vestingRecipient: address(0),
            vestingLocked: BankrLaunch.VESTED,
            holderFeeShareBps: 2_000,
            claimDelay: 1 hours,
            // The proxy can never be handed to anybody else: it goes back to the
            // creator when the deal ends. With that, no proposal has to wait.
            governance: GovernanceTerms({executionDelay: 0, lockRoles: true})
        });

        return DealParams({
            dealKind: BnkrDealType.BNKR_TOKEN,
            name: "COMME income",
            description: "The token's trading fees and vested allocation, governed by its holders",
            linkHash: "",
            moduleFactory: module,
            governanceFactory: proposalFactory,
            dealTarget: address(0),
            proposer: vm.addr(AGENT_KEY),
            vetoEnabled: true,
            fundingToken: address(USDC),
            fundingAmount: 0,
            rewardsLimit: REWARDS,
            dealRewardPoolPercent: 25e16,
            approveDeadline: block.timestamp + 7 days,
            evaluationDeadline: block.timestamp + 60 days,
            dealDeadline: block.timestamp + 365 days,
            dealConfig: abi.encode(config),
            evaluatorSelector: BnkrEvaluatorType.TIME_UNLOCK,
            evaluatorConfig: abi.encode(
                // The deal's roles are locked: its evaluator says when it ends.
                evenUnlock(0, 60 days, 1e18, true)
            ),
            evaluatorModuleFactory: module,
            agentsLimit: 0,
            minimalStake: 0
        });
    }
}
