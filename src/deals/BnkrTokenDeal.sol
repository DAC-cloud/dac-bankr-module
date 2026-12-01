// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IIndexFactory, PoolKey} from "../bankr/IBankr.sol";
import {IDopplerFees, DopplerPool} from "../bankr/IDoppler.sol";
import {BankrAddresses, TokenDealConfig} from "../BnkrIndexTypes.sol";
import {BnkrTokenDealBase} from "./BnkrTokenDealBase.sol";

/// @title BnkrTokenDeal
/// @notice A token deal for a token Bankr launched through Doppler, as it did
///         until the end of November 2026: paired with a Bankr index, so half
///         of the fees arrive in the index. See BnkrTokenDealBase for what a
///         token deal does.
contract BnkrTokenDeal is BnkrTokenDealBase {
    IIndexFactory public immutable INDEX_FACTORY;
    IDopplerFees public immutable FEES;

    /// The Bankr index the token's pool is quoted in. Half of the fees arrive in it.
    address public index;

    constructor(BankrAddresses memory a) BnkrTokenDealBase(a.rewardsFactory) {
        INDEX_FACTORY = IIndexFactory(a.factory);
        FEES = IDopplerFees(a.dopplerFees);
    }

    function _bindLaunch(bytes calldata dealConfig) internal override returns (TokenTerms memory t) {
        TokenDealConfig memory c = abi.decode(dealConfig, (TokenDealConfig));
        _requirePair(c.token, c.index);
        index = c.index;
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
        _requirePair(token, index);
    }

    /// @dev The token must trade in a Doppler pool that is quoted in a Bankr
    ///      index and whose liquidity is locked for good.
    function _requirePair(address token_, address index_) internal view {
        (address numeraire,,,, uint8 poolStatus,,) = FEES.getState(token_);
        require(
            numeraire == index_ && poolStatus == DopplerPool.STATUS_LOCKED && INDEX_FACTORY.isVault(index_),
            PairMismatch()
        );
    }
}
