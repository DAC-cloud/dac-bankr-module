// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IndexHolderRewards, IndexHolderRewardsFactory} from "../src/rewards/IndexHolderRewards.sol";

contract TestToken is ERC20 {
    uint8 internal immutable _decimals;

    constructor(string memory symbol_, uint8 decimals_) ERC20(symbol_, symbol_) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Burns 1% of every transfer.
contract FeeOnTransferToken is TestToken {
    constructor() TestToken("FOT", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

/// @dev Refuses transfers to blocked accounts, like a stablecoin blocklist.
contract BlockableToken is TestToken {
    mapping(address => bool) public blocked;

    constructor() TestToken("BLK", 6) {}

    function setBlocked(address account, bool isBlocked) external {
        blocked[account] = isBlocked;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(!blocked[to], "blocked");
        super._update(from, to, value);
    }
}

contract IndexHolderRewardsTest is Test {
    IndexHolderRewards rewards;
    TestToken shares; // index share token, 18 decimals
    TestToken usdc; // 6 decimals
    TestToken main; // 18 decimals

    address deal_ = makeAddr("deal");
    address sponsor = makeAddr("sponsor");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    uint64 constant DAY = 1 days;

    function setUp() public {
        vm.warp(1_800_000_000);

        shares = new TestToken("IDX", 18);
        usdc = new TestToken("USDC", 6);
        main = new TestToken("MAIN", 18);

        IndexHolderRewardsFactory factory = new IndexHolderRewardsFactory();
        vm.prank(deal_);
        rewards = IndexHolderRewards(factory.deploy(address(shares)));
        assertEq(rewards.deal(), deal_);
        assertEq(address(rewards.stakingToken()), address(shares));

        vm.startPrank(deal_);
        rewards.allowToken(address(usdc), address(0), 1e6); // anyone may fund USDC programs
        rewards.allowToken(address(main), deal_, 0); // deal-only
        vm.stopPrank();

        address[4] memory holders = [alice, bob, carol, sponsor];
        for (uint256 i = 0; i < holders.length; i++) {
            shares.mint(holders[i], 1_000_000e18);
            vm.prank(holders[i]);
            shares.approve(address(rewards), type(uint256).max);
        }
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    function _open(address funder, TestToken token, uint256 amount, uint64 start, uint64 duration)
        internal
        returns (uint256 id)
    {
        token.mint(funder, amount);
        vm.startPrank(funder);
        token.approve(address(rewards), amount);
        id = rewards.openProgram(address(token), amount, start, duration);
        vm.stopPrank();
    }

    function _stake(address who, uint256 amount) internal {
        vm.prank(who);
        rewards.stake(amount);
    }

    function _withdraw(address who, uint256 amount) internal {
        vm.prank(who);
        rewards.withdraw(amount);
    }

    function _claim(address who, TestToken token) internal returns (uint256 paid) {
        uint256 before = token.balanceOf(who);
        vm.prank(who);
        rewards.getReward(address(token));
        paid = token.balanceOf(who) - before;
    }

    /*//////////////////////////////////////////////////////////////
                             STREAM ACCOUNTING
    //////////////////////////////////////////////////////////////*/

    function test_singleStaker_earnsWholeProgram() public {
        _stake(alice, 10e18);
        _open(sponsor, usdc, 3_000e6, 0, 30 * DAY);

        vm.warp(block.timestamp + 15 * DAY);
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 1_500e6, 1);

        vm.warp(block.timestamp + 15 * DAY);
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 3_000e6, 1);

        // Nothing more after the end.
        vm.warp(block.timestamp + 100 * DAY);
        assertApproxEqAbs(_claim(alice, usdc), 3_000e6, 1);
        assertEq(rewards.earned(alice, address(usdc)), 0);
    }

    function test_twoStakers_proRataAcrossBoundaries() public {
        uint256 t0 = block.timestamp;
        _stake(alice, 10e18);
        _open(sponsor, usdc, 3_000e6, 0, 30 * DAY);

        vm.warp(t0 + 10 * DAY);
        _stake(bob, 30e18); // alice now holds 25%

        vm.warp(t0 + 20 * DAY);
        _withdraw(alice, 10e18); // bob alone

        vm.warp(t0 + 30 * DAY);
        // days 0-10: alice 1000. days 10-20: alice 250, bob 750. days 20-30: bob 1000.
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 1_250e6, 2);
        assertApproxEqAbs(rewards.earned(bob, address(usdc)), 1_750e6, 2);

        uint256 paid = _claim(alice, usdc) + _claim(bob, usdc);
        assertLe(paid, 3_000e6, "never pays more than funded");
        assertApproxEqAbs(paid, 3_000e6, 3);
    }

    function test_stakeAndWithdrawInOneBlock_earnsNothing() public {
        _stake(alice, 10e18);
        _open(sponsor, usdc, 3_000e6, 0, 30 * DAY);
        vm.warp(block.timestamp + 5 * DAY);

        _stake(bob, 1_000_000e18);
        _withdraw(bob, 1_000_000e18);

        assertEq(rewards.earned(bob, address(usdc)), 0);
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 500e6, 1);
    }

    function test_severalTokens_differentDecimals() public {
        _stake(alice, 10e18);
        _stake(bob, 10e18);
        _open(sponsor, usdc, 600e6, 0, 30 * DAY);
        _open(deal_, main, 9_000e18, 0, 10 * DAY);

        vm.warp(block.timestamp + 10 * DAY);
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 100e6, 1);
        assertApproxEqAbs(rewards.earned(alice, address(main)), 4_500e18, 1e3);

        vm.prank(alice);
        rewards.getReward();
        assertApproxEqAbs(usdc.balanceOf(alice), 100e6, 1);
        assertApproxEqAbs(main.balanceOf(alice), 4_500e18, 1e3);

        vm.warp(block.timestamp + 20 * DAY);
        vm.prank(bob);
        rewards.exit();
        assertApproxEqAbs(usdc.balanceOf(bob), 300e6, 1);
        assertApproxEqAbs(main.balanceOf(bob), 4_500e18, 1e3);
        assertEq(shares.balanceOf(bob), 1_000_000e18, "stake returned");
    }

    function test_futureStart() public {
        _stake(alice, 10e18);
        uint64 start = uint64(block.timestamp + 7 * DAY);
        _open(sponsor, usdc, 700e6, start, 7 * DAY);

        vm.warp(start);
        assertEq(rewards.earned(alice, address(usdc)), 0, "nothing before the start");
        vm.warp(start + 1 * DAY);
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 100e6, 1);
    }

    function test_smallStream_survivesFrequentUpdates() public {
        // 10 USDC over 30 days is under 4 units a second, against a million shares.
        // Every stake below advances the accumulator; nothing may round away.
        _stake(alice, 1_000_000e18);
        _open(sponsor, usdc, 10e6, 0, 30 * DAY);

        uint256 steps = 500;
        for (uint256 i = 0; i < steps; i++) {
            vm.warp(block.timestamp + 2);
            _stake(bob, 1);
        }

        uint256 expected = uint256(10e6) * (steps * 2) / (30 * DAY);
        assertGt(expected, 3_000, "sanity: the stream produced something measurable");
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), expected, 2);
    }

    function test_endedProgram_stillPaysSomeoneWhoSettlesLate() public {
        _stake(alice, 10e18);
        uint256 id = _open(sponsor, usdc, 300e6, 0, 3 * DAY);

        vm.warp(block.timestamp + 10 * DAY);
        _stake(bob, 10e18); // advances accounting and drops the finished program
        assertEq(rewards.livePrograms().length, 0);
        (,,,, uint256 amount, uint256 emitted,) = rewards.programs(id);
        assertEq(emitted, amount);

        _withdraw(alice, 10e18);
        assertApproxEqAbs(_claim(alice, usdc), 300e6, 1);
        assertEq(rewards.earned(bob, address(usdc)), 0, "bob arrived after the end");
    }

    /*//////////////////////////////////////////////////////////////
                           NOBODY STAKED / RECLAIM
    //////////////////////////////////////////////////////////////*/

    function test_zeroStakePeriod_goesBackToFunder() public {
        uint256 t0 = block.timestamp;
        uint256 id = _open(sponsor, usdc, 3_000e6, 0, 30 * DAY);

        vm.warp(t0 + 10 * DAY);
        _stake(alice, 10e18);

        vm.warp(t0 + 29 * DAY);
        vm.expectRevert(IndexHolderRewards.ProgramNotEnded.selector);
        rewards.reclaimUnallocated(id);

        vm.warp(t0 + 30 * DAY);
        uint256 before = usdc.balanceOf(sponsor);
        vm.prank(carol); // anyone may trigger it; the funder is paid
        rewards.reclaimUnallocated(id);
        assertApproxEqAbs(usdc.balanceOf(sponsor) - before, 1_000e6, 1);

        vm.expectRevert(IndexHolderRewards.ZeroAmount.selector);
        rewards.reclaimUnallocated(id);

        assertApproxEqAbs(_claim(alice, usdc), 2_000e6, 1);
        assertLe(usdc.balanceOf(address(rewards)), 2, "only rounding dust is left");
    }

    function test_gapInTheMiddle_isAlsoUnallocated() public {
        uint256 t0 = block.timestamp;
        _stake(alice, 10e18);
        uint256 id = _open(sponsor, usdc, 3_000e6, 0, 30 * DAY);

        vm.warp(t0 + 10 * DAY);
        _withdraw(alice, 10e18);
        vm.warp(t0 + 20 * DAY);
        _stake(alice, 10e18);
        vm.warp(t0 + 30 * DAY);

        rewards.reclaimUnallocated(id);
        (,,,,,, uint256 unallocated) = rewards.programs(id);
        assertEq(unallocated, 0);
        assertApproxEqAbs(usdc.balanceOf(sponsor), 1_000e6, 1);
        assertApproxEqAbs(_claim(alice, usdc), 2_000e6, 2);
    }

    /*//////////////////////////////////////////////////////////////
                         PROGRAMS ARE FIXED ONCE OPEN
    //////////////////////////////////////////////////////////////*/

    function test_laterProgramsNeverChangeAnExistingOne() public {
        uint256 t0 = block.timestamp;
        _stake(alice, 10e18);
        uint256 first = _open(sponsor, usdc, 3_000e6, 0, 30 * DAY);
        (,, uint64 startBefore, uint64 endBefore, uint256 amountBefore,,) = rewards.programs(first);

        // A dust program with the longest duration, opened mid-stream.
        vm.warp(t0 + 10 * DAY);
        _open(carol, usdc, 1e6, 0, 365 * DAY);

        (,, uint64 startAfter, uint64 endAfter, uint256 amountAfter,,) = rewards.programs(first);
        assertEq(startAfter, startBefore);
        assertEq(endAfter, endBefore);
        assertEq(amountAfter, amountBefore);

        // The first program still pays out in full, on its original schedule.
        vm.warp(t0 + 30 * DAY);
        uint256 dust = uint256(1e6) * 20 / 365;
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 3_000e6 + dust, 2);
    }

    function test_cancel_onlyTheDealAndOnlyItsOwnPrograms() public {
        _stake(alice, 10e18);
        uint256 external_ = _open(sponsor, usdc, 3_000e6, 0, 30 * DAY);
        uint256 own = _open(deal_, main, 3_000e18, 0, 30 * DAY);

        vm.prank(sponsor);
        vm.expectRevert(IndexHolderRewards.NotDeal.selector);
        rewards.cancelProgram(external_);

        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.NotDealProgram.selector);
        rewards.cancelProgram(external_);

        vm.warp(block.timestamp + 10 * DAY);
        vm.prank(deal_);
        rewards.cancelProgram(own);

        assertApproxEqAbs(main.balanceOf(deal_), 2_000e18, 1e3, "unstreamed rest returns to the deal");
        assertEq(rewards.liveDealPrograms(), 0);

        // What was earned before the cancel stays earned; nothing accrues after.
        vm.warp(block.timestamp + 20 * DAY);
        assertApproxEqAbs(rewards.earned(alice, address(main)), 1_000e18, 1e3);
        assertApproxEqAbs(rewards.earned(alice, address(usdc)), 3_000e6, 1, "the external program ran to its end");

        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.ProgramNotLive.selector);
        rewards.cancelProgram(own);
    }

    function test_cancel_beforeStart_refundsEverything() public {
        _stake(alice, 10e18);
        uint256 id = _open(deal_, main, 500e18, uint64(block.timestamp + 5 * DAY), 10 * DAY);

        vm.warp(block.timestamp + 1 * DAY);
        vm.prank(deal_);
        rewards.cancelProgram(id);

        assertEq(main.balanceOf(deal_), 500e18);
        vm.warp(block.timestamp + 30 * DAY);
        assertEq(rewards.earned(alice, address(main)), 0);
    }

    function test_cancel_keepsZeroStakeShareReclaimable() public {
        uint256 id = _open(deal_, main, 3_000e18, 0, 30 * DAY);
        vm.warp(block.timestamp + 10 * DAY); // nobody staked for 10 days

        vm.startPrank(deal_);
        rewards.cancelProgram(id);
        assertApproxEqAbs(main.balanceOf(deal_), 2_000e18, 1e3);
        rewards.reclaimUnallocated(id);
        vm.stopPrank();

        assertEq(main.balanceOf(deal_), 3_000e18, "the deal gets everything back");
        assertEq(main.balanceOf(address(rewards)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                               PERMISSIONS
    //////////////////////////////////////////////////////////////*/

    function test_allowlistAndFunders() public {
        TestToken other = new TestToken("OTH", 18);
        other.mint(sponsor, 100e18);

        vm.startPrank(sponsor);
        other.approve(address(rewards), type(uint256).max);
        vm.expectRevert(IndexHolderRewards.TokenNotAllowed.selector);
        rewards.openProgram(address(other), 10e18, 0, DAY);

        vm.expectRevert(IndexHolderRewards.NotDeal.selector);
        rewards.allowToken(address(other), address(0), 0);
        vm.stopPrank();

        // A designated funder: only that funder and the deal.
        vm.prank(deal_);
        rewards.allowToken(address(other), sponsor, 5e18);

        other.mint(carol, 100e18);
        vm.startPrank(carol);
        other.approve(address(rewards), type(uint256).max);
        vm.expectRevert(IndexHolderRewards.NotFunder.selector);
        rewards.openProgram(address(other), 10e18, 0, DAY);
        vm.stopPrank();

        vm.startPrank(sponsor);
        vm.expectRevert(IndexHolderRewards.AmountTooSmall.selector);
        rewards.openProgram(address(other), 4e18, 0, DAY);
        rewards.openProgram(address(other), 10e18, 0, DAY);
        vm.stopPrank();

        _open(deal_, other, 10e18, 0, DAY);

        // The deal-only token refuses everybody else.
        main.mint(sponsor, 10e18);
        vm.startPrank(sponsor);
        main.approve(address(rewards), type(uint256).max);
        vm.expectRevert(IndexHolderRewards.NotFunder.selector);
        rewards.openProgram(address(main), 10e18, 0, DAY);
        vm.stopPrank();
    }

    function test_rewardTokenRules() public {
        vm.startPrank(deal_);
        vm.expectRevert(IndexHolderRewards.InvalidToken.selector);
        rewards.allowToken(address(shares), address(0), 0);
        vm.expectRevert(IndexHolderRewards.InvalidToken.selector);
        rewards.allowToken(address(0), address(0), 0);

        // Two are set up already; fill up to the cap.
        for (uint256 i = 2; i < rewards.MAX_REWARD_TOKENS(); i++) {
            rewards.allowToken(address(new TestToken("T", 18)), address(0), 0);
        }
        address extra = address(new TestToken("T", 18));
        vm.expectRevert(IndexHolderRewards.TooManyRewardTokens.selector);
        rewards.allowToken(extra, address(0), 0);

        // Changing the funder of a listed token does not use a new slot.
        rewards.allowToken(address(usdc), deal_, 5e6);
        vm.stopPrank();
        (, address funder, uint256 minAmount,) = rewards.rewardToken(address(usdc));
        assertEq(funder, deal_);
        assertEq(minAmount, 5e6);
        assertEq(rewards.rewardTokens().length, rewards.MAX_REWARD_TOKENS());
    }

    function test_scheduleBounds() public {
        usdc.mint(sponsor, 1_000e6);
        vm.startPrank(sponsor);
        usdc.approve(address(rewards), type(uint256).max);

        vm.expectRevert(IndexHolderRewards.InvalidSchedule.selector);
        rewards.openProgram(address(usdc), 10e6, 0, DAY - 1);
        vm.expectRevert(IndexHolderRewards.InvalidSchedule.selector);
        rewards.openProgram(address(usdc), 10e6, 0, 365 * DAY + 1);
        vm.expectRevert(IndexHolderRewards.InvalidSchedule.selector);
        rewards.openProgram(address(usdc), 10e6, uint64(block.timestamp - 1), DAY);
        vm.expectRevert(IndexHolderRewards.InvalidSchedule.selector);
        rewards.openProgram(address(usdc), 10e6, uint64(block.timestamp + 90 * DAY + 1), DAY);
        vm.expectRevert(IndexHolderRewards.AmountTooSmall.selector);
        rewards.openProgram(address(usdc), 0, 0, DAY);

        uint256 id = rewards.openProgram(address(usdc), 10e6, 0, DAY);
        vm.stopPrank();
        (,, uint64 start, uint64 end,,,) = rewards.programs(id);
        assertEq(start, block.timestamp);
        assertEq(end, block.timestamp + DAY);
    }

    function test_programCaps_areSeparateForDealAndOthers() public {
        for (uint256 i = 0; i < rewards.MAX_EXTERNAL_PROGRAMS(); i++) {
            _open(sponsor, usdc, 1e6, 0, DAY);
        }
        usdc.mint(sponsor, 1e6);
        vm.startPrank(sponsor);
        usdc.approve(address(rewards), 1e6);
        vm.expectRevert(IndexHolderRewards.TooManyPrograms.selector);
        rewards.openProgram(address(usdc), 1e6, 0, DAY);
        vm.stopPrank();

        // Outside funders cannot crowd out the deal.
        for (uint256 i = 0; i < rewards.MAX_DEAL_PROGRAMS(); i++) {
            _open(deal_, main, 1e18, 0, 2 * DAY);
        }
        main.mint(deal_, 1e18);
        vm.startPrank(deal_);
        main.approve(address(rewards), 1e18);
        vm.expectRevert(IndexHolderRewards.TooManyPrograms.selector);
        rewards.openProgram(address(main), 1e18, 0, DAY);
        vm.stopPrank();

        // Finished programs free their slots.
        vm.warp(block.timestamp + DAY);
        _open(sponsor, usdc, 1e6, 0, DAY);
        assertEq(rewards.liveExternalPrograms(), 1);
        assertEq(rewards.liveDealPrograms(), rewards.MAX_DEAL_PROGRAMS());
    }

    function test_feeOnTransferTokenIsRefused() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        vm.prank(deal_);
        rewards.allowToken(address(fot), address(0), 0);

        fot.mint(sponsor, 100e18);
        vm.startPrank(sponsor);
        fot.approve(address(rewards), type(uint256).max);
        vm.expectRevert(IndexHolderRewards.TransferAmountMismatch.selector);
        rewards.openProgram(address(fot), 100e18, 0, DAY);
        vm.stopPrank();
    }

    function test_dealCannotStake() public {
        shares.mint(deal_, 10e18);
        vm.startPrank(deal_);
        shares.approve(address(rewards), 10e18);
        vm.expectRevert(IndexHolderRewards.DealCannotStake.selector);
        rewards.stake(10e18);
        vm.stopPrank();
    }

    function test_stakeAndWithdrawGuards() public {
        vm.startPrank(alice);
        vm.expectRevert(IndexHolderRewards.ZeroAmount.selector);
        rewards.stake(0);
        rewards.stake(5e18);
        vm.expectRevert(IndexHolderRewards.InsufficientStake.selector);
        rewards.withdraw(5e18 + 1);
        vm.expectRevert(IndexHolderRewards.ZeroAmount.selector);
        rewards.withdraw(0);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                        STAKE IS ALWAYS RECOVERABLE
    //////////////////////////////////////////////////////////////*/

    function test_blockedRewardToken_neverTrapsStakeOrOtherRewards() public {
        BlockableToken blk = new BlockableToken();
        vm.prank(deal_);
        rewards.allowToken(address(blk), address(0), 0);

        _stake(alice, 10e18);
        blk.mint(sponsor, 100e6);
        vm.startPrank(sponsor);
        blk.approve(address(rewards), 100e6);
        rewards.openProgram(address(blk), 100e6, 0, DAY);
        vm.stopPrank();
        _open(sponsor, usdc, 100e6, 0, DAY);

        vm.warp(block.timestamp + DAY);
        blk.setBlocked(alice, true);

        vm.startPrank(alice);
        vm.expectRevert(bytes("blocked"));
        rewards.getReward();
        vm.expectRevert(bytes("blocked"));
        rewards.exit();

        rewards.getReward(address(usdc));
        rewards.withdraw(10e18);
        vm.stopPrank();

        assertApproxEqAbs(usdc.balanceOf(alice), 100e6, 1);
        assertEq(shares.balanceOf(alice), 1_000_000e18);

        // Once unblocked, the held-back reward is still there.
        blk.setBlocked(alice, false);
        assertApproxEqAbs(_claim(alice, TestToken(address(blk))), 100e6, 1);
    }

    function test_emergencyWithdraw_returnsStakeAndForfeitsUnsettled() public {
        _stake(alice, 10e18);
        _stake(bob, 10e18);
        _open(sponsor, usdc, 200e6, 0, 2 * DAY);

        vm.warp(block.timestamp + DAY);
        vm.prank(alice);
        rewards.emergencyWithdraw();
        assertEq(shares.balanceOf(alice), 1_000_000e18);
        assertEq(rewards.balanceOf(alice), 0);
        assertEq(rewards.totalStaked(), 10e18);

        vm.expectRevert(IndexHolderRewards.ZeroAmount.selector);
        vm.prank(alice);
        rewards.emergencyWithdraw();

        // Alice's unsettled first day goes to whoever is still staked; no more than
        // the funded amount is ever paid.
        vm.warp(block.timestamp + DAY);
        assertEq(rewards.earned(alice, address(usdc)), 0);
        assertApproxEqAbs(rewards.earned(bob, address(usdc)), 200e6, 1);

        // Staking again starts from a clean slate.
        _stake(alice, 10e18);
        assertEq(rewards.earned(alice, address(usdc)), 0);
    }

    function test_exitWithNoStake_stillPaysSettledRewards() public {
        _stake(alice, 10e18);
        _open(sponsor, usdc, 100e6, 0, DAY);
        vm.warp(block.timestamp + DAY);
        _withdraw(alice, 10e18);

        vm.prank(alice);
        rewards.exit();
        assertApproxEqAbs(usdc.balanceOf(alice), 100e6, 1);
    }

    /*//////////////////////////////////////////////////////////////
                               CONSERVATION
    //////////////////////////////////////////////////////////////*/

    uint256 fundedUsdc;
    uint256 fundedMain;
    uint256 refundedMain;

    function _randomAction(uint256 seed) internal {
        address who = [alice, bob, carol][(seed >> 8) % 3];
        uint256 amount = bound(seed >> 16, 1, 50_000e18);
        uint256 action = seed % 6;

        if (action == 0 || action == 1) {
            _stake(who, amount);
        } else if (action == 2) {
            uint256 staked = rewards.balanceOf(who);
            if (staked > 0) _withdraw(who, bound(amount, 1, staked));
        } else if (action == 3) {
            if (rewards.liveExternalPrograms() < rewards.MAX_EXTERNAL_PROGRAMS()) {
                uint256 a = bound(seed >> 40, 1e6, 100_000e6);
                uint64 start = uint64(block.timestamp + (seed >> 80) % (3 * DAY));
                _open(sponsor, usdc, a, start, uint64(DAY + (seed >> 120) % (20 * DAY)));
                fundedUsdc += a;
            }
        } else if (action == 4) {
            if (rewards.liveDealPrograms() < rewards.MAX_DEAL_PROGRAMS()) {
                uint256 a = bound(seed >> 40, 1, 1_000_000e18);
                _open(deal_, main, a, 0, uint64(DAY + (seed >> 120) % (20 * DAY)));
                fundedMain += a;
            }
        } else {
            _cancelFirstDealProgram();
        }
    }

    function _cancelFirstDealProgram() internal {
        uint256[] memory live = rewards.livePrograms();
        for (uint256 j = 0; j < live.length; j++) {
            (, address funder,, uint64 end,,,) = rewards.programs(live[j]);
            // A program past its end is only listed until the next accounting run.
            if (funder != deal_ || end <= block.timestamp) continue;
            uint256 before = main.balanceOf(deal_);
            vm.prank(deal_);
            rewards.cancelProgram(live[j]);
            refundedMain += main.balanceOf(deal_) - before;
            return;
        }
    }

    function _reclaimAll(TestToken token) internal returns (uint256 reclaimed) {
        uint256 n = rewards.programCount();
        for (uint256 id = 1; id <= n; id++) {
            (address t, address funder,,,,, uint256 unallocated) = rewards.programs(id);
            if (t != address(token) || unallocated == 0) continue;
            uint256 before = token.balanceOf(funder);
            rewards.reclaimUnallocated(id);
            reclaimed += token.balanceOf(funder) - before;
        }
    }

    function _exitAll(TestToken token) internal returns (uint256 paid) {
        address[3] memory stakers = [alice, bob, carol];
        for (uint256 i = 0; i < 3; i++) {
            uint256 before = token.balanceOf(stakers[i]);
            vm.startPrank(stakers[i]);
            if (rewards.balanceOf(stakers[i]) > 0) rewards.withdraw(rewards.balanceOf(stakers[i]));
            rewards.getReward(address(token));
            vm.stopPrank();
            paid += token.balanceOf(stakers[i]) - before;
            assertEq(shares.balanceOf(stakers[i]), 1_000_000e18, "every staker gets the stake back");
        }
    }

    /// Random stakes, withdrawals and programs. Afterwards everybody leaves and
    /// every funder reclaims: paid + reclaimed + refunded never exceeds what was
    /// funded, and what stays behind is only rounding dust.
    function testFuzz_conservation(uint256 seed) public {
        for (uint256 i = 0; i < 40; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            _randomAction(seed);
            assertEq(shares.balanceOf(address(rewards)), rewards.totalStaked(), "staked shares are fully backed");
            vm.warp(block.timestamp + (seed >> 200) % (2 * DAY));
        }

        // Let every program finish, then unwind.
        vm.warp(block.timestamp + 400 * DAY);
        uint256 paidUsdc = _exitAll(usdc);
        uint256 paidMain = _exitAll(main);
        uint256 reclaimedUsdc = _reclaimAll(usdc);
        uint256 reclaimedMain = _reclaimAll(main);

        assertLe(paidUsdc + reclaimedUsdc, fundedUsdc, "USDC: never more out than in");
        assertLe(paidMain + reclaimedMain + refundedMain, fundedMain, "MAIN: never more out than in");
        assertEq(usdc.balanceOf(address(rewards)), fundedUsdc - paidUsdc - reclaimedUsdc);
        assertEq(main.balanceOf(address(rewards)), fundedMain - paidMain - reclaimedMain - refundedMain);
        assertLe(usdc.balanceOf(address(rewards)), 200, "USDC left behind is rounding dust");
        assertLe(main.balanceOf(address(rewards)), 1e6, "MAIN left behind is rounding dust");
        assertEq(rewards.totalStaked(), 0);
        assertEq(rewards.livePrograms().length, 0);
    }
}
