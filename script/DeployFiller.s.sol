// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {BnkrFlashFiller} from "../src/periphery/BnkrFlashFiller.sol";

/// @notice Deploys the flash filler for Bankr's rebalance auctions on Base
///         mainnet (src/periphery/BnkrFlashFiller.sol).
///
///           forge script script/DeployFiller.s.sol --rpc-url base --broadcast --private-key <deployer key>
///
///         It is no part of the module: no deal knows it, and a DAC approves
///         nothing to use it. It has no owner and holds nothing; anybody can
///         deploy another. Bound for good to Bankr's rebalancer and component
///         registry on Base.
contract DeployFiller is Script {
    address internal constant REBALANCER = 0x6Eb0384bFA45dC637ec27f96Ba8898620a3Dcb66;
    address internal constant REGISTRY = 0xDE72f09Bf147d241854A3D554D763C35774c92B6;

    function run() external returns (BnkrFlashFiller filler) {
        require(block.chainid == 8453, "Base mainnet only: Bankr's addresses are fixed");
        vm.startBroadcast();
        filler = new BnkrFlashFiller(REBALANCER, REGISTRY);
        vm.stopBroadcast();
        console2.log("flash filler", address(filler));
    }
}
