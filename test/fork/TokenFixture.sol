// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DealParams} from "dac-cloud/interfaces/Structs.sol";
import {BnkrFixture} from "./BnkrFixture.sol";
import {Trader} from "./BaseFork.sol";
import {PoolKey} from "../../src/bankr/IBankr.sol";
import {IDopplerFees} from "../../src/bankr/IDoppler.sol";
import {TokenDealConfig, BnkrDealType} from "../../src/BnkrIndexTypes.sol";
import {BnkrFeeProxy} from "../../src/token/BnkrFeeProxy.sol";
import {IDopplerToken, BankrLaunch} from "../../script/common/BankrLaunch.sol";

/// @notice What the token tests share: fee proxies made through the module,
///         launches with Bankr's configuration, and trades on a token's pool.
abstract contract TokenFixture is BnkrFixture {
    IDopplerFees internal constant FEES = BankrLaunch.FEES;
    // "Index Maxi": a live token paired with the BBULL index, launched to its creator's own account.
    IDopplerToken internal constant MAXI = IDopplerToken(0xF77Ed8624B9b07aC71Bdc5FF92832539f9707Ba3);
    address internal constant MAXI_CREATOR = BBULL_OWNER;

    uint256 internal constant CREATOR_SHARE = 0.95e18;

    address internal creator = makeAddr("creator");
    address internal bankrLauncher = makeAddr("bankr-launcher");
    address internal stranger = makeAddr("stranger");
    Trader internal trader;

    function setUpTrader() internal {
        trader = newTrader(100_000e6);
        trader.approveRouter(BBULL, PERMIT2, address(ROUTER));
        trader.approveRouter(address(MAXI), PERMIT2, address(ROUTER));
    }

    function bal(address token, address who) internal view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    function poolKey(address token) internal view returns (PoolKey memory key) {
        (,,,,, key,) = FEES.getState(token);
    }

    function poolId(address token) internal view returns (bytes32) {
        return BankrLaunch.poolId(poolKey(token));
    }

    function createProxy(address owner) internal returns (BnkrFeeProxy) {
        vm.prank(owner);
        return BnkrFeeProxy(payable(module.createFeeProxy()));
    }

    /// @dev A launch with Bankr's configuration, sent by somebody else, naming
    ///      `recipient` as the fee recipient: it gets the fee share and the vesting.
    function launchFor(address recipient, string memory symbol) internal returns (IDopplerToken token) {
        vm.prank(bankrLauncher);
        (address asset,,,,) = BankrLaunch.AIRLOCK
            .create(BankrLaunch.params("Community Token", symbol, BBULL, recipient, keccak256(bytes(symbol))));
        token = IDopplerToken(asset);
    }

    /// @dev Buys the index while its prices are fresh. Do this before moving the clock.
    function buyIndex(uint256 usdcIn) internal returns (uint256 indexOut) {
        return buy(trader, BBULL, usdcIn);
    }

    /// @dev A buy and a sell on the token's own pool, so fees accrue in both
    ///      currencies. Needs no prices: this pool is plain Uniswap liquidity.
    function tradeBothWays(address token, uint256 indexIn) internal returns (uint256 tokenSold) {
        PoolKey memory key = poolKey(token);
        trader.approveRouter(token, PERMIT2, address(ROUTER));
        uint256 before = bal(token, address(trader));
        trader.swap(ROUTER, key, BBULL, uint128(indexIn), 0);
        tokenSold = (bal(token, address(trader)) - before) / 2;
        trader.swap(ROUTER, key, token, uint128(tokenSold), 0);
    }

    /// @dev Terms for a token launched to a proxy: the whole creator share and all the vesting.
    function proxyLaunchConfig(address token, address proxy) internal pure returns (TokenDealConfig memory) {
        return TokenDealConfig({
            token: token,
            proxy: proxy,
            index: BBULL,
            feeShare: CREATOR_SHARE,
            vestingRecipient: address(0),
            vestingLocked: BankrLaunch.VESTED,
            holderFeeShareBps: 2_000,
            claimDelay: 1 days,
            governance: defaultGovernance()
        });
    }

    function tokenDealParams(TokenDealConfig memory c) internal view returns (DealParams memory) {
        return dealParams(BnkrDealType.BNKR_TOKEN, abi.encode(c), 0);
    }
}
