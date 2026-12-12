// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// The filling side of Bankr's rebalance auctions on Base, trimmed from the
// verified sources of the rebalancer (0x6Eb0…cb66), the index vault and the
// component registry. Only what a filler calls is declared; shapes match the
// deployed contracts exactly.

/// A trading venue of the registry. `kind`: 0 none (the component is the
/// quote), 1 Uniswap v3, 2 Slipstream, 3 Uniswap v4.
struct Venue {
    uint8 kind;
    address pool; // v3 and Slipstream
    address factory;
    address token0;
    address token1;
    uint24 fee;
    int24 tickSpacing;
    address hooks; // v4 only
    uint24 keyFee; // v4 only
    uint128 depth2PctUsdE18;
    uint128 maxRebalanceTradeUsdE18;
    uint32 revision;
}

interface IRebalancerAuction {
    /// The vault sends `sellAmount` of the live tranche's sell token to
    /// `recipient`, calls `indexAuctionCall` on msg.sender with `data`, then
    /// requires the buy token. `frozen`: the fill found a reason to freeze the
    /// plan instead, and sold nothing.
    function fill(
        address vault,
        uint64 trancheId,
        uint256 sellAmount,
        uint256 maxBuyAmount,
        address recipient,
        bytes calldata data
    ) external returns (uint256 buyAmount, bool frozen);

    /// What a fill of `sellAmount` would owe at this moment, the range a fill
    /// may sell, and why it would be refused (an error's selector; zero: it
    /// would fill). Never reverts.
    function quoteFill(address vault, uint256 sellAmount, address filler)
        external
        view
        returns (uint256 buyAmount, uint256 minSell, uint256 maxSell, uint256 priceE18, bytes4 refusal);
}

/// What a filler implements. The vault calls it inside a fill, after the sell
/// token has reached the fill's recipient; before it returns, the vault must
/// have received at least `buyAmount` of `buyToken`.
interface IIndexAuctionCallee {
    function indexAuctionCall(
        address rebalancer,
        uint64 trancheId,
        address sellToken,
        uint256 sellAmount,
        address buyToken,
        uint256 buyAmount,
        bytes calldata data
    ) external;
}

interface IRouteRegistry {
    /// The route the auction priced from `x` to `y`: `tokens[i]` to
    /// `tokens[i + 1]` on venue `ids[i]`. Reverts where there is none.
    function pairPath(address x, address y)
        external
        view
        returns (address[] memory tokens, bytes32[] memory ids, uint16 feeBps);
    function venue(bytes32 venueId) external view returns (Venue memory);
}

/// Uniswap v3 pools and Slipstream pools alike: the same `swap`, and the same
/// callback on whoever called it.
interface ISwapPool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}
