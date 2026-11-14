// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseFork, Trader} from "./BaseFork.sol";
import {PoolKey} from "../../src/bankr/IBankr.sol";
import {
    AirlockCreateParams,
    IAirlock,
    IDopplerFees,
    IDopplerToken,
    BankrLaunch
} from "../../script/common/BankrLaunch.sol";

/// @notice Stand-in for a deal: a plain contract that launches a token, owns
///         its fee rights and its vested allocation, and can pass the fee
///         rights on.
contract StandInTokenDeal {
    function launch(AirlockCreateParams calldata p) external returns (address asset) {
        (asset,,,,) = BankrLaunch.AIRLOCK.create(p);
    }

    function collectFees(bytes32 poolId) external returns (uint128 fees0, uint128 fees1) {
        return BankrLaunch.FEES.collectFees(poolId);
    }

    function giveFeeRights(bytes32 poolId, address to) external {
        BankrLaunch.FEES.updateBeneficiary(poolId, to);
    }
}

/// @notice Checks, against the live Doppler contracts Bankr launches through,
///         how a token's creator is paid: the trading fees and the vested 15%.
///         The subject is "Index Maxi" (MAXI), a token paired with the BBULL index.
contract DopplerTokenTest is BaseFork {
    IDopplerFees constant FEES = BankrLaunch.FEES;
    IDopplerToken constant MAXI = IDopplerToken(0xF77Ed8624B9b07aC71Bdc5FF92832539f9707Ba3);
    // The account that launched MAXI. It also owns the BBULL index.
    address constant CREATOR = BBULL_OWNER;

    bytes4 constant NO_RELEASABLE_AMOUNT = bytes4(keccak256("NoReleasableAmount()"));
    bytes4 constant INVALID_NEW_BENEFICIARY = bytes4(keccak256("InvalidNewBeneficiary()"));

    PoolKey key;
    bytes32 poolId;
    StandInTokenDeal deal_;
    Trader trader;
    address stranger = makeAddr("stranger");

    function setUp() public {
        forkBase();
        (,,,,, key,) = FEES.getState(address(MAXI));
        poolId = BankrLaunch.poolId(key);
        deal_ = new StandInTokenDeal();
        trader = newTrader(50_000e6);
        trader.approveRouter(BBULL, PERMIT2, address(ROUTER));
        trader.approveRouter(address(MAXI), PERMIT2, address(ROUTER));
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _bal(address token, address who) internal view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    /// @dev USDC → index → token, the way a holder buys a paired token.
    ///      Returns what went into the token's pool and what came out.
    function _buyToken(PoolKey memory k, address token, uint256 usdcIn)
        internal
        returns (uint256 indexIn, uint256 tokenOut)
    {
        indexIn = buy(trader, BBULL, usdcIn);
        uint256 before = _bal(token, address(trader));
        trader.swap(ROUTER, k, BBULL, uint128(indexIn), 0);
        tokenOut = _bal(token, address(trader)) - before;
    }

    function _sellToken(PoolKey memory k, address token, uint256 amount) internal returns (uint256 indexOut) {
        uint256 before = _bal(BBULL, address(trader));
        trader.swap(ROUTER, k, token, uint128(amount), 0);
        indexOut = _bal(BBULL, address(trader)) - before;
    }

    /*//////////////////////////////////////////////////////////////
                            THE LAUNCH AS IT IS
    //////////////////////////////////////////////////////////////*/

    function test_Launch_PairsTheTokenWithTheIndexAndPaysTheCreator() public view {
        // The pool is MAXI against the index token itself, not against WETH or USDC.
        assertEq(key.currency0, BBULL);
        assertEq(key.currency1, address(MAXI));
        assertEq(key.hooks, address(FEES));

        // 95% of the pool fee is the creator's; Doppler keeps 5%.
        assertEq(FEES.getShares(poolId, CREATOR), 0.95e18);
        assertEq(FEES.getShares(poolId, BankrLaunch.PROTOCOL_OWNER), 0.05e18);

        // 15% of the supply sits inside the token, vesting to the creator.
        assertEq(MAXI.totalSupply(), BankrLaunch.SUPPLY);
        assertEq(MAXI.vestedTotalAmount(), BankrLaunch.VESTED);
        (uint256 total, uint256 released) = MAXI.vestingOf(CREATOR, 0);
        assertEq(total, BankrLaunch.VESTED);
        assertEq(released, 0);
        assertEq(MAXI.balanceOf(address(MAXI)), BankrLaunch.VESTED);
        (uint64 cliff, uint64 duration) = MAXI.vestingSchedules(0);
        assertEq(cliff, 30 days);
        assertEq(duration, 365 days);
    }

    /*//////////////////////////////////////////////////////////////
                               TRADING FEES
    //////////////////////////////////////////////////////////////*/

    function test_Fees_CreatorClaimsBothTokens() public {
        // Take whatever has piled up so far, so the next claim is these trades only.
        vm.prank(CREATOR);
        FEES.collectFees(poolId);
        uint256 index0 = _bal(BBULL, CREATOR);
        uint256 maxi0 = _bal(address(MAXI), CREATOR);

        (uint256 indexIn, uint256 maxiOut) = _buyToken(key, address(MAXI), 2_000e6);
        uint256 maxiIn = maxiOut / 2;
        _sellToken(key, address(MAXI), maxiIn);

        vm.prank(CREATOR);
        FEES.collectFees(poolId);
        uint256 indexFee = _bal(BBULL, CREATOR) - index0;
        uint256 maxiFee = _bal(address(MAXI), CREATOR) - maxi0;

        // A buy pays its fee in the index token, a sell in MAXI. The creator's
        // cut is 95% of the 0.7% pool fee: 0.665% of what was traded in.
        emit log_named_decimal_uint("index traded in ", indexIn, 18);
        emit log_named_decimal_uint("index fee claimed", indexFee, 18);
        emit log_named_uint("  per million", indexFee * 1e6 / indexIn);
        emit log_named_decimal_uint("MAXI traded in  ", maxiIn, 18);
        emit log_named_decimal_uint("MAXI fee claimed ", maxiFee, 18);
        emit log_named_uint("  per million", maxiFee * 1e6 / maxiIn);
        assertApproxEqRel(indexFee, indexIn * 665 / 100_000, 0.1e18);
        assertApproxEqRel(maxiFee, maxiIn * 665 / 100_000, 0.1e18);
    }

    function test_Fees_OnlyTheCallerIsPaid() public {
        _buyToken(key, address(MAXI), 500e6);
        uint256 index0 = _bal(BBULL, CREATOR);

        // Anybody may pull the pool's fees in, but that pays nobody else:
        // the creator's part waits inside the fees manager.
        vm.prank(stranger);
        FEES.collectFees(poolId);
        assertEq(_bal(BBULL, stranger), 0);
        assertEq(_bal(address(MAXI), stranger), 0);
        assertEq(_bal(BBULL, CREATOR), index0);

        vm.prank(CREATOR);
        FEES.collectFees(poolId);
        assertGt(_bal(BBULL, CREATOR), index0);
    }

    function test_Fees_RightsMoveToAContractAndBack() public {
        // Fees from this trade are still in the pool when the rights move.
        _buyToken(key, address(MAXI), 500e6);

        vm.prank(CREATOR);
        FEES.updateBeneficiary(poolId, address(deal_));
        assertEq(FEES.getShares(poolId, address(deal_)), 0.95e18);
        assertEq(FEES.getShares(poolId, CREATOR), 0);
        uint256 creatorIndex = _bal(BBULL, CREATOR);
        uint256 creatorMaxi = _bal(address(MAXI), CREATOR);

        (, uint256 maxiOut) = _buyToken(key, address(MAXI), 500e6);
        _sellToken(key, address(MAXI), maxiOut);

        // The contract has to make the call itself.
        deal_.collectFees(poolId);
        uint256 dealIndex = _bal(BBULL, address(deal_));
        uint256 dealMaxi = _bal(address(MAXI), address(deal_));
        assertGt(dealIndex, 0);
        assertGt(dealMaxi, 0);
        emit log_named_decimal_uint("contract claimed index", dealIndex, 18);
        emit log_named_decimal_uint("contract claimed MAXI ", dealMaxi, 18);

        // The old owner earns nothing more, not even for the trade made before the handover.
        vm.prank(CREATOR);
        FEES.collectFees(poolId);
        assertEq(_bal(BBULL, CREATOR), creatorIndex);
        assertEq(_bal(address(MAXI), CREATOR), creatorMaxi);

        // The contract can give the rights away again, but not to itself.
        vm.expectRevert(INVALID_NEW_BENEFICIARY);
        deal_.giveFeeRights(poolId, address(deal_));
        deal_.giveFeeRights(poolId, CREATOR);
        assertEq(FEES.getShares(poolId, CREATOR), 0.95e18);
        assertEq(FEES.getShares(poolId, address(deal_)), 0);
    }

    function test_Fees_NobodyElseCanMoveTheRights() public {
        // A caller without a share moves nothing.
        vm.prank(stranger);
        FEES.updateBeneficiary(poolId, address(deal_));
        assertEq(FEES.getShares(poolId, address(deal_)), 0);
        assertEq(FEES.getShares(poolId, CREATOR), 0.95e18);
    }

    /*//////////////////////////////////////////////////////////////
                           THE VESTED ALLOCATION
    //////////////////////////////////////////////////////////////*/

    function test_Vesting_ReleasesToTheLaunchRecipientWhoeverCalls() public {
        uint256 start = MAXI.vestingStart();
        uint256 held = MAXI.balanceOf(CREATOR);

        // Nothing before the 30-day cliff.
        vm.warp(start + 30 days - 1);
        assertEq(MAXI.computeAvailableVestedAmount(CREATOR), 0);
        vm.expectRevert(NO_RELEASABLE_AMOUNT);
        MAXI.releaseFor(CREATOR, 0);

        // At the cliff, everything vested since the launch: 30/365 of the 15%.
        vm.warp(start + 30 days);
        uint256 atCliff = BankrLaunch.VESTED * 30 / 365;
        assertEq(MAXI.computeAvailableVestedAmount(CREATOR), atCliff);

        // Anybody can send the release; the tokens go to the recipient.
        vm.prank(stranger);
        MAXI.releaseFor(CREATOR, 0);
        assertEq(MAXI.balanceOf(CREATOR) - held, atCliff);
        assertEq(MAXI.balanceOf(stranger), 0);

        // A stranger has nothing of their own to release.
        vm.expectRevert(NO_RELEASABLE_AMOUNT);
        vm.prank(stranger);
        MAXI.release(0);

        // After a year the rest is there, and the escrow is empty.
        vm.warp(start + 365 days);
        vm.prank(CREATOR);
        MAXI.release(0);
        assertEq(MAXI.balanceOf(CREATOR) - held, BankrLaunch.VESTED);
        assertEq(MAXI.balanceOf(address(MAXI)), 0);
        emit log_named_decimal_uint("released at the cliff", atCliff, 18);
    }

    /*//////////////////////////////////////////////////////////////
                         A CONTRACT AS THE CREATOR
    //////////////////////////////////////////////////////////////*/

    function test_Contract_LaunchesATokenAndOwnsFeesAndVesting() public {
        // The same launch as MAXI, sent by a contract that names itself creator.
        IDopplerToken token = IDopplerToken(
            deal_.launch(BankrLaunch.params("DAC Managed Token", "DACT", BBULL, address(deal_), keccak256("dac-token")))
        );
        (address numeraire,,,, uint8 status, PoolKey memory k,) = FEES.getState(address(token));
        bytes32 id = BankrLaunch.poolId(k);
        assertEq(numeraire, BBULL);
        assertEq(status, 2); // Locked: the liquidity can never be pulled
        assertEq(FEES.getShares(id, address(deal_)), 0.95e18);
        (uint256 vested,) = token.vestingOf(address(deal_), 0);
        assertEq(vested, BankrLaunch.VESTED);
        assertEq(token.balanceOf(address(deal_)), 0);

        // Get the index token first: its prices go stale once the clock moves.
        uint256 indexIn = buy(trader, BBULL, 300e6);

        // Let the launch protections run out (80% opening fee, 2% balance cap).
        skip(10 minutes);
        trader.approveRouter(address(token), PERMIT2, address(ROUTER));
        trader.swap(ROUTER, k, BBULL, uint128(indexIn), 0);
        uint256 bought = token.balanceOf(address(trader));
        _sellToken(k, address(token), bought / 2);

        deal_.collectFees(id);
        uint256 indexFee = _bal(BBULL, address(deal_));
        uint256 tokenFee = token.balanceOf(address(deal_));
        assertApproxEqRel(indexFee, indexIn * 665 / 100_000, 0.1e18);
        assertApproxEqRel(tokenFee, (bought / 2) * 665 / 100_000, 0.1e18);
        emit log_named_decimal_uint("index fee to the contract", indexFee, 18);
        emit log_named_decimal_uint("token fee to the contract", tokenFee, 18);

        // The vested allocation follows the same schedule and lands in the contract.
        vm.warp(token.vestingStart() + 30 days);
        vm.prank(stranger);
        token.releaseFor(address(deal_), 0);
        assertEq(token.balanceOf(address(deal_)) - tokenFee, BankrLaunch.VESTED * 30 / 365);
    }
}
