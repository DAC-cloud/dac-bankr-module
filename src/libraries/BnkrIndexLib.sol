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
    IIndexVault,
    IUniversalRouter,
    IPermit2Allowance,
    PoolKey
} from "../bankr/IBankr.sol";
import {BankrTrade} from "../bankr/BankrTrade.sol";
import {IDealCellAdapter} from "dac-cloud/kernel/interfaces/IDealCellAdapter.sol";

/// @notice Deal logic kept in a linked library so the deal contracts stay under
///         the contract size limit. Every function runs in the deal's own context
///         (delegatecall), like the kernel's DealCellGovernanceLib.
library BnkrIndexLib {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    /// The deals' own event, emitted from here in a deal's name.
    event FeesClaimed(address indexed token, uint256 amount, uint256 toHolders, uint256 toTreasury);

    error NavUnavailable();
    error IndexTermsMismatch();
    error ComponentsMismatch();
    error IndexUnsettled();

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

    /// @notice Collects the index fees owed to the deal in `token` and passes
    ///         them on: the holders' share to their rewards contract, the rest
    ///         to the DAC treasury through the DealCell.
    /// @dev A deal calls this once for each currency, inside `try`: fees in a
    ///      currency that cannot move just now (its issuer refuses the
    ///      treasury, say) stay at Bankr, owed to the deal, and hold up
    ///      neither the other currency nor the index's way back.
    function claimFee(
        IFeeSplitter feeSplitter,
        address token,
        address rewards,
        uint256 holderShareBps,
        address dealCell
    ) public {
        if (feeSplitter.claimable(address(this), token) == 0) return;

        uint256 amount = feeSplitter.claim(token);
        uint256 toHolders = amount * holderShareBps / BPS;
        uint256 rest = amount - toHolders;
        if (toHolders > 0) IERC20(token).safeTransfer(rewards, toHolders);
        if (rest > 0) {
            IERC20(token).forceApprove(dealCell, rest);
            IDealCellAdapter(dealCell).transferCapital(token, rest);
        }
        emit FeesClaimed(token, amount, toHolders, rest);
    }

    /// @notice Hands whatever control the deal holds over `vault` back: the
    ///         rebalancer role to `to`, the fee-recipient role to `feeTo`.
    ///         With `withFees`, the fees that accrued to the deal meanwhile go
    ///         to `feeTo` too: a deal that never ran passes them on, one that
    ///         ran keeps them for the DAC. Bankr keeps the two roles apart, and
    ///         so they may have come from two parties.
    /// @dev Bankr's rebalancer handover is two-step: `to` still has to accept it.
    ///      Bankr refuses a fee recipient that could never claim (one of its own
    ///      contracts, an index). Should `feeTo` have become one, the fee role
    ///      goes with the index instead; should Bankr refuse both, or a
    ///      currency refuse both, the role or the fees stay with the deal and
    ///      the call can be repeated. Giving the index back never fails on its
    ///      fees.
    function releaseRoles(
        IRebalancer rebalancer,
        IFeeSplitter feeSplitter,
        address vault,
        address to,
        address feeTo,
        address usdc,
        address weth,
        bool withFees
    ) public {
        if (rebalancer.rebalancerOf(vault) == address(this)) rebalancer.transferRebalancer(vault, to);
        if (feeSplitter.creatorRecipientOf(vault) == address(this)) {
            try feeSplitter.setCreatorRecipient(vault, feeTo) {}
            catch {
                try feeSplitter.setCreatorRecipient(vault, to) {} catch {}
            }
        }
        if (!withFees) return;
        _claimTo(feeSplitter, usdc, feeTo, to);
        _claimTo(feeSplitter, weth, feeTo, to);
    }

    function _claimTo(IFeeSplitter feeSplitter, address token, address feeTo, address to) private {
        if (feeSplitter.claimable(address(this), token) == 0) return;
        try feeSplitter.claimTo(token, feeTo) {}
        catch {
            try feeSplitter.claimTo(token, to) {} catch {}
        }
    }

    /// @notice Reverts while the index is in the middle of a trade of this very
    ///         transaction: Bankr then reports no value for it, and whoever
    ///         sends the transaction would decide that the deal's funding is
    ///         not invested and that its evaluators take no start.
    function requireSettled(address vault) public view {
        require(!IIndexVault(vault).isLocked() && IIndexVault(vault).pendingSold() == 0, IndexUnsettled());
    }

    /// @notice Reverts unless the live index has the fee terms a deal's terms
    ///         name and, where they name any, exactly those components.
    function checkTerms(
        IIndexHook hook,
        IFeeSplitter feeSplitter,
        address vault,
        uint16 feeBps,
        uint16 creatorShareBps,
        address[] storage components
    ) public view {
        require(
            hook.feeBpsOf(vault) == feeBps && feeSplitter.creatorShareBpsOf(vault) == creatorShareBps,
            IndexTermsMismatch()
        );
        require(components.length == 0 || sameSet(IIndexVault(vault).components(), components), ComponentsMismatch());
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
