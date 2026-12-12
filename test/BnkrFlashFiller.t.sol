// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BnkrFlashFiller} from "../src/periphery/BnkrFlashFiller.sol";
import {IIndexAuctionCallee, Venue} from "../src/bankr/IBankrAuction.sol";

contract Coin is ERC20 {
    constructor(string memory symbol) ERC20(symbol, symbol) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

interface ISwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// A pool that swaps at a fixed rate, the way a Uniswap v3 pool does it: the
/// output first, then the callback, then the input has to be there.
contract FixedPool {
    address public immutable token0;
    address public immutable token1;
    /// token1 per token0, as a fraction.
    uint256 public num;
    uint256 public den;

    /// Ways to misbehave.
    uint256 public takeBps = 10_000; // of the input it is given, how much it takes
    uint256 public billBps = 10_000; // of what it takes, how much it bills
    bool public billOutputSide;
    bool public billTwice;

    constructor(address a, address b, uint256 num_, uint256 den_) {
        (token0, token1, num, den) = (a, b, num_, den_);
    }

    function set(uint256 takeBps_, uint256 billBps_, bool billOutputSide_, bool billTwice_) external {
        (takeBps, billBps, billOutputSide, billTwice) = (takeBps_, billBps_, billOutputSide_, billTwice_);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        require(amountSpecified > 0, "exact input only");
        uint256 amountIn = uint256(amountSpecified) * takeBps / 10_000;
        uint256 amountOut = zeroForOne ? amountIn * num / den : amountIn * den / num;
        (address tokenIn, address tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        IERC20(tokenOut).transfer(recipient, amountOut);

        int256 bill = int256(amountIn * billBps / 10_000);
        (amount0, amount1) =
            zeroForOne ? (int256(amountIn), -int256(amountOut)) : (-int256(amountOut), int256(amountIn));
        (int256 b0, int256 b1) = zeroForOne ? (bill, -int256(amountOut)) : (-int256(amountOut), bill);
        if (billOutputSide) (b0, b1) = zeroForOne ? (-int256(1), bill) : (bill, -int256(1));
        uint256 before = IERC20(tokenIn).balanceOf(address(this));
        ISwapCallback(msg.sender).uniswapV3SwapCallback(b0, b1, data);
        if (billTwice) ISwapCallback(msg.sender).uniswapV3SwapCallback(b0, b1, data);
        if (billBps <= 10_000 && !billOutputSide) {
            require(IERC20(tokenIn).balanceOf(address(this)) >= before + uint256(bill), "unpaid");
        }
    }
}

contract Registry {
    mapping(bytes32 => Venue) internal _venue;
    address[] internal _tokens;
    bytes32[] internal _ids;

    function setVenue(bytes32 id, uint8 kind, address pool, address token0, address token1) external {
        Venue storage v = _venue[id];
        (v.kind, v.pool, v.token0, v.token1) = (kind, pool, token0, token1);
    }

    function setPath(address[] calldata tokens, bytes32[] calldata ids) external {
        (_tokens, _ids) = (tokens, ids);
    }

    function venue(bytes32 id) external view returns (Venue memory) {
        return _venue[id];
    }

    function pairPath(address, address) external view returns (address[] memory, bytes32[] memory, uint16) {
        return (_tokens, _ids, 0);
    }
}

/// The vault's side of a fill, as Bankr's vault does it: the sell token out,
/// the callback, then the buy token has to have come in.
contract Vault {
    address public immutable rebalancer;

    error PaymentShort(address token, uint256 received, uint256 owed);

    constructor() {
        rebalancer = msg.sender;
    }

    function auctionFill(
        uint64 trancheId,
        address sellToken,
        uint256 sellAmount,
        address buyToken,
        uint256 buyAmount,
        address recipient,
        address payer
    ) external returns (uint256 received) {
        require(msg.sender == rebalancer, "rebalancer only");
        uint256 before = IERC20(buyToken).balanceOf(address(this));
        IERC20(sellToken).transfer(recipient, sellAmount);
        IIndexAuctionCallee(payer)
            .indexAuctionCall(msg.sender, trancheId, sellToken, sellAmount, buyToken, buyAmount, "");
        received = IERC20(buyToken).balanceOf(address(this)) - before;
        if (received < buyAmount) revert PaymentShort(buyToken, received, buyAmount);
    }

    /// A vault that calls a filler out of turn.
    function poke(address filler, address rebalancer_, uint64 trancheId, address sellToken, address buyToken) external {
        IIndexAuctionCallee(filler).indexAuctionCall(rebalancer_, trancheId, sellToken, 1, buyToken, 1, "");
    }
}

/// One live tranche at a fixed ask.
contract Auction {
    Vault public immutable vault;
    uint64 public trancheId = 7;
    address public sellToken;
    address public buyToken;
    uint256 public remaining;
    /// The ask: buy token per sell token, as a fraction.
    uint256 public num;
    uint256 public den;
    bool public freezes;
    bytes4 public refusal;

    error WrongTranche();
    error FillSize(uint256 minSell, uint256 maxSell);

    constructor() {
        vault = new Vault();
    }

    function open(address sell, address buy, uint256 amount, uint256 num_, uint256 den_) external {
        (sellToken, buyToken, remaining, num, den) = (sell, buy, amount, num_, den_);
    }

    function setFreezes(bool on) external {
        freezes = on;
    }

    function setRefusal(bytes4 why) external {
        refusal = why;
    }

    function quoteFill(address, uint256 sellAmount, address)
        external
        view
        returns (uint256 buyAmount, uint256 minSell, uint256 maxSell, uint256 priceE18, bytes4 refusal_)
    {
        if (refusal != 0) return (0, 0, 0, 0, refusal);
        (minSell, maxSell) = (remaining / 100, remaining);
        if (sellAmount == 0 || sellAmount > maxSell) return (0, minSell, maxSell, 0, FillSize.selector);
        buyAmount = sellAmount * num / den;
    }

    function fill(address vault_, uint64 id, uint256 sellAmount, uint256, address recipient, bytes calldata)
        external
        returns (uint256 buyAmount, bool frozen)
    {
        require(vault_ == address(vault), "another vault");
        if (id != trancheId) revert WrongTranche();
        if (freezes) return (0, true);
        if (sellAmount == 0 || sellAmount > remaining) revert FillSize(remaining / 100, remaining);
        buyAmount = sellAmount * num / den;
        remaining -= sellAmount;
        vault.auctionFill(id, sellToken, sellAmount, buyToken, buyAmount, recipient, msg.sender);
    }
}

contract BnkrFlashFillerTest is Test {
    Coin internal x = new Coin("X"); // what the index sells
    Coin internal q = new Coin("Q"); // the quote the route crosses
    Coin internal y = new Coin("Y"); // what the index buys
    Registry internal registry = new Registry();
    Auction internal auction = new Auction();
    Vault internal vault;
    BnkrFlashFiller internal filler;
    FixedPool internal poolXQ;
    FixedPool internal poolQY;

    address internal keeper = makeAddr("keeper");
    address internal payee = makeAddr("payee");

    bytes32 internal constant XQ = bytes32(uint256(1));
    bytes32 internal constant QY = bytes32(uint256(2));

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

    function setUp() public {
        vault = auction.vault();
        filler = new BnkrFlashFiller(address(auction), address(registry));

        // The market: 1 X = 2 Q, 1 Q = 3 Y, so 1 X = 6 Y. One pool has X as its token0, the other Y.
        poolXQ = new FixedPool(address(x), address(q), 2, 1);
        poolQY = new FixedPool(address(y), address(q), 1, 3);
        q.mint(address(poolXQ), 1e30);
        y.mint(address(poolQY), 1e30);
        registry.setVenue(XQ, 1, address(poolXQ), address(x), address(q));
        registry.setVenue(QY, 2, address(poolQY), address(y), address(q));
        address[] memory tokens = new address[](3);
        (tokens[0], tokens[1], tokens[2]) = (address(x), address(q), address(y));
        bytes32[] memory ids = new bytes32[](2);
        (ids[0], ids[1]) = (XQ, QY);
        registry.setPath(tokens, ids);

        // The auction: 100 X for sale, asking 5.7 Y each, 5% under the market.
        x.mint(address(vault), 100e18);
        auction.open(address(x), address(y), 100e18, 57, 10);
    }

    function test_fill_paysTheAskAndKeepsTheRest() public {
        vm.expectEmit(address(filler));
        emit Filled(address(vault), 7, keeper, address(x), 100e18, address(y), 570e18, 570e18, 30e18, payee);
        vm.prank(keeper);
        (uint256 sold, uint256 paid, uint256 kept) = filler.fill(address(vault), 7, 100e18, 0, 0, payee);

        assertEq(sold, 100e18);
        assertEq(paid, 570e18);
        assertEq(kept, 30e18);
        assertEq(y.balanceOf(address(vault)), 570e18);
        assertEq(y.balanceOf(payee), 30e18);
        assertEq(x.balanceOf(address(vault)), 0);
        _holdsNothing();
    }

    function test_fill_givesTheIndexItsShareOfTheSurplus() public {
        vm.prank(keeper);
        (, uint256 paid, uint256 kept) = filler.fill(address(vault), 7, 40e18, 2_500, 0, payee);
        // 40 X give 240 Y against an ask of 228: a quarter of the 12 over goes to the index.
        assertEq(paid, 231e18);
        assertEq(kept, 9e18);
        assertEq(y.balanceOf(address(vault)), 231e18);
        assertEq(y.balanceOf(payee), 9e18);
        _holdsNothing();
    }

    function test_fill_canGiveTheIndexAllOfIt() public {
        vm.prank(keeper);
        (, uint256 paid, uint256 kept) = filler.fill(address(vault), 7, 100e18, 10_000, 0, payee);
        assertEq(paid, 600e18);
        assertEq(kept, 0);
        assertEq(y.balanceOf(address(vault)), 600e18);
        assertEq(y.balanceOf(payee), 0);
        _holdsNothing();
    }

    function test_fill_takesNoMoreThanIsLeft() public {
        vm.prank(keeper);
        filler.fill(address(vault), 7, 60e18, 0, 0, payee);
        vm.prank(keeper);
        (uint256 sold,,) = filler.fill(address(vault), 7, type(uint256).max, 0, 0, payee);
        assertEq(sold, 40e18);
        assertEq(auction.remaining(), 0);
        assertEq(y.balanceOf(address(vault)), 570e18);
    }

    function test_fill_revertsWhileTheRouteDoesNotPayTheAsk() public {
        // The ask above the market: 6.1 Y for an X that fetches 6.
        auction.open(address(x), address(y), 100e18, 61, 10);
        vm.expectRevert(abi.encodeWithSelector(BnkrFlashFiller.RouteShort.selector, 600e18, 610e18));
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);
        assertEq(x.balanceOf(address(vault)), 100e18);
    }

    function test_fill_revertsUnderTheCallersFloor() public {
        vm.expectRevert(abi.encodeWithSelector(BnkrFlashFiller.KeptShort.selector, 30e18, 31e18));
        filler.fill(address(vault), 7, 100e18, 0, 31e18, payee);
        // The floor is on the caller's own share, after the index's.
        vm.expectRevert(abi.encodeWithSelector(BnkrFlashFiller.KeptShort.selector, 15e18, 16e18));
        filler.fill(address(vault), 7, 100e18, 5_000, 16e18, payee);
    }

    function test_fill_checksItsArguments() public {
        vm.expectRevert(BnkrFlashFiller.InvalidShare.selector);
        filler.fill(address(vault), 7, 100e18, 10_001, 0, payee);
        vm.expectRevert(BnkrFlashFiller.ZeroAddress.selector);
        filler.fill(address(vault), 7, 100e18, 0, 0, address(0));
        vm.expectRevert(BnkrFlashFiller.ZeroAddress.selector);
        new BnkrFlashFiller(address(0), address(registry));
    }

    function test_fill_saysWhyThereIsNothingToFill() public {
        auction.setRefusal(bytes4(keccak256("TrancheOver()")));
        vm.expectRevert(
            abi.encodeWithSelector(BnkrFlashFiller.NothingToFill.selector, bytes4(keccak256("TrancheOver()")))
        );
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);
    }

    function test_fill_passesOnTheRebalancersRefusal() public {
        vm.expectRevert(Auction.WrongTranche.selector);
        filler.fill(address(vault), 8, 100e18, 0, 0, payee);
    }

    function test_fill_thatFreezesThePlanSellsNothing() public {
        auction.setFreezes(true);
        (uint256 sold, uint256 paid, uint256 kept) = filler.fill(address(vault), 7, 100e18, 0, 0, payee);
        assertEq(sold + paid + kept, 0);
        assertEq(x.balanceOf(address(vault)), 100e18);
        // And leaves nothing behind that would stop the next fill.
        auction.setFreezes(false);
        (sold,,) = filler.fill(address(vault), 7, 100e18, 0, 0, payee);
        assertEq(sold, 100e18);
    }

    function test_whatWasSentHereByMistakeIsLeftAlone() public {
        y.mint(address(filler), 1_000e18);
        x.mint(address(filler), 5e18);
        vm.prank(keeper);
        (, uint256 paid, uint256 kept) = filler.fill(address(vault), 7, 100e18, 0, 0, payee);
        assertEq(paid, 570e18);
        assertEq(kept, 30e18);
        assertEq(y.balanceOf(payee), 30e18);
        assertEq(y.balanceOf(address(filler)), 1_000e18);
        assertEq(x.balanceOf(address(filler)), 5e18);
    }

    function test_onlyTheFillsOwnVaultCallsBack() public {
        // Nobody, outside a fill.
        vm.expectRevert(BnkrFlashFiller.UnexpectedCallback.selector);
        filler.indexAuctionCall(address(auction), 7, address(x), 1, address(y), 1, "");
        vm.expectRevert(BnkrFlashFiller.UnexpectedCallback.selector);
        vault.poke(address(filler), address(auction), 7, address(x), address(y));
        vm.expectRevert(BnkrFlashFiller.UnexpectedCallback.selector);
        filler.uniswapV3SwapCallback(1, -1, "");
    }

    function test_aFillThroughAnotherRebalancerIsNotAnswered() public {
        // A vault of somebody else's auction, filled through this filler's own: the rebalancer refuses it first.
        address stranger = address(new Auction().vault());
        vm.expectRevert("another vault");
        filler.fill(stranger, 7, 100e18, 0, 0, payee);
    }

    function test_aV4VenueIsRefused() public {
        registry.setVenue(QY, 3, address(0), address(y), address(q));
        vm.expectRevert(abi.encodeWithSelector(BnkrFlashFiller.VenueNotSupported.selector, QY));
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);
    }

    function test_aRouteThatLeadsElsewhereIsRefused() public {
        // The registry names a venue of two other tokens for the second hop.
        registry.setVenue(QY, 1, address(poolXQ), address(x), address(q));
        vm.expectRevert(abi.encodeWithSelector(BnkrFlashFiller.BrokenRoute.selector, QY));
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);

        address[] memory tokens = new address[](2);
        (tokens[0], tokens[1]) = (address(x), address(q));
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = XQ;
        registry.setPath(tokens, ids);
        vm.expectRevert(abi.encodeWithSelector(BnkrFlashFiller.BrokenRoute.selector, bytes32(0)));
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);
    }

    function test_aPoolThatTakesPartOfTheInputIsRefused() public {
        poolXQ.set(9_000, 10_000, false, false);
        vm.expectRevert(abi.encodeWithSelector(BnkrFlashFiller.PartialSwap.selector, XQ));
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);
    }

    function test_aPoolCannotBillMoreOrTwiceOrTheOtherToken() public {
        poolXQ.set(10_000, 10_001, false, false);
        vm.expectRevert(BnkrFlashFiller.UnexpectedCallback.selector);
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);

        poolXQ.set(10_000, 10_000, false, true);
        vm.expectRevert(BnkrFlashFiller.UnexpectedCallback.selector);
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);

        poolXQ.set(10_000, 10_000, true, false);
        vm.expectRevert(BnkrFlashFiller.UnexpectedCallback.selector);
        filler.fill(address(vault), 7, 100e18, 0, 0, payee);
    }

    function testFuzz_fill_everyUnitIsAccountedFor(uint256 sell, uint16 share, uint256 askNum) public {
        sell = bound(sell, 1e18, 100e18);
        share = uint16(bound(share, 0, 10_000));
        askNum = bound(askNum, 1, 60); // an ask of 0.1 to 6.0 Y per X, at or under the market
        auction.open(address(x), address(y), 100e18, askNum, 10);

        vm.prank(keeper);
        (uint256 sold, uint256 paid, uint256 kept) = filler.fill(address(vault), 7, sell, share, 0, payee);

        uint256 routed = sold * 6;
        uint256 asked = sold * askNum / 10;
        assertEq(paid + kept, routed, "the route's whole output is paid out");
        assertGe(paid, asked, "the index gets its ask");
        assertEq(paid - asked, (routed - asked) * share / 10_000, "and its share of the rest");
        assertEq(y.balanceOf(address(vault)), paid);
        assertEq(y.balanceOf(payee), kept);
        _holdsNothing();
    }

    function _holdsNothing() internal view {
        assertEq(x.balanceOf(address(filler)), 0);
        assertEq(q.balanceOf(address(filler)), 0);
        assertEq(y.balanceOf(address(filler)), 0);
    }
}
