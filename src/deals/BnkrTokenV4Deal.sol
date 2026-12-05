// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {PoolKey} from "../bankr/IBankr.sol";
import {IBankrLaunchFactory, IBankrFeeLedger, BankrBuckets} from "../bankr/IBankrLaunch.sol";
import {BankrAddresses, TokenV4DealConfig} from "../BnkrIndexTypes.sol";
import {BnkrTokenDealBase} from "./BnkrTokenDealBase.sol";

/// @title BnkrTokenV4Deal
/// @notice A token deal for a token Bankr launched through its own contracts
///         ("Launch v4", the Launch SDK), as every Bankr launch is since the
///         end of November 2026. See BnkrTokenDealBase for what a token deal
///         does.
///
///         The pool is quoted in whatever the launch chose: one of the tokens
///         Bankr lists (WETH, USDC, a stock token), or, on a launchpad that
///         allows it, any token at all, a Bankr index or one of the
///         launcher's own making. The terms can require one (`quote`), or
///         take whatever it is: the fees come in it, so look at it. Its
///         liquidity sits in Bankr's locker, which has no way to remove it.
///
///         A launch can allow a "community takeover": Bankr's takeover
///         authority may then move the creators' share of the fees to somebody
///         else, after a public notice. A deal on such a token would promise
///         the DAC an income that a third party can take away, so the deal
///         refuses it, when it is made and again when the DAC approves it.
///         Such a token can still be a DAC's main token, wrapped: governance
///         does not depend on its fees.
contract BnkrTokenV4Deal is BnkrTokenDealBase {
    IBankrLaunchFactory public immutable LAUNCHES;

    /// The currency the token's pool is quoted in. Fees arrive in it, and in the token.
    address public quote;

    constructor(BankrAddresses memory a) BnkrTokenDealBase(a.rewardsFactory) {
        LAUNCHES = IBankrLaunchFactory(a.bankrLaunchFactory);
    }

    function _bindLaunch(bytes calldata dealConfig) internal override returns (TokenTerms memory t) {
        TokenV4DealConfig memory c = abi.decode(dealConfig, (TokenV4DealConfig));
        address q = _requirePool(c.token);
        require(c.quote == address(0) || c.quote == q, PairMismatch());
        quote = q;
        t = TokenTerms({
            token: c.token,
            proxy: c.proxy,
            feeShare: c.feeShare,
            vestingRecipient: c.vestingRecipient,
            vestingLocked: c.vestingLocked,
            holderFeeShareBps: c.holderFeeShareBps,
            claimDelay: c.claimDelay,
            governance: c.governance
        });
    }

    function _requireLaunch() internal view override {
        _requirePool(token);
    }

    /// @dev The token has to be a launch of Bankr's factory whose creators'
    ///      fees nobody can take over. Returns the currency its pool is quoted in.
    function _requirePool(address token_) internal view returns (address) {
        (bytes32 poolId, PoolKey memory key) = LAUNCHES.poolOf(token_);
        require(key.hooks != address(0), PairMismatch());
        require(!IBankrFeeLedger(LAUNCHES.ledger()).ctoEligible(BankrBuckets.creatorId(poolId)), TakeoverAllowed());
        address q = key.currency0 == token_ ? key.currency1 : key.currency0;
        // Plain ETH is no quote a deal can take: it could neither receive it nor
        // pass it to the treasury. Bankr quotes its launches in tokens.
        require(q != address(0), PairMismatch());
        return q;
    }
}
