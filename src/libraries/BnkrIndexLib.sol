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
import {IDealCell} from "dac-cloud/interfaces/IDealCell.sol";
import {DACErrorsLib} from "dac-cloud/interfaces/DACErrorsLib.sol";
import {IDealManagerAdapter} from "dac-cloud/kernel/interfaces/IDealManagerAdapter.sol";

/// What the module's index evaluators offer for taking their start.
interface IStartable {
    function start() external;
}

/// @notice Deal logic kept in a linked library so the deal contracts stay under
///         the contract size limit. Every function runs in the deal's own context
///         (delegatecall), like the kernel's DealCellGovernanceLib.
library BnkrIndexLib {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    error NavUnavailable();
    error IndexTermsMismatch();
    error ComponentsMismatch();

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

    /// @notice Hands whatever control the deal holds over `vault` back: the
    ///         rebalancer role to `to`, the fee-recipient role to `feeTo`, with
    ///         the fees that accrued to the deal meanwhile. Bankr keeps the two
    ///         roles apart, and so they may have come from two parties.
    /// @dev Bankr's rebalancer handover is two-step: `to` still has to accept it.
    ///      Bankr refuses a fee recipient that could never claim (one of its own
    ///      contracts, an index). Should `feeTo` have become one, the fee role
    ///      goes with the index instead: giving the index back must not fail on it.
    function releaseRoles(
        IRebalancer rebalancer,
        IFeeSplitter feeSplitter,
        address vault,
        address to,
        address feeTo,
        address usdc,
        address weth
    ) public {
        if (rebalancer.rebalancerOf(vault) == address(this)) rebalancer.transferRebalancer(vault, to);
        if (feeSplitter.creatorRecipientOf(vault) == address(this)) {
            try feeSplitter.setCreatorRecipient(vault, feeTo) {}
            catch {
                feeSplitter.setCreatorRecipient(vault, to);
            }
        }
        _claimTo(feeSplitter, usdc, feeTo, to);
        _claimTo(feeSplitter, weth, feeTo, to);
    }

    function _claimTo(IFeeSplitter feeSplitter, address token, address feeTo, address to) private {
        if (feeSplitter.claimable(address(this), token) == 0) return;
        try feeSplitter.claimTo(token, feeTo) {}
        catch {
            feeSplitter.claimTo(token, to);
        }
    }

    /// @notice Has the deal's evaluators take their start. Called by the deal
    ///         while the DAC approves it.
    /// @dev The kernel calls an evaluator's activation hook itself, with a fixed
    ///      allowance of gas and no word about a failure. Reading the price of an
    ///      index takes Bankr's lens some 90,000 gas an asset, so for a dozen
    ///      assets the hook runs out and no start is taken, although every price
    ///      was there. Called from here an evaluator has the gas it needs; the
    ///      kernel's own call then finds the start taken. An evaluator that
    ///      cannot start now (no complete price), or that has no such call (the
    ///      core module's), is passed over: the approval must not depend on it.
    ///      The time unlock has nothing to take: its `start` only reads.
    ///
    ///      A failure for want of gas is another matter: that is the sender's
    ///      doing, and passing it over would let whoever executes the approval
    ///      skip the start by sending too little, and pick it later. A call
    ///      that runs out of gas leaves its caller a 64th of what it had; any
    ///      other failure leaves nearly all of it. So a failed start that left
    ///      less than an eighth of the gas in hand reverts the approval, which
    ///      then takes more gas, and a wallet's estimate finds how much. No
    ///      amount of gas is fixed here: an index of any size starts in time.
    function startEvaluators(address dealCell) public {
        address[] memory evaluators = IDealManagerAdapter(IDealCell(dealCell).manager()).state(dealCell).evaluators;
        for (uint256 i = 0; i < evaluators.length; i++) {
            if (evaluators[i].code.length == 0) continue;
            uint256 inHand = gasleft();
            try IStartable(evaluators[i]).start() {}
            catch {
                require(gasleft() > inHand / 8, DACErrorsLib.InsufficientGas());
            }
        }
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
