// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {DACFactory} from "dac-cloud/kernel/DACFactory.sol";
import {CoreModuleFactory} from "dac-cloud/modules/core/CoreModuleFactory.sol";
import {DACDealFactory} from "dac-cloud/modules/core/deals/factories/DACDealFactory.sol";
import {AgentDealFactory} from "dac-cloud/modules/core/deals/factories/AgentDealFactory.sol";
import {TreasuryDealFactory} from "dac-cloud/modules/core/deals/factories/TreasuryDealFactory.sol";
import {MilestoneEvaluatorFactory} from "dac-cloud/modules/core/evaluators/factories/MilestoneEvaluatorFactory.sol";
import {RevenueEvaluatorFactory} from "dac-cloud/modules/core/evaluators/factories/RevenueEvaluatorFactory.sol";
import {
    CoreManagementProposalFactory
} from "dac-cloud/modules/core/governance/factories/CoreDealManagementProposalFactory.sol";
import {DACCellFactory} from "dac-cloud/kernel/factories/DACCellFactory.sol";
import {DACManagementProposalFactory} from "dac-cloud/kernel/governance/factories/DACManagementProposalFactory.sol";
import {DealManagerFactory} from "dac-cloud/kernel/factories/DealManagerFactory.sol";
import {DealCellFactory} from "dac-cloud/kernel/factories/DealCellFactory.sol";
import {ModuleRegistryFactory} from "dac-cloud/kernel/factories/ModuleRegistryFactory.sol";
import {NativeAssetControllerFactory} from "dac-cloud/kernel/factories/AssetControllerFactory.sol";
import {ExistingTokenAssetControllerFactory} from "dac-cloud/kernel/factories/ExistingTokenAssetControllerFactory.sol";
import {NativeGovernanceSchemaFactory} from "dac-cloud/kernel/governance/factories/NativeGovernanceSchemaFactory.sol";
import {HybridGovernanceSchemaFactory} from "dac-cloud/kernel/governance/factories/HybridGovernanceSchemaFactory.sol";
import {GovernanceOracleFactory} from "dac-cloud/kernel/governance/factories/GovernanceOracleFactory.sol";
import {
    HybridDACManagementProposalFactory
} from "dac-cloud/kernel/governance/factories/HybridDACManagementProposalFactory.sol";
import {WrappedMainTokenFactory} from "dac-cloud/kernel/tokens/factories/WrappedMainTokenFactory.sol";
import {
    MainTokenFactory,
    AgentTokenFactory,
    StakedAgentFactory
} from "dac-cloud/kernel/tokens/factories/TokenFactories.sol";
import {BankrAddresses} from "../../src/BnkrIndexTypes.sol";
import {BnkrIndexModuleFactory} from "../../src/BnkrIndexModuleFactory.sol";
import {BnkrIndexProposalFactory} from "../../src/governance/BnkrIndexProposalFactory.sol";
import {BnkrIndexDeal} from "../../src/deals/BnkrIndexDeal.sol";
import {BnkrIndexManagerDeal} from "../../src/deals/BnkrIndexManagerDeal.sol";
import {BnkrTokenDeal} from "../../src/deals/BnkrTokenDeal.sol";
import {BnkrTokenV4Deal} from "../../src/deals/BnkrTokenV4Deal.sol";
import {IndexHolderRewardsFactory} from "../../src/rewards/IndexHolderRewards.sol";
import {BnkrIndexEvaluatorFactory} from "../../src/evaluators/BnkrIndexEvaluatorFactory.sol";

/// @notice Bankr's index contracts, the Uniswap contracts they trade through and
///         the Doppler contract Bankr tokens earn their fees in, on Base mainnet.
library BaseMainnet {
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant DOPPLER_FEES = 0xBDF938149ac6a781F94FAa0ed45E6A0e984c6544;
    /// Bankr's own launch factory (Launch v4): every Bankr launch since November 2026.
    address internal constant BANKR_LAUNCH_FACTORY = 0x8cdE4Edb9A51909eef93F102f5Ce1b950769792E;

    /// The DAC.cloud kernel as deployed on Base (commit 18b3f57, block 64,324,990).
    address internal constant DAC_FACTORY = 0x3471b2fc6014f8660238fE05c14b7504db500Ee2;
    address internal constant CORE_MODULE = 0xEFDe33E4f400fA76301e5d1acEEE9b02a43Ee10b;
    address internal constant CORE_DEAL_GOVERNANCE = 0xb3f8A9f29f240bEb19d2d268f12eD037508D6a11;
    uint256 internal constant KERNEL_BLOCK = 64_324_990;

    function bankr(address rewardsFactory) internal pure returns (BankrAddresses memory) {
        return BankrAddresses({
            factory: 0x49a3A6D33110425099A9f070d22f576f592b46eB,
            rebalancer: 0x6Eb0384bFA45dC637ec27f96Ba8898620a3Dcb66,
            feeSplitter: 0x9a926c8435074B18D14EC8c11C3912681a112d99,
            hook: 0x2Fd0ba044Faa96A9d1B0f010C0Dac3F696aA2888,
            lens: 0x0E19BDeB4EF2443413926b9Daa72E484f63BB72b,
            router: 0x6fF5693b99212Da76ad316178A184AB56D299b43,
            permit2: PERMIT2,
            usdc: USDC,
            weth: WETH,
            rewardsFactory: rewardsFactory,
            dopplerFees: DOPPLER_FEES,
            bankrLaunchFactory: BANKR_LAUNCH_FACTORY
        });
    }
}

