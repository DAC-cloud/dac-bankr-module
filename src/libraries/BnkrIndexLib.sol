// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {
    IRebalancer,
    IFeeSplitter,
    IIndexHook,
    IIndexLens,
    IUniversalRouter,
    IPermit2Allowance,
    PoolKey
} from "../bankr/IBankr.sol";
import {BankrTrade} from "../bankr/BankrTrade.sol";

/// @notice Deal logic kept in a linked library so the deal contracts stay under
///         the contract size limit. Every function runs in the deal's own context
///         (delegatecall), like the kernel's DealCellGovernanceLib.
library BnkrIndexLib {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    error NavUnavailable();

    struct BuyContext {
        IUniversalRouter router;
        address permit2;
        IERC20 usdc;
        IIndexHook hook;
        IIndexLens lens;
    }

    /// @notice Buys index shares with `amount` USDC held by the deal and returns
    ///         how many arrived. Shares are minted at NAV, so NAV sets the price
    ///         floor; `toleranceBps` covers the index fee and slippage. USDC is
    ///         taken at $1.
    function buy(BuyContext memory c, address vault, uint256 amount, uint256 toleranceBps)
        public
        returns (uint256 bought)
    {
        (,, uint256 navPerShareE18, bool complete) = c.lens.navUsdE18(vault);
        require(complete && navPerShareE18 > 0, NavUnavailable());
        uint256 minShares = Math.mulDiv(amount, 1e30, navPerShareE18) * (BPS - toleranceBps) / BPS;

        // Exact amount, usable in this block only.
        c.usdc.forceApprove(c.permit2, amount);
        IPermit2Allowance(c.permit2)
            .approve(address(c.usdc), address(c.router), uint160(amount), uint48(block.timestamp));

        (PoolKey memory key,) = c.hook.poolsOf(vault);
        uint256 before = IERC20(vault).balanceOf(address(this));
        BankrTrade.swapExactIn(c.router, key, address(c.usdc), uint128(amount), uint128(minShares), block.timestamp);
        bought = IERC20(vault).balanceOf(address(this)) - before;
    }

    /// @notice Hands whatever control the deal holds over `vault` to `to`, with
    ///         the fees that accrued to the deal meanwhile.
    /// @dev Bankr's rebalancer handover is two-step: `to` still has to accept it.
    function releaseRoles(
        IRebalancer rebalancer,
        IFeeSplitter feeSplitter,
        address vault,
        address to,
        address usdc,
        address weth
    ) public {
        if (rebalancer.rebalancerOf(vault) == address(this)) rebalancer.transferRebalancer(vault, to);
        if (feeSplitter.creatorRecipientOf(vault) == address(this)) feeSplitter.setCreatorRecipient(vault, to);
        if (feeSplitter.claimable(address(this), usdc) > 0) feeSplitter.claimTo(usdc, to);
        if (feeSplitter.claimable(address(this), weth) > 0) feeSplitter.claimTo(weth, to);
    }

    /// @notice True when `live` and `expected` hold the same addresses, in any order.
    function sameSet(address[] memory live, address[] memory expected) public pure returns (bool) {
        // Both ways: a repeated address in one list must not stand in for one missing from it.
        return live.length == expected.length && _contains(live, expected) && _contains(expected, live);
    }

    /// @dev True when every address of `needles` is somewhere in `haystack`.
    function _contains(address[] memory haystack, address[] memory needles) private pure returns (bool) {
        for (uint256 i = 0; i < needles.length; i++) {
            bool found;
            for (uint256 j = 0; j < haystack.length; j++) {
                if (haystack[j] == needles[i]) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        return true;
    }
}
