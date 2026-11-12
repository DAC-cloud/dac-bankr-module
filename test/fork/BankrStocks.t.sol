// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseFork, Trader} from "./BaseFork.sol";
import {StandInDeal} from "./BankrPrimitives.t.sol";
import {CreateParams, ModeConfig, PlanView, Target, IIndexVault} from "../../src/bankr/IBankr.sol";

/// @notice The same primitives with a stocks-only basket. Stock tokens are B20
///         native precompiles, so this needs Foundry >= 1.8.4 and a Base hardfork.
contract BankrStocksTest is BaseFork {
    StandInDeal deal_;
    address sponsor = makeAddr("sponsor");

    function setUp() public {
        forkBase();
        deal_ = new StandInDeal();
        fundUsdc(sponsor, 10_000e6);
        vm.prank(sponsor);
        USDC.approve(address(deal_), type(uint256).max);
        deal_.approveRouter(address(USDC), PERMIT2, address(ROUTER));
    }

    function _stockParams() internal pure returns (CreateParams memory p) {
        address[] memory components = new address[](5);
        components[0] = NVDA;
        components[1] = AMZN;
        components[2] = MSFT;
        components[3] = GOOGL;
        components[4] = META;
        uint16[] memory weights = new uint16[](5);
        weights[0] = 2500;
        weights[1] = 2000;
        weights[2] = 2000;
        weights[3] = 2000;
        weights[4] = 1500;

        p = CreateParams({
            name: "Fork Stocks Index",
            symbol: "FRKS",
            components: components,
            weightsBps: weights,
            rebalance: ModeConfig({mode: 1, rule: 0, driftBps: 0}),
            rebalancer: address(0),
            feeRecipient: address(0),
            payToken: address(USDC),
            deadMintAmount: 1_500_324,
            creatorBuyAmount: 150e6,
            creatorBuyMinShares: 1,
            salt: "fork-stocks",
            feeBps: 50,
            holderShareBps: 0
        });
    }

    function test_stockTokenIsCallable() public view {
        assertEq(IERC20(NVDA).totalSupply() > 0, true, "B20 precompile answers in the fork");
    }

    function test_stocks_createBuyProposeCancel() public {
        uint256 gasBefore = gasleft();
        address vault = deal_.createFromSponsor(address(FACTORY), USDC, sponsor, _stockParams());
        emit log_named_uint("createIndex gas (5 stocks)", gasBefore - gasleft());

        assertEq(REBALANCER.rebalancerOf(vault), address(deal_));
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), address(deal_));
        emit log_named_decimal_uint("creator shares", IERC20(vault).balanceOf(address(deal_)), 18);

        Trader buyer = newTrader(1_000e6);
        uint256 shares = buy(buyer, vault, 1_000e6);
        emit log_named_decimal_uint("buyer shares for 1000 USDC", shares, 18);
        (uint256 nav,, uint256 navPerShare, bool complete) = LENS.navUsdE18(vault);
        emit log_named_decimal_uint("NAV (USD)", nav, 18);
        emit log_named_decimal_uint("NAV per share (USD)", navPerShare, 18);
        assertTrue(complete);

        // Swap 15% of the basket: META out, AAPL in.
        Target[] memory targets = new Target[](5);
        targets[0] = Target({token: NVDA, weightBps: 2500});
        targets[1] = Target({token: AMZN, weightBps: 2000});
        targets[2] = Target({token: MSFT, weightBps: 2000});
        targets[3] = Target({token: GOOGL, weightBps: 2000});
        targets[4] = Target({token: AAPL, weightBps: 1500});
        deal_.exec(address(REBALANCER), abi.encodeCall(REBALANCER.proposePlan, (vault, targets)));
        PlanView memory plan = REBALANCER.planOf(vault);
        assertEq(plan.status, 1);
        assertEq(plan.startAt, block.timestamp + 48 hours);

        deal_.exec(address(REBALANCER), abi.encodeWithSignature("cancelPlan(address)", vault));
        assertEq(REBALANCER.planOf(vault).status, 6);
    }
}