/// @notice Deployment sequences shared by tests and scripts, so both exercise the
///         same wiring. Whoever calls them is the deployer: a test contract, or the
///         broadcasting account inside a script.
abstract contract Deployers {
    struct Kernel {
        DACFactory dacFactory;
        CoreModuleFactory coreModule;
        CoreManagementProposalFactory coreDealGovernanceFactory;
    }

    struct BnkrModule {
        BnkrIndexModuleFactory module;
        BnkrIndexProposalFactory proposalFactory;
        IndexHolderRewardsFactory rewardsFactory;
        BnkrIndexEvaluatorFactory evaluatorFactory;
        address indexDealImpl;
        address managerDealImpl;
        address tokenDealImpl;
        address tokenV4DealImpl;
    }

    /// @dev The DAC kernel as deployed on Base mainnet. Reverts where it is not
    ///      (another chain, a block before its deployment).
    function deployedKernel() internal view returns (Kernel memory k) {
        require(BaseMainnet.DAC_FACTORY.code.length != 0, "the DAC kernel is not deployed here");
        k.dacFactory = DACFactory(BaseMainnet.DAC_FACTORY);
        k.coreModule = CoreModuleFactory(BaseMainnet.CORE_MODULE);
        k.coreDealGovernanceFactory = CoreManagementProposalFactory(BaseMainnet.CORE_DEAL_GOVERNANCE);
    }

    /// @dev The kernel to build on: Base mainnet's own where it exists, a new one elsewhere.
    function kernel(address permit2) internal returns (Kernel memory) {
        if (BaseMainnet.DAC_FACTORY.code.length != 0) return deployedKernel();
        return deployKernel(permit2);
    }

    /// @dev A new DAC kernel and core module, for a chain without one: a unit test's.
    function deployKernel(address permit2) internal returns (Kernel memory k) {
        k.coreDealGovernanceFactory = new CoreManagementProposalFactory();
        k.coreModule = new CoreModuleFactory(
            address(new DACDealFactory()),
            address(new TreasuryDealFactory(permit2)),
            address(new AgentDealFactory()),
            address(new MilestoneEvaluatorFactory()),
            address(new RevenueEvaluatorFactory()),
            address(k.coreDealGovernanceFactory)
        );

        k.dacFactory = new DACFactory(
            [
                address(new MainTokenFactory()),
                address(new AgentTokenFactory()),
                address(new DACCellFactory()),
                address(new DealManagerFactory()),
                address(new ModuleRegistryFactory()),
                address(new NativeAssetControllerFactory()),
                address(new DACManagementProposalFactory()),
                address(new NativeGovernanceSchemaFactory()),
                address(k.coreModule),
                address(new DealCellFactory()),
                address(new StakedAgentFactory())
            ],
            [
                address(new ExistingTokenAssetControllerFactory()),
                address(new HybridDACManagementProposalFactory()),
                address(new HybridGovernanceSchemaFactory()),
                address(new WrappedMainTokenFactory()),
                address(new GovernanceOracleFactory())
            ]
        );
    }

    /// @dev The Bankr index module, bound to one set of Bankr contracts and to the
    ///      core module whose revenue evaluator its deals use.
    function deployBnkrModule(address coreModule) internal returns (BnkrModule memory m) {
        m.rewardsFactory = new IndexHolderRewardsFactory();
        BankrAddresses memory a = BaseMainnet.bankr(address(m.rewardsFactory));

        m.indexDealImpl = address(new BnkrIndexDeal(a));
        m.managerDealImpl = address(new BnkrIndexManagerDeal(a));
        m.tokenDealImpl = address(new BnkrTokenDeal(a));
        m.tokenV4DealImpl = address(new BnkrTokenV4Deal(a));
        m.proposalFactory = new BnkrIndexProposalFactory();
        // The evaluators read an index's price through Bankr's lens, and take
        // the price module from the lens itself: the one the index is valued with.
        m.evaluatorFactory = new BnkrIndexEvaluatorFactory(a.lens);
        m.module = new BnkrIndexModuleFactory(
            m.indexDealImpl,
            m.managerDealImpl,
            m.tokenDealImpl,
            m.tokenV4DealImpl,
            address(m.proposalFactory),
            address(m.evaluatorFactory),
            coreModule,
            BaseMainnet.USDC,
            BaseMainnet.DOPPLER_FEES,
            BaseMainnet.BANKR_LAUNCH_FACTORY
        );
    }
}
