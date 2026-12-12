// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IIndexAuctionCallee, IRebalancerAuction, IRouteRegistry, ISwapPool, Venue} from "../bankr/IBankrAuction.sol";

/// @title BnkrFlashFiller: fills a Bankr rebalance auction with no capital
/// @notice A Bankr index rebalances by auction: its rebalancer sells a tranche
///         of one component for another at a price that falls with time, and
///         whoever fills it is handed the sell token first and has to pay the
///         buy token before the call returns. Only a contract can do that.
///
///         This one is anybody's to call. It takes the sell token, swaps it
///         for the buy token along the route Bankr's own registry priced the
///         auction on (`pairPath`: the same venues Bankr's backstop filler
///         trades on), pays the index what the auction asks, and splits what
///         is left over between the index and the caller, as the caller says.
///         A fill that the route cannot pay for reverts as a whole, so a
///         caller risks the gas and nothing else.
///
///         It has no owner, no settings and nothing at rest: every amount is
///         measured as a difference within the one fill, so what somebody
///         sends here by mistake is neither paid out nor in anybody's way.
///
/// @dev Routes over Uniswap v3 and Slipstream venues. A route that crosses a
///      Uniswap v4 venue is refused (`VenueNotSupported`).
contract BnkrFlashFiller is IIndexAuctionCallee {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    /// The furthest a v3 swap may move the price: an exact-input swap that
    /// stops short of its input is refused instead (`PartialSwap`).
    uint160 private constant MIN_SQRT_PRICE = 4295128739;
    uint160 private constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342;
    uint256 private constant BPS = 10_000;

    IRebalancerAuction public immutable REBALANCER;
    IRouteRegistry public immutable REGISTRY;

    // The fill in flight. All of it lives for one transaction.
    bool private transient _busy;
    address private transient _vault; // cleared by the vault's one callback
    uint64 private transient _tranche;
    uint16 private transient _vaultShareBps;
    address private transient _sellToken;
    address private transient _buyToken;
    uint256 private transient _asked;
    uint256 private transient _paid;
    uint256 private transient _kept;

    // The swap in flight: the one pool that may bill, once, for one token and at most so much.
    address private transient _pool;
    address private transient _payToken;
    bool private transient _payZero;
    uint256 private transient _maxOwed;
    uint256 private transient _billed;

    /// @param asked What the auction asked for `sold`, in `buyToken`.
    /// @param paid What the index received: `asked` and its share of the surplus.
    /// @param kept The caller's share of the surplus, sent to `to`.
    event Filled(
        address indexed vault,
        uint64 indexed trancheId,
        address indexed by,
        address sellToken,
        uint256 sold,
        address buyToken,
        uint256 asked,
        uint256 paid,
        uint256 kept,
        address to
    );

    error ZeroAddress();
    error Busy();
    error InvalidShare();
    /// A callback that is not part of this contract's own fill or swap.
    error UnexpectedCallback();
    /// Nothing is left of the tranche to fill, or the auction refuses a fill just now (its error's selector).
    error NothingToFill(bytes4 refusal);
    /// The route crosses a venue this contract cannot trade on (Uniswap v4).
    error VenueNotSupported(bytes32 venueId);
    /// The registry's route does not lead from the sell token to the buy token.
    error BrokenRoute(bytes32 venueId);
    /// A swap that did not take its whole input, or gave nothing.
    error PartialSwap(bytes32 venueId);
    /// The route gave less than the auction asks: the price has not fallen far enough to cover the venues' fees.
    error RouteShort(uint256 routed, uint256 asked);
    /// The caller's share came to less than the caller asked for.
    error KeptShort(uint256 kept, uint256 minKept);

    constructor(address rebalancer, address registry) {
        require(rebalancer != address(0) && registry != address(0), ZeroAddress());
        REBALANCER = IRebalancerAuction(rebalancer);
        REGISTRY = IRouteRegistry(registry);
    }

    /// @notice Fills the live tranche of `vault`, or part of it.
    /// @param trancheId The tranche meant: a fill sent for one that has ended is refused by the rebalancer.
    /// @param sellAmount How much of the sell token to take, in its units. More than is left takes what is left.
    /// @param vaultShareBps The index's share of what the route yields above the auction's ask, in bps: 10000 gives
    ///        the index all of it, 0 leaves all of it to the caller.
    /// @param minKept The least the caller's share may come to, in the buy token's units; less reverts the fill.
    /// @param to Where the caller's share goes.
    /// @return sold What was taken of the sell token. Zero: the rebalancer froze the plan instead of filling.
    /// @return paid What the index received of the buy token.
    /// @return kept What went to `to`.
    function fill(
        address vault,
        uint64 trancheId,
        uint256 sellAmount,
        uint16 vaultShareBps,
        uint256 minKept,
        address to
    ) external returns (uint256 sold, uint256 paid, uint256 kept) {
        require(!_busy, Busy());
        require(to != address(0), ZeroAddress());
        require(vaultShareBps <= BPS, InvalidShare());

        // What is left falls from block to block while an index's holder fee vests: take no more than is there now.
        (,, uint256 maxSell,, bytes4 refusal) = REBALANCER.quoteFill(vault, 0, address(this));
        sold = sellAmount < maxSell ? sellAmount : maxSell;
        require(sold != 0, NothingToFill(refusal));

        _busy = true;
        (_vault, _tranche, _vaultShareBps) = (vault, trancheId, vaultShareBps);
        // No cap on the ask here: the callback refuses a fill the route does not pay for.
        (, bool frozen) = REBALANCER.fill(vault, trancheId, sold, type(uint256).max, address(this), "");
        bool called = _vault == address(0);
        _vault = address(0);
        _busy = false;
        // The rebalancer found a reason to freeze the plan: nothing was sold, and that stands.
        if (frozen || !called) return (0, 0, 0);

        (paid, kept) = (_paid, _kept);
        require(kept >= minKept, KeptShort(kept, minKept));
        if (kept != 0) IERC20(_buyToken).safeTransfer(to, kept);
        _emitFilled(vault, trancheId, sold, to);
    }

    function _emitFilled(address vault, uint64 trancheId, uint256 sold, address to) private {
        emit Filled(vault, trancheId, msg.sender, _sellToken, sold, _buyToken, _asked, _paid, _kept, to);
    }

    /// @inheritdoc IIndexAuctionCallee
    /// @dev Only the vault of the fill in flight, once, from this contract's rebalancer and for its tranche.
    function indexAuctionCall(
        address rebalancer,
        uint64 trancheId,
        address sellToken,
        uint256 sellAmount,
        address buyToken,
        uint256 buyAmount,
        bytes calldata
    ) external {
        address vault = _vault;
        require(
            vault != address(0) && msg.sender == vault && rebalancer == address(REBALANCER) && trancheId == _tranche,
            UnexpectedCallback()
        );
        _vault = address(0);

        IERC20 out = IERC20(buyToken);
        uint256 before = out.balanceOf(address(this));
        _route(sellToken, sellAmount, buyToken);
        uint256 routed = out.balanceOf(address(this)) - before;
        require(routed >= buyAmount, RouteShort(routed, buyAmount));

        uint256 paid = buyAmount + (routed - buyAmount) * _vaultShareBps / BPS;
        out.safeTransfer(vault, paid);
        (_sellToken, _buyToken, _asked, _paid, _kept) = (sellToken, buyToken, buyAmount, paid, routed - paid);
    }

    /// @notice The swap callback of Uniswap v3 and Slipstream pools: only the pool of the swap in flight, once,
    ///         for the token that swap pays in and for no more than its input.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address pool = _pool;
        require(pool != address(0) && msg.sender == pool, UnexpectedCallback());
        bool zeroOwed = amount0Delta > 0;
        require(zeroOwed != (amount1Delta > 0) && zeroOwed == _payZero, UnexpectedCallback());
        // The billed side was just checked positive.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 owed = uint256(zeroOwed ? amount0Delta : amount1Delta);
        require(owed <= _maxOwed, UnexpectedCallback());
        _pool = address(0);
        _billed = owed;
        IERC20(_payToken).safeTransfer(msg.sender, owed);
    }

    /*//////////////////////////////////////////////////////////////
                                 ROUTE
    //////////////////////////////////////////////////////////////*/

    /// The registry's route from `x` to `y`, hop by hop, each an exact-input swap of all the hop before it gave.
    function _route(address x, uint256 amountIn, address y) private {
        (address[] memory tokens, bytes32[] memory ids,) = REGISTRY.pairPath(x, y);
        uint256 hops = ids.length;
        require(hops != 0 && tokens.length == hops + 1 && tokens[0] == x && tokens[hops] == y, BrokenRoute(bytes32(0)));
        uint256 amount = amountIn;
        for (uint256 i; i < hops; ++i) {
            amount = _hop(ids[i], tokens[i], tokens[i + 1], amount);
        }
    }

    function _hop(bytes32 id, address tokenIn, address tokenOut, uint256 amountIn) private returns (uint256 amountOut) {
        Venue memory v = REGISTRY.venue(id);
        require(v.kind == 1 || v.kind == 2, VenueNotSupported(id));
        bool zeroForOne = tokenIn == v.token0;
        require(zeroForOne ? tokenOut == v.token1 : (tokenIn == v.token1 && tokenOut == v.token0), BrokenRoute(id));

        uint256 before = IERC20(tokenOut).balanceOf(address(this));
        (_pool, _payToken, _payZero, _maxOwed, _billed) = (v.pool, tokenIn, zeroForOne, amountIn, 0);
        (int256 amount0, int256 amount1) = ISwapPool(v.pool)
            .swap(
                address(this), zeroForOne, amountIn.toInt256(), zeroForOne ? MIN_SQRT_PRICE + 1 : MAX_SQRT_PRICE - 1, ""
            );
        _pool = address(0);

        // The whole input went in, and what came out is what arrived here.
        require(_billed == amountIn && (zeroForOne ? amount0 : amount1) == amountIn.toInt256(), PartialSwap(id));
        amountOut = IERC20(tokenOut).balanceOf(address(this)) - before;
        require(amountOut != 0, PartialSwap(id));
    }
}
