// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {IModuleFactory} from "dac-cloud/interfaces/IModuleFactory.sol";
import {Deployers, BaseMainnet} from "./common/Deployers.sol";

/// @notice Deploys the module on Base mainnet, next to the DAC.cloud kernel
///         deployed there (BaseMainnet.CORE_MODULE; a fork run that writes to
///         its own DEPLOYMENT_FILE may name another with CORE_MODULE).
///
///           forge script script/Deploy.s.sol --rpc-url base --broadcast --private-key <deployer key>
///
///         (or `--account <keystore>` in place of the key: without either,
///         forge refuses to broadcast from its default sender.)
///
///         Nothing deployed here has an owner or an admin key. The contracts are
///         bound at construction, for good, to Bankr's and Doppler's Base mainnet
///         addresses (script/common/Deployers.sol) and to the kernel's core module, whose
///         revenue evaluator the deals accept. A DAC starts using the module by
///         approving the printed factory address with an ADD_MODULE proposal.
contract Deploy is Script, Deployers {
    /// Where the addresses are written. A run against a fork names another file
    /// (DEPLOYMENT_FILE, under deployments/), so that this one stays the record
    /// of the real deployment.
    string internal constant OUT = "deployments/base.json";

    function run() external returns (BnkrModule memory m) {
        require(block.chainid == 8453, "Base mainnet only: the Bankr and Doppler addresses are fixed");
        // The kernel's own core module, at its fixed address: a wrong one here
        // could never be corrected. Only a run against a fork, which writes its
        // addresses to a file of its own (DEPLOYMENT_FILE), may name the core
        // module of a kernel it deployed itself (CORE_MODULE). What answers is
        // checked either way.
        string memory file = vm.envOr("DEPLOYMENT_FILE", OUT);
        address coreModule = BaseMainnet.CORE_MODULE;
        if (keccak256(bytes(file)) != keccak256(bytes(OUT))) coreModule = vm.envOr("CORE_MODULE", coreModule);
        (bool ok, bytes memory id) = coreModule.staticcall(abi.encodeCall(IModuleFactory.moduleId, ()));
        require(
            ok && id.length == 32 && abi.decode(id, (bytes32)) == bytes32("dac.core"),
            "CORE_MODULE is not a DAC.cloud core module"
        );

        vm.startBroadcast();
        m = deployBnkrModule(coreModule);
        vm.stopBroadcast();

        console2.log("module factory     ", address(m.module));
        console2.log("proposal factory   ", address(m.proposalFactory));
        console2.log("rewards factory    ", address(m.rewardsFactory));
        console2.log("evaluator factory  ", address(m.evaluatorFactory));
        console2.log("index deal impl    ", m.indexDealImpl);
        console2.log("manager deal impl  ", m.managerDealImpl);
        console2.log("token deal impl    ", m.tokenDealImpl);
        console2.log("token v4 deal impl ", m.tokenV4DealImpl);

        string memory o = "deployment";
        vm.serializeAddress(o, "coreModule", coreModule);
        vm.serializeAddress(o, "module", address(m.module));
        vm.serializeAddress(o, "proposalFactory", address(m.proposalFactory));
        vm.serializeAddress(o, "rewardsFactory", address(m.rewardsFactory));
        vm.serializeAddress(o, "evaluatorFactory", address(m.evaluatorFactory));
        vm.serializeAddress(o, "indexDealImpl", m.indexDealImpl);
        vm.serializeAddress(o, "managerDealImpl", m.managerDealImpl);
        vm.serializeAddress(o, "tokenDealImpl", m.tokenDealImpl);
        vm.writeJson(vm.serializeAddress(o, "tokenV4DealImpl", m.tokenV4DealImpl), file);
    }
}
