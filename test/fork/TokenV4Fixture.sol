// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader} from "./BaseFork.sol";
import {PoolKey} from "../../src/bankr/IBankr.sol";
import {
    IBankrLaunchFactory,
    IBankrFeeLedger,
    IBankrVestingEscrow,
    BankrBuckets
} from "../../src/bankr/IBankrLaunch.sol";
import {TokenV4DealConfig, BnkrDealType} from "../../src/BnkrIndexTypes.sol";
import {BnkrFeeProxy} from "../../src/token/BnkrFeeProxy.sol";
import {BankrLaunchV4, IBankrLauncher, LaunchParams, LaunchResult} from "../../script/common/BankrLaunchV4.sol";

/// @notice What the tests of tokens launched through Bankr's own contracts
///         (Launch v4) share: a fork from after they went live, an open
///         launchpad of the tests' own, launches through it, and trades on a
///         token's pool.
abstract contract TokenV4Fixture is BnkrFixture {
    /// 2026-11-30, a few blocks before a live WETH-quoted launch whose terms the launches here copy.
    uint256 internal constant V4_FORK_BLOCK = 64_363_830;

    IBankrLaunchFactory internal constant LAUNCHES = BankrLaunchV4.FACTORY;
    IBankrFeeLedger internal constant LEDGER = IBankrFeeLedger(0x7C836e937831Cd5931A1ACbB9117dF9714D7d1F7);

    address internal creator = makeAddr("creator");
    address internal launcher = makeAddr("bankr-launcher");
    address internal stranger = makeAddr("stranger");
    Trader internal trader;
    uint64 internal pad;

    function forkBlock() internal pure override returns (uint256) {
        return V4_FORK_BLOCK;
    }

    function setUpV4() internal {
        setUpModule();
        vm.deal(launcher, 1 ether);
        vm.prank(launcher);
        pad = BankrLaunchV4.registerOpenPad();
        trader = newTrader(0);
        deal(WETH, address(trader), 1_000 ether);
        trader.approveRouter(WETH, PERMIT2, address(ROUTER));
    }

    function bal(address token, address who) internal view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    function createProxy(address owner) internal returns (BnkrFeeProxy) {
        vm.prank(owner);
        return BnkrFeeProxy(payable(module.createFeeProxy()));
    }

    /// @dev A launch sent by somebody else that names `recipient` as its fee
    ///      recipient and vesting recipient. Trading opens after the opening fee has decayed.
    function launchFor(address recipient, string memory symbol) internal returns (address token) {
        return launch(BankrLaunchV4.params("Community Token", symbol, pad, recipient, keccak256(bytes(symbol))));
    }

    function launch(LaunchParams memory p) internal returns (address token) {
        vm.prank(launcher);
        LaunchResult memory r = IBankrLauncher(address(LAUNCHES)).launch(p);
        token = r.token;
        skip(BankrLaunchV4.DECAY_SECS + 1);
        trader.approveRouter(token, PERMIT2, address(ROUTER));
    }

    function poolKey(address token) internal view returns (PoolKey memory key) {
        (, key) = LAUNCHES.poolOf(token);
    }

    function creatorBucket(address token) internal view returns (bytes32) {
        (bytes32 poolId,) = LAUNCHES.poolOf(token);
        return BankrBuckets.creatorId(poolId);
    }

    function escrowOf(address token) internal view returns (IBankrVestingEscrow) {
        return IBankrVestingEscrow(LAUNCHES.vestingEscrowOf(token));
    }

    /// @dev A buy and a sell on the token's pool, so fees accrue. Small enough for the 2% wallet cap.
    function tradeBothWays(address token, uint256 wethIn) internal returns (uint256 tokenSold) {
        PoolKey memory key = poolKey(token);
        uint256 before = bal(token, address(trader));
        trader.swap(ROUTER, key, WETH, uint128(wethIn), 0);
        tokenSold = (bal(token, address(trader)) - before) / 2;
        trader.swap(ROUTER, key, token, uint128(tokenSold), 0);
    }

    /// @dev Terms for a token launched to a proxy: the whole of the fee recipients' take, and all the vesting.
    function proxyLaunchConfig(address token, address proxy) internal view returns (TokenV4DealConfig memory) {
        return TokenV4DealConfig({
            token: token,
            proxy: proxy,
            quote: WETH,
            feeShare: LEDGER.getShares(creatorBucket(token), proxy),
            vestingRecipient: address(0),
            vestingLocked: BankrLaunchV4.VESTED,
            holderFeeShareBps: 2_000,
            claimDelay: 1 days,
            governance: defaultGovernance()
        });
    }

    function tokenDealParams(TokenV4DealConfig memory c) internal view returns (DealParams memory) {
        return dealParams(BnkrDealType.BNKR_TOKEN_V4, abi.encode(c), 0);
    }
}
