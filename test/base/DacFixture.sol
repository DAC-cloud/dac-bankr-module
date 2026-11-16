// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DACCell} from "dac-cloud/kernel/DACCell.sol";
import {DACFactory} from "dac-cloud/kernel/DACFactory.sol";
import {Deal} from "dac-cloud/kernel/Deal.sol";
import {DealManager} from "dac-cloud/kernel/DealManager.sol";
import {IVoting} from "dac-cloud/interfaces/IVoting.sol";
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {DACConfig, CapitalCall, ProposalParams, DealParams} from "dac-cloud/interfaces/Structs.sol";
import {MathLib} from "dac-cloud/kernel/libraries/MathLib.sol";
import {CoreModuleFactory} from "dac-cloud/modules/core/CoreModuleFactory.sol";
import {
    CoreManagementProposalFactory
} from "dac-cloud/modules/core/governance/factories/CoreDealManagementProposalFactory.sol";
import {DACManagementProposalType} from "dac-cloud/kernel/governance/DACManagementProposals.sol";
import {MainToken} from "dac-cloud/kernel/tokens/MainToken.sol";
import {AgentToken} from "dac-cloud/kernel/tokens/AgentToken.sol";
import {StakedAgent} from "dac-cloud/kernel/tokens/StakedAgent.sol";
import {Deployers} from "../../script/common/Deployers.sol";

/// @notice Deploys the DAC kernel and core module, then one native DAC whose
///         treasury token is whatever the test supplies (real USDC on a fork).
///         Mirrors the kernel repo's DACTestBase, with governance helpers.
abstract contract DacFixture is Test, Deployers {
    CoreModuleFactory internal coreModule;
    CoreManagementProposalFactory internal coreDealGovernanceFactory;
    DACFactory internal dacFactory;

    DACCell internal dac;
    MainToken internal mainToken;
    AgentToken internal agentToken;
    DealManager internal dealManager;

    address internal founder = makeAddr("founder");

    uint256 internal constant FOUNDER_ALLOCATION = 200_000_000e18;
    uint256 internal constant FOUNDER_COMMITMENT = 20_000e6;

    struct DealHandle {
        uint256 dealId;
        address dealCell;
        address dealAddr;
        address evaluatorAddr;
        uint256 approvalProposalId;
    }

    /// @dev `treasuryToken` must already be funded to `founder` with FOUNDER_COMMITMENT.
    function deployDac(address treasuryToken, address permit2) internal {
        Kernel memory k = deployKernel(permit2);
        coreDealGovernanceFactory = k.coreDealGovernanceFactory;
        coreModule = k.coreModule;
        dacFactory = k.dacFactory;

        vm.startPrank(founder);

        DACConfig memory config = DACConfig({
            symbol: "DAC",
            name: "Index DAC",
            description: "DAC that governs Bankr indexes",
            mainTokenMaxSupply: 1_000_000_000e18,
            defaultQuorum: MathLib.atScale(50),
            founder: founder,
            founderAllocation: FOUNDER_ALLOCATION,
            treasuryToken: treasuryToken,
            founderCommitment: FOUNDER_COMMITMENT,
            dividendsEnabled: false
        });

        (address dacAddr, address mainAddr, address agentAddr) = dacFactory.deployDAC(config, "index-dac", address(0));
        dac = DACCell(dacAddr);
        mainToken = MainToken(mainAddr);
        agentToken = AgentToken(agentAddr);
        dealManager = DealManager(dac.getDealManager());

        IERC20(treasuryToken).approve(dac.getAssetController(), FOUNDER_COMMITMENT);
        dac.fulfillCapitalCall(
            CapitalCall({
                treasuryToken: treasuryToken,
                nonce: 0,
                tokenRecipient: founder,
                tokenAmount: FOUNDER_ALLOCATION,
                cashAmount: FOUNDER_COMMITMENT
            })
        );
        mainToken.delegate(founder);

        vm.stopPrank();
        vm.warp(block.timestamp + 1);
    }

    /*//////////////////////////////////////////////////////////////
                            DAC GOVERNANCE
    //////////////////////////////////////////////////////////////*/

    /// @dev The founder holds every vote, so one yes resolves a DAC proposal.
    function passDacProposal(ProposalParams memory params) internal returns (uint256 id) {
        vm.prank(founder);
        id = dac.createManagementProposal(params);
        voteAndExecuteDacProposal(id);
    }

    function voteDacProposal(uint256 id, bool support) internal {
        vm.warp(block.timestamp + 1);
        address proposal = dac.getProposalVoting(id);
        vm.prank(founder);
        IVoting(proposal).vote(support);
    }

    function voteAndExecuteDacProposal(uint256 id) internal {
        voteDacProposal(id, true);
        dac.executeDACProposal(id);
    }

    function onboardAgent(address agent, uint256 amount) internal {
        passDacProposal(
            ProposalParams({
                typ: DACManagementProposalType.MINT_AGENT_TOKENS, target: agent, i: bytes32(amount), data: bytes("")
            })
        );
    }

    function approveModule(address moduleFactory) internal {
        passDacProposal(
            ProposalParams({typ: DACManagementProposalType.ADD_MODULE, target: moduleFactory, i: 0, data: bytes("")})
        );
    }

    /*//////////////////////////////////////////////////////////////
                                DEALS
    //////////////////////////////////////////////////////////////*/

    /// @dev Creates a deal as `params.proposer` and finds the DAC proposal that approves it.
    function createDeal(DealParams memory params) internal returns (DealHandle memory handle) {
        vm.recordLogs();
        vm.prank(params.proposer);
        (handle.dealId, handle.dealCell, handle.dealAddr, handle.evaluatorAddr) = dealManager.createDealProposal(params);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 dealCreated = keccak256("DealCreated(address,uint256,uint256,address,bytes4,address,address)");
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == dealCreated) handle.approvalProposalId = uint256(logs[i].topics[3]);
        }
    }

    function stakeToDeal(address agent, address dealCell, uint256 amount) internal {
        vm.prank(agent);
        agentToken.stakeToDeal(dealCell, amount);
    }

    /// @dev Creates a staked-agent proposal, has `voters` approve it, waits as
    ///      long as the deal makes a passed proposal of that type wait, and
    ///      executes it.
    function passDealProposal(address dealAddr, address proposer, address[] memory voters, ProposalParams memory params)
        internal
        returns (uint256 proposalId)
    {
        vm.prank(proposer);
        proposalId = Deal(dealAddr).createStakedAgentProposal(params);

        vm.warp(block.timestamp + 1);
        address proposal = Deal(dealAddr).getProposal(proposalId);
        for (uint256 i = 0; i < voters.length; i++) {
            vm.prank(voters[i]);
            IVoting(proposal).vote(true);
        }
        vm.warp(block.timestamp + executionDelayOf(dealAddr, params.typ));
        Deal(dealAddr).executeStakedAgentProposal(proposalId);
    }

    /// @dev Seconds a deal makes a passed proposal of this type wait. The kernel's own deals wait none.
    function executionDelayOf(address, bytes4) internal view virtual returns (uint256) {
        return 0;
    }
}
