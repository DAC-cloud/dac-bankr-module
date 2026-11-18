// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IndexHolderRewards, IndexHolderRewardsFactory} from "../src/rewards/IndexHolderRewards.sol";
import {Merkle} from "./base/Merkle.sol";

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

/// @dev A reward token that calls back into the rewards contract while it is being paid out.
contract ReentrantToken is TestToken {
    IndexHolderRewards public target;
    IndexHolderRewards.Claim[] internal again;

    constructor() TestToken("EVIL", 18) {}

    function arm(IndexHolderRewards target_, IndexHolderRewards.Claim memory claim) external {
        target = target_;
        again.push(claim);
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (address(target) != address(0) && from == address(target)) target.claim(again);
    }
}

/// @dev A reward token that refuses transfers to one account, as USDC does for a blacklisted one.
contract BlockingToken is TestToken {
    address public blocked;

    constructor() TestToken("BLOCK", 6) {}

    function blockAccount(address account) external {
        blocked = account;
    }

    function _update(address from, address to, uint256 value) internal override {
        require(to != blocked || to == address(0), "blocked");
        super._update(from, to, value);
    }
}

/// @dev A reward token that reports failure instead of reverting.
contract FalseToken is TestToken {
    constructor() TestToken("FALSE", 18) {}

    function transfer(address, uint256) public pure override returns (bool) {
        return false;
    }
}

/// @dev A reward token whose `transfer` returns no value, as USDT's does.
contract NoReturnToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
    }
}

/// @dev A reward token whose balances can shrink under their holders, as a rebasing token's do.
contract ShrinkingToken is TestToken {
    constructor() TestToken("MELT", 18) {}

    function halve(address holder) external {
        _burn(holder, balanceOf(holder) / 2);
    }
}

/// @dev A reward token that keeps one percent of every transfer.
contract FeeToken is TestToken {
    constructor() TestToken("FEE", 18) {}

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0)) return super._update(from, to, value);
        uint256 fee = value / 100;
        super._update(from, address(0xFEE), fee);
        super._update(from, to, value - fee);
    }
}

contract IndexHolderRewardsTest is Test {
    IndexHolderRewards rewards;
    TestToken usdc; // 6 decimals
    TestToken main; // 18 decimals

    address index = makeAddr("index");
    address deal_ = makeAddr("deal");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address keeper = makeAddr("keeper");

    uint64 constant DELAY = 1 days;
    uint256 startBlock;
    bytes32[] leavesOf;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1_000);
        startBlock = block.number;

        usdc = new TestToken("USDC", 6);
        main = new TestToken("MAIN", 18);

        IndexHolderRewardsFactory factory = new IndexHolderRewardsFactory();
        vm.prank(deal_);
        rewards = IndexHolderRewards(factory.deploy(index, DELAY));

        vm.roll(block.number + 100);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    struct Alloc {
        address account;
        address token;
        uint256 amount;
    }

    function _leaves(Alloc[] memory allocs) internal pure returns (bytes32[] memory leaves) {
        leaves = new bytes32[](allocs.length);
        for (uint256 i = 0; i < allocs.length; i++) {
            leaves[i] = Merkle.leaf(allocs[i].account, allocs[i].token, allocs[i].amount);
        }
    }

    function _one(address token, uint256 total)
        internal
        pure
        returns (address[] memory tokens, uint256[] memory totals)
    {
        tokens = new address[](1);
        tokens[0] = token;
        totals = new uint256[](1);
        totals[0] = total;
    }

    function _publish(bytes32 root, address[] memory tokens, uint256[] memory totals) internal returns (uint256) {
        uint64 from = rewards.nextFromBlock();
        vm.prank(deal_);
        return rewards.publishEpoch(root, from, uint64(block.number - 1), tokens, totals, "ipfs://x");
    }

    function _claim(uint256 epochId, Alloc memory a, bytes32[] memory proof) internal {
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(epochId, a.account, a.token, a.amount, proof);
        vm.prank(keeper);
        rewards.claim(claims);
    }

    /// Three holders, USDC only: 60 / 30 / 10.
    function _usdcEpoch() internal returns (uint256 epochId, Alloc[] memory allocs, bytes32[] memory leaves) {
        allocs = new Alloc[](3);
        allocs[0] = Alloc(alice, address(usdc), 60e6);
        allocs[1] = Alloc(bob, address(usdc), 30e6);
        allocs[2] = Alloc(carol, address(usdc), 10e6);
        leaves = _leaves(allocs);

        usdc.mint(address(rewards), 100e6);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 100e6);
        epochId = _publish(Merkle.root(leaves), tokens, totals);
    }

    /*//////////////////////////////////////////////////////////////
                              BUDGET AND EPOCHS
    //////////////////////////////////////////////////////////////*/

    function test_setup() public view {
        assertEq(rewards.index(), index);
        assertEq(rewards.deal(), deal_);
        assertEq(rewards.claimDelay(), DELAY);
        assertEq(rewards.nextFromBlock(), startBlock);
        assertEq(rewards.epochCount(), 0);
    }

    function test_claimDelayIsBounded() public {
        IndexHolderRewardsFactory factory = new IndexHolderRewardsFactory();
        factory.deploy(index, 30 days);
        vm.expectRevert(IndexHolderRewards.InvalidEpoch.selector);
        factory.deploy(index, 30 days + 1);
    }

    function test_plainTransfersAreBudget_andPublishingSetsItAside() public {
        assertEq(rewards.budget(address(usdc)), 0);
        usdc.mint(address(rewards), 250e6);
        assertEq(rewards.budget(address(usdc)), 250e6);

        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 100e6);
        uint256 id = _publish(keccak256("root"), tokens, totals);

        assertEq(id, 1);
        assertEq(rewards.budget(address(usdc)), 150e6);
        assertEq(rewards.reserved(address(usdc)), 100e6);
        assertEq(rewards.epochTotal(1, address(usdc)), 100e6);

        IndexHolderRewards.Epoch memory e = rewards.epoch(1);
        assertEq(e.root, keccak256("root"));
        assertEq(e.fromBlock, startBlock);
        assertEq(e.toBlock, block.number - 1);
        assertEq(e.claimableAt, block.timestamp + DELAY);
        assertEq(e.tokens.length, 1);
        assertEq(rewards.nextFromBlock(), block.number);
    }

    function test_epochsCoverEveryBlockExactlyOnce() public {
        usdc.mint(address(rewards), 300e6);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 100e6);

        _publish(keccak256("one"), tokens, totals);
        uint64 firstEnd = rewards.epoch(1).toBlock;

        vm.warp(block.timestamp + DELAY);
        vm.roll(block.number + 50);

        // A range that reaches back into the first epoch is refused, and so is
        // one that leaves a gap after it.
        uint64 last = uint64(block.number - 1);
        vm.startPrank(deal_);
        vm.expectRevert(IndexHolderRewards.InvalidBlockRange.selector);
        rewards.publishEpoch(keccak256("two"), firstEnd, last, tokens, totals, "");
        vm.expectRevert(IndexHolderRewards.InvalidBlockRange.selector);
        rewards.publishEpoch(keccak256("two"), firstEnd + 2, last, tokens, totals, "");
        vm.stopPrank();

        _publish(keccak256("two"), tokens, totals);
        assertEq(rewards.epoch(2).fromBlock, firstEnd + 1, "the second starts where the first ended");
    }

    function test_allocationsWorkedOutForOneRangeAreNotPaidForAnother() public {
        usdc.mint(address(rewards), 300e6);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 100e6);

        // Epoch 1 is published; allocations for the blocks after it are worked out.
        uint256 first = _publish(keccak256("one"), tokens, totals);
        vm.roll(block.number + 50);
        uint64 staleFrom = rewards.nextFromBlock();
        uint64 staleTo = uint64(block.number - 1);

        // Epoch 1 is cancelled: its blocks are unpaid again, so the next epoch
        // has to start earlier than those allocations assumed.
        vm.startPrank(deal_);
        rewards.cancelEpoch(first);
        assertLt(rewards.nextFromBlock(), staleFrom);

        vm.expectRevert(IndexHolderRewards.InvalidBlockRange.selector);
        rewards.checkEpoch(keccak256("stale"), staleFrom, staleTo, tokens, totals);
        vm.expectRevert(IndexHolderRewards.InvalidBlockRange.selector);
        rewards.publishEpoch(keccak256("stale"), staleFrom, staleTo, tokens, totals, "");
        vm.stopPrank();
    }

    function test_publish_onlyTheDeal_andOnlyValidTerms() public {
        usdc.mint(address(rewards), 100e6);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 100e6);
        uint64 from = rewards.nextFromBlock();
        uint64 toBlock = uint64(block.number - 1);

        vm.expectRevert(IndexHolderRewards.NotDeal.selector);
        rewards.publishEpoch(keccak256("r"), from, toBlock, tokens, totals, "");

        vm.startPrank(deal_);
        vm.expectRevert(IndexHolderRewards.InvalidEpoch.selector);
        rewards.publishEpoch(bytes32(0), from, toBlock, tokens, totals, "");

        // The current block is not finished; a future one even less.
        vm.expectRevert(IndexHolderRewards.InvalidBlockRange.selector);
        rewards.publishEpoch(keccak256("r"), from, uint64(block.number), tokens, totals, "");
        // The range cannot end before it starts, nor start anywhere but at the first unpaid block.
        vm.expectRevert(IndexHolderRewards.InvalidBlockRange.selector);
        rewards.publishEpoch(keccak256("r"), from, uint64(startBlock - 1), tokens, totals, "");
        vm.expectRevert(IndexHolderRewards.InvalidBlockRange.selector);
        rewards.publishEpoch(keccak256("r"), from + 1, toBlock, tokens, totals, "");

        totals[0] = 100e6 + 1;
        vm.expectRevert(abi.encodeWithSelector(IndexHolderRewards.InsufficientBudget.selector, address(usdc)));
        rewards.publishEpoch(keccak256("r"), from, toBlock, tokens, totals, "");

        totals[0] = 0;
        vm.expectRevert(IndexHolderRewards.InvalidEpoch.selector);
        rewards.publishEpoch(keccak256("r"), from, toBlock, tokens, totals, "");

        // Lists that do not line up, repeat a token, or are empty.
        address[] memory twice = new address[](2);
        twice[0] = address(usdc);
        twice[1] = address(usdc);
        uint256[] memory two = new uint256[](2);
        two[0] = 10e6;
        two[1] = 10e6;
        vm.expectRevert(IndexHolderRewards.InvalidEpoch.selector);
        rewards.publishEpoch(keccak256("r"), from, toBlock, twice, two, "");
        vm.expectRevert(IndexHolderRewards.InvalidEpoch.selector);
        rewards.publishEpoch(keccak256("r"), from, toBlock, tokens, two, "");
        vm.expectRevert(IndexHolderRewards.InvalidEpoch.selector);
        rewards.publishEpoch(keccak256("r"), from, toBlock, new address[](0), new uint256[](0), "");
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                                  CLAIMS
    //////////////////////////////////////////////////////////////*/

    function test_claim_paysTheHolderWhoeverSendsIt() public {
        (uint256 id, Alloc[] memory allocs, bytes32[] memory leaves) = _usdcEpoch();

        // Not during the challenge window.
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(id, alice, address(usdc), 60e6, Merkle.proof(leaves, 0));
        vm.expectRevert(
            abi.encodeWithSelector(IndexHolderRewards.ClaimsNotOpen.selector, uint64(block.timestamp + DELAY))
        );
        rewards.claim(claims);

        vm.warp(block.timestamp + DELAY);
        _claim(id, allocs[0], Merkle.proof(leaves, 0));

        assertEq(usdc.balanceOf(alice), 60e6, "paid to the holder");
        assertEq(usdc.balanceOf(keeper), 0, "not to the sender");
        assertTrue(rewards.claimed(id, alice, address(usdc)));
        assertEq(rewards.epochClaimed(id, address(usdc)), 60e6);
        assertEq(rewards.reserved(address(usdc)), 40e6);

        // Sent again, the claim is passed over: nothing is paid twice, nothing fails.
        rewards.claim(claims);
        assertEq(usdc.balanceOf(alice), 60e6);
        assertEq(rewards.epochClaimed(id, address(usdc)), 60e6);
        assertEq(rewards.reserved(address(usdc)), 40e6);
    }

    function test_claim_rejectsAnythingNotInTheTree() public {
        (uint256 id,, bytes32[] memory leaves) = _usdcEpoch();
        vm.warp(block.timestamp + DELAY);

        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);

        // A larger amount, another account, another token, another holder's proof.
        claims[0] = IndexHolderRewards.Claim(id, alice, address(usdc), 61e6, Merkle.proof(leaves, 0));
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(claims);

        claims[0] = IndexHolderRewards.Claim(id, keeper, address(usdc), 60e6, Merkle.proof(leaves, 0));
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(claims);

        claims[0] = IndexHolderRewards.Claim(id, alice, address(main), 60e6, Merkle.proof(leaves, 0));
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(claims);

        claims[0] = IndexHolderRewards.Claim(id, alice, address(usdc), 60e6, Merkle.proof(leaves, 1));
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(claims);

        claims[0] = IndexHolderRewards.Claim(id + 1, alice, address(usdc), 60e6, Merkle.proof(leaves, 0));
        vm.expectRevert(IndexHolderRewards.EpochNotFound.selector);
        rewards.claim(claims);
    }

    function test_claim_everythingInOneCall_acrossEpochsAndTokens() public {
        // Epoch 1: USDC. Epoch 2: USDC and MAIN in one tree.
        (uint256 first,, bytes32[] memory leaves1) = _usdcEpoch();
        vm.warp(block.timestamp + DELAY);
        vm.roll(block.number + 100);

        Alloc[] memory allocs2 = new Alloc[](3);
        allocs2[0] = Alloc(alice, address(usdc), 5e6);
        allocs2[1] = Alloc(alice, address(main), 1_000e18);
        allocs2[2] = Alloc(bob, address(main), 3_000e18);
        bytes32[] memory leaves2 = _leaves(allocs2);

        usdc.mint(address(rewards), 5e6);
        main.mint(address(rewards), 4_000e18);
        address[] memory tokens = new address[](2);
        tokens[0] = address(usdc);
        tokens[1] = address(main);
        uint256[] memory totals = new uint256[](2);
        totals[0] = 5e6;
        totals[1] = 4_000e18;
        uint256 second = _publish(Merkle.root(leaves2), tokens, totals);
        vm.warp(block.timestamp + DELAY);

        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](3);
        claims[0] = IndexHolderRewards.Claim(first, alice, address(usdc), 60e6, Merkle.proof(leaves1, 0));
        claims[1] = IndexHolderRewards.Claim(second, alice, address(usdc), 5e6, Merkle.proof(leaves2, 0));
        claims[2] = IndexHolderRewards.Claim(second, alice, address(main), 1_000e18, Merkle.proof(leaves2, 1));
        vm.prank(keeper);
        rewards.claim(claims);

        assertEq(usdc.balanceOf(alice), 65e6);
        assertEq(main.balanceOf(alice), 1_000e18);
    }

    function test_aWrongRootCanNeverPayMoreThanItsEpochSetAside() public {
        // An honest epoch, then a malformed one whose leaves add up to more than its total.
        (uint256 honest, Alloc[] memory honestAllocs, bytes32[] memory honestLeaves) = _usdcEpoch();
        vm.warp(block.timestamp + DELAY);
        vm.roll(block.number + 100);

        Alloc[] memory bad = new Alloc[](2);
        bad[0] = Alloc(carol, address(usdc), 40e6);
        bad[1] = Alloc(keeper, address(usdc), 40e6);
        bytes32[] memory badLeaves = _leaves(bad);

        usdc.mint(address(rewards), 70e6); // 50 for the epoch, 20 left as budget
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 50e6);
        uint256 malformed = _publish(Merkle.root(badLeaves), tokens, totals);
        vm.warp(block.timestamp + DELAY);

        _claim(malformed, bad[0], Merkle.proof(badLeaves, 0));

        // The second leaf would take the epoch past its 50.
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(malformed, keeper, address(usdc), 40e6, Merkle.proof(badLeaves, 1));
        vm.expectRevert(IndexHolderRewards.EpochTotalExceeded.selector);
        rewards.claim(claims);

        // The honest epoch and the unallocated budget are untouched.
        assertEq(rewards.budget(address(usdc)), 20e6);
        for (uint256 i = 0; i < 3; i++) {
            _claim(honest, honestAllocs[i], Merkle.proof(honestLeaves, i));
        }
        assertEq(usdc.balanceOf(alice) + usdc.balanceOf(bob), 90e6);
        assertEq(rewards.reserved(address(usdc)), 10e6, "only the malformed epoch's unclaimable rest");
    }

    /*//////////////////////////////////////////////////////////////
                             CHALLENGE WINDOW
    //////////////////////////////////////////////////////////////*/

    function test_cancel_returnsTheBudgetAndTheBlocks() public {
        (uint256 id, Alloc[] memory allocs, bytes32[] memory leaves) = _usdcEpoch();
        uint64 from = rewards.epoch(id).fromBlock;

        vm.expectRevert(IndexHolderRewards.NotDeal.selector);
        rewards.cancelEpoch(id);

        vm.prank(deal_);
        rewards.cancelEpoch(id);

        assertTrue(rewards.epoch(id).cancelled);
        assertEq(rewards.budget(address(usdc)), 100e6);
        assertEq(rewards.reserved(address(usdc)), 0);
        assertEq(rewards.nextFromBlock(), from, "the next epoch covers these blocks again");

        // Never claimable, and not cancellable twice.
        vm.warp(block.timestamp + DELAY);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(id, alice, address(usdc), 60e6, Merkle.proof(leaves, 0));
        vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        rewards.claim(claims);
        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        rewards.cancelEpoch(id);

        // The corrected epoch for the same blocks.
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 100e6);
        uint256 redo = _publish(Merkle.root(leaves), tokens, totals);
        assertEq(rewards.epoch(redo).fromBlock, from);
        vm.warp(block.timestamp + DELAY);
        _claim(redo, allocs[0], Merkle.proof(leaves, 0));
        assertEq(usdc.balanceOf(alice), 60e6);
    }

    function test_afterTheWindowAnEpochIsFinal() public {
        (uint256 id,,) = _usdcEpoch();
        vm.warp(block.timestamp + DELAY);

        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.EpochIsFinal.selector);
        rewards.cancelEpoch(id);

        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.EpochNotFound.selector);
        rewards.cancelEpoch(id + 1);
    }

    function test_oneEpochInItsWindowAtATime() public {
        _usdcEpoch();
        vm.roll(block.number + 10);
        usdc.mint(address(rewards), 10e6);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 10e6);

        uint64 from = rewards.nextFromBlock();
        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.PreviousEpochNotFinal.selector);
        rewards.publishEpoch(keccak256("next"), from, uint64(block.number - 1), tokens, totals, "");

        vm.warp(block.timestamp + DELAY);
        _publish(keccak256("next"), tokens, totals);
    }

    function test_withNoDelay_claimsOpenAtOnce_andNothingCanBeCancelled() public {
        IndexHolderRewardsFactory factory = new IndexHolderRewardsFactory();
        vm.prank(deal_);
        IndexHolderRewards instant = IndexHolderRewards(factory.deploy(index, 0));
        vm.roll(block.number + 10);

        Alloc[] memory allocs = new Alloc[](2);
        allocs[0] = Alloc(alice, address(usdc), 7e6);
        allocs[1] = Alloc(bob, address(usdc), 3e6);
        bytes32[] memory leaves = _leaves(allocs);
        usdc.mint(address(instant), 10e6);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 10e6);

        uint64 from = instant.nextFromBlock();
        vm.startPrank(deal_);
        uint256 id = instant.publishEpoch(Merkle.root(leaves), from, uint64(block.number - 1), tokens, totals, "");
        vm.expectRevert(IndexHolderRewards.EpochIsFinal.selector);
        instant.cancelEpoch(id);
        vm.stopPrank();

        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(id, alice, address(usdc), 7e6, Merkle.proof(leaves, 0));
        instant.claim(claims);
        assertEq(usdc.balanceOf(alice), 7e6);
    }

    /*//////////////////////////////////////////////////////////////
                         PROOFS THAT SHOULD NOT WORK
    //////////////////////////////////////////////////////////////*/

    function _single(uint256 id, address account, address token, uint256 amount, bytes32[] memory proof)
        internal
        pure
        returns (IndexHolderRewards.Claim[] memory claims)
    {
        claims = new IndexHolderRewards.Claim[](1);
        claims[0] = IndexHolderRewards.Claim(id, account, token, amount, proof);
    }

    /// @dev Publishes `allocs`, all in USDC, with `total` set aside, and opens the claims.
    function _open(Alloc[] memory allocs, uint256 total) internal returns (uint256 id, bytes32[] memory leaves) {
        leaves = _leaves(allocs);
        usdc.mint(address(rewards), total);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), total);
        id = _publish(Merkle.root(leaves), tokens, totals);
        vm.warp(block.timestamp + DELAY);
        vm.roll(block.number + 100);
    }

    function _five() internal view returns (Alloc[] memory allocs) {
        allocs = new Alloc[](5);
        for (uint256 i = 0; i < 5; i++) {
            allocs[i] = Alloc(address(uint160(0xA000 + i)), address(usdc), (i + 1) * 1e6);
        }
    }

    function test_proof_aTreeOfOneLeafNeedsNoProof_andTakesNone() public {
        Alloc[] memory allocs = new Alloc[](1);
        allocs[0] = Alloc(alice, address(usdc), 7e6);
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 7e6);
        assertEq(Merkle.root(leaves), leaves[0], "the root is the leaf");

        bytes32[] memory extra = new bytes32[](1);
        extra[0] = leaves[0];
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(_single(id, alice, address(usdc), 7e6, extra));

        rewards.claim(_single(id, alice, address(usdc), 7e6, new bytes32[](0)));
        assertEq(usdc.balanceOf(alice), 7e6);
    }

    function test_proof_shortenedLengthenedOrReordered_isRefused() public {
        Alloc[] memory allocs = _five();
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 15e6);
        bytes32[] memory good = Merkle.proof(leaves, 0);
        assertEq(good.length, 3);

        // No proof at all.
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(_single(id, allocs[0].account, address(usdc), 1e6, new bytes32[](0)));

        // One step short: that would prove an inner node, which is no holder's leaf.
        bytes32[] memory short = new bytes32[](2);
        (short[0], short[1]) = (good[0], good[1]);
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(_single(id, allocs[0].account, address(usdc), 1e6, short));

        // One step long.
        bytes32[] memory long = new bytes32[](4);
        (long[0], long[1], long[2], long[3]) = (good[0], good[1], good[2], good[2]);
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(_single(id, allocs[0].account, address(usdc), 1e6, long));

        // The right steps in the wrong order.
        bytes32[] memory swapped = new bytes32[](3);
        (swapped[0], swapped[1], swapped[2]) = (good[1], good[0], good[2]);
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(_single(id, allocs[0].account, address(usdc), 1e6, swapped));

        rewards.claim(_single(id, allocs[0].account, address(usdc), 1e6, good));
        assertEq(usdc.balanceOf(allocs[0].account), 1e6);
    }

    function test_proof_fromAnotherEpochOrAnotherContract_isRefused() public {
        Alloc[] memory first = _five();
        (uint256 id1, bytes32[] memory leaves1) = _open(first, 15e6);

        // A second epoch with other amounts for the same holders.
        Alloc[] memory second = _five();
        for (uint256 i = 0; i < 5; i++) {
            second[i].amount += 1;
        }
        (uint256 id2,) = _open(second, 15e6 + 5);

        // Epoch 1's leaf and proof, presented to epoch 2.
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(_single(id2, first[0].account, address(usdc), 1e6, Merkle.proof(leaves1, 0)));

        // And to another rewards contract, which has no such epoch.
        IndexHolderRewardsFactory factory = new IndexHolderRewardsFactory();
        vm.prank(deal_);
        IndexHolderRewards other = IndexHolderRewards(factory.deploy(index, DELAY));
        vm.expectRevert(IndexHolderRewards.EpochNotFound.selector);
        other.claim(_single(id1, first[0].account, address(usdc), 1e6, Merkle.proof(leaves1, 0)));

        rewards.claim(_single(id1, first[0].account, address(usdc), 1e6, Merkle.proof(leaves1, 0)));
    }

    function test_claim_theSameRootInTwoEpochsPaysInBoth_eachOnce() public {
        // The same holders and the same total twice give the same root twice.
        Alloc[] memory allocs = _five();
        (uint256 id1, bytes32[] memory leaves) = _open(allocs, 15e6);
        (uint256 id2,) = _open(allocs, 15e6);
        assertEq(rewards.epoch(id1).root, rewards.epoch(id2).root);

        bytes32[] memory proof = Merkle.proof(leaves, 4);
        rewards.claim(_single(id1, allocs[4].account, address(usdc), 5e6, proof));
        rewards.claim(_single(id2, allocs[4].account, address(usdc), 5e6, proof));
        assertEq(usdc.balanceOf(allocs[4].account), 10e6);

        rewards.claim(_single(id1, allocs[4].account, address(usdc), 5e6, proof));
        rewards.claim(_single(id2, allocs[4].account, address(usdc), 5e6, proof));
        assertEq(usdc.balanceOf(allocs[4].account), 10e6, "once in each, and no more");
    }

    function test_claim_aLeafThatAppearsTwicePaysOnce() public {
        // A malformed tree: Alice's leaf is in it twice, and so is counted twice in the total.
        Alloc[] memory allocs = new Alloc[](3);
        allocs[0] = Alloc(alice, address(usdc), 10e6);
        allocs[1] = Alloc(alice, address(usdc), 10e6);
        allocs[2] = Alloc(bob, address(usdc), 5e6);
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 25e6);

        rewards.claim(_single(id, alice, address(usdc), 10e6, Merkle.proof(leaves, 0)));
        rewards.claim(_single(id, alice, address(usdc), 10e6, Merkle.proof(leaves, 1)));

        assertEq(usdc.balanceOf(alice), 10e6);
        assertEq(rewards.reserved(address(usdc)), 15e6, "Bob's five, and the ten nobody can claim");
    }

    function test_claim_oneAccountAndTokenIsPaidOncePerEpoch_whateverTheTreeSays() public {
        // A malformed tree with two different amounts for Alice in the same token.
        Alloc[] memory allocs = new Alloc[](2);
        allocs[0] = Alloc(alice, address(usdc), 10e6);
        allocs[1] = Alloc(alice, address(usdc), 15e6);
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 25e6);

        rewards.claim(_single(id, alice, address(usdc), 15e6, Merkle.proof(leaves, 1)));
        rewards.claim(_single(id, alice, address(usdc), 10e6, Merkle.proof(leaves, 0)));
        assertEq(usdc.balanceOf(alice), 15e6, "the first to be claimed, and that is all");
        assertEq(rewards.reserved(address(usdc)), 10e6);
    }

    function test_claim_aTokenTheEpochDoesNotDistributePaysNothing() public {
        // The tree names MAIN, but the epoch set no MAIN aside. The contract holds some anyway.
        Alloc[] memory allocs = new Alloc[](2);
        allocs[0] = Alloc(alice, address(usdc), 10e6);
        allocs[1] = Alloc(alice, address(main), 1_000e18);
        main.mint(address(rewards), 5_000e18);
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 10e6);

        vm.expectRevert(IndexHolderRewards.EpochTotalExceeded.selector);
        rewards.claim(_single(id, alice, address(main), 1_000e18, Merkle.proof(leaves, 1)));
        assertEq(rewards.budget(address(main)), 5_000e18, "the unallocated budget is untouched");
    }

    function test_claim_aLeafOfNothingMovesNothing() public {
        Alloc[] memory allocs = new Alloc[](2);
        allocs[0] = Alloc(alice, address(usdc), 0);
        allocs[1] = Alloc(bob, address(usdc), 5e6);
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 5e6);

        rewards.claim(_single(id, alice, address(usdc), 0, Merkle.proof(leaves, 0)));
        assertEq(usdc.balanceOf(alice), 0);
        assertEq(rewards.reserved(address(usdc)), 5e6);
        rewards.claim(_single(id, bob, address(usdc), 5e6, Merkle.proof(leaves, 1)));
        assertEq(rewards.reserved(address(usdc)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                                 BATCHES
    //////////////////////////////////////////////////////////////*/

    function test_batch_isAllOrNothing_exceptForWhatIsPaidAlready() public {
        Alloc[] memory allocs = _five();
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 15e6);

        // Two good claims and one for a wrong amount: nobody is paid.
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](3);
        claims[0] = IndexHolderRewards.Claim(id, allocs[0].account, address(usdc), 1e6, Merkle.proof(leaves, 0));
        claims[1] = IndexHolderRewards.Claim(id, allocs[1].account, address(usdc), 2e6, Merkle.proof(leaves, 1));
        claims[2] = IndexHolderRewards.Claim(id, allocs[2].account, address(usdc), 4e6, Merkle.proof(leaves, 2));
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(claims);
        assertEq(usdc.balanceOf(allocs[0].account), 0);
        assertEq(rewards.reserved(address(usdc)), 15e6);

        // The same claim twice in one batch is paid once.
        claims[2] = claims[0];
        rewards.claim(claims);
        assertEq(usdc.balanceOf(allocs[0].account), 1e6);
        assertEq(usdc.balanceOf(allocs[1].account), 2e6);
        assertEq(rewards.reserved(address(usdc)), 12e6);

        // A keeper's batch in which others have sent two of the three claims
        // first still pays the third. Nobody can fail it by claiming ahead.
        claims[2] = IndexHolderRewards.Claim(id, allocs[2].account, address(usdc), 3e6, Merkle.proof(leaves, 2));
        vm.prank(keeper);
        rewards.claim(claims);
        assertEq(usdc.balanceOf(allocs[2].account), 3e6);

        // An empty batch does nothing.
        rewards.claim(new IndexHolderRewards.Claim[](0));
        assertEq(rewards.reserved(address(usdc)), 9e6);
    }

    function test_batch_thatRunsPastAnEpochsTotal_failsWhole() public {
        // A wrong root: the leaves add up to 15, the epoch set 8 aside.
        Alloc[] memory allocs = _five();
        (uint256 id, bytes32[] memory leaves) = _open(allocs, 8e6);

        IndexHolderRewards.Claim[] memory all = new IndexHolderRewards.Claim[](5);
        for (uint256 i = 0; i < 5; i++) {
            all[i] = IndexHolderRewards.Claim(
                id, allocs[i].account, address(usdc), allocs[i].amount, Merkle.proof(leaves, i)
            );
        }
        // 1 + 2 + 3 fit; the fourth claim takes the epoch past its total.
        vm.expectRevert(IndexHolderRewards.EpochTotalExceeded.selector);
        rewards.claim(all);
        assertEq(rewards.epochClaimed(id, address(usdc)), 0, "nothing was paid");

        // What fits is paid when sent on its own.
        assembly {
            mstore(all, 3)
        }
        rewards.claim(all);
        assertEq(rewards.epochClaimed(id, address(usdc)), 6e6);
        assertEq(rewards.reserved(address(usdc)), 2e6, "the rest of the total, which no leaf fits");
    }

    function test_batch_paysManyHoldersAtOnce() public {
        uint256 n = 200;
        Alloc[] memory allocs = new Alloc[](n);
        uint256 total;
        for (uint256 i = 0; i < n; i++) {
            allocs[i] = Alloc(address(uint160(0xB000 + i)), address(usdc), (i + 1) * 1e3);
            total += allocs[i].amount;
        }
        (uint256 id, bytes32[] memory leaves) = _open(allocs, total);

        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](n);
        for (uint256 i = 0; i < n; i++) {
            claims[i] = IndexHolderRewards.Claim(
                id, allocs[i].account, address(usdc), allocs[i].amount, Merkle.proof(leaves, i)
            );
        }
        uint256 gasBefore = gasleft();
        vm.prank(keeper);
        rewards.claim(claims);
        uint256 perClaim = (gasBefore - gasleft()) / n;

        assertEq(rewards.reserved(address(usdc)), 0);
        assertEq(usdc.balanceOf(address(rewards)), 0);
        for (uint256 i = 0; i < n; i++) {
            assertEq(usdc.balanceOf(allocs[i].account), allocs[i].amount);
        }
        // A first claim to a fresh account, with an eight-step proof: what a keeper pays per holder.
        emit log_named_uint("gas per claim in a batch of 200", perClaim);
        assertLt(perClaim, 90_000);
    }

    function test_epoch_sixteenTokensAtMost_andAllOfThemClaimable() public {
        uint256 n = rewards.MAX_EPOCH_TOKENS();
        address[] memory tokens = new address[](n + 1);
        uint256[] memory totals = new uint256[](n + 1);
        bytes32[] memory leaves = new bytes32[](n);
        for (uint256 i = 0; i <= n; i++) {
            TestToken t = new TestToken("T", 18);
            t.mint(address(rewards), 1e18);
            (tokens[i], totals[i]) = (address(t), 1e18);
            if (i < n) leaves[i] = Merkle.leaf(alice, address(t), 1e18);
        }

        uint64 from = rewards.nextFromBlock();
        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.InvalidEpoch.selector);
        rewards.publishEpoch(Merkle.root(leaves), from, uint64(block.number - 1), tokens, totals, "");

        // Sixteen is fine: one claim per token, in one transaction.
        assembly {
            mstore(tokens, n)
            mstore(totals, n)
        }
        uint256 id = _publish(Merkle.root(leaves), tokens, totals);
        vm.warp(block.timestamp + DELAY);
        IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](n);
        for (uint256 i = 0; i < n; i++) {
            claims[i] = IndexHolderRewards.Claim(id, alice, tokens[i], 1e18, Merkle.proof(leaves, i));
        }
        rewards.claim(claims);
        for (uint256 i = 0; i < n; i++) {
            assertEq(TestToken(tokens[i]).balanceOf(alice), 1e18);
            assertEq(rewards.reserved(tokens[i]), 0);
        }
    }

    /*//////////////////////////////////////////////////////////////
                         REWARD TOKENS THAT MISBEHAVE
    //////////////////////////////////////////////////////////////*/

    function _publishIn(TestToken token, Alloc[] memory allocs, uint256 total)
        internal
        returns (uint256 id, bytes32[] memory leaves)
    {
        leaves = _leaves(allocs);
        (address[] memory tokens, uint256[] memory totals) = _one(address(token), total);
        id = _publish(Merkle.root(leaves), tokens, totals);
        vm.warp(block.timestamp + DELAY);
        vm.roll(block.number + 100);
    }

    function test_token_thatCallsBackCannotClaimTwice() public {
        ReentrantToken evil = new ReentrantToken();
        evil.mint(address(rewards), 30e18);
        Alloc[] memory allocs = new Alloc[](2);
        allocs[0] = Alloc(alice, address(evil), 10e18);
        allocs[1] = Alloc(bob, address(evil), 20e18);
        (uint256 id, bytes32[] memory leaves) = _publishIn(evil, allocs, 30e18);

        // While Alice is paid, the token tries to claim Bob's leaf in the same call.
        evil.arm(rewards, IndexHolderRewards.Claim(id, bob, address(evil), 20e18, Merkle.proof(leaves, 1)));
        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        rewards.claim(_single(id, alice, address(evil), 10e18, Merkle.proof(leaves, 0)));

        assertEq(evil.balanceOf(alice), 0);
        assertEq(rewards.reserved(address(evil)), 30e18, "nothing moved");
    }

    function test_token_thatRefusesOneHolder_blocksThatClaimAndNoOther() public {
        BlockingToken blocking = new BlockingToken();
        blocking.mint(address(rewards), 30e6);
        usdc.mint(address(rewards), 30e6);
        Alloc[] memory allocs = new Alloc[](4);
        allocs[0] = Alloc(alice, address(blocking), 10e6);
        allocs[1] = Alloc(bob, address(blocking), 20e6);
        allocs[2] = Alloc(alice, address(usdc), 10e6);
        allocs[3] = Alloc(bob, address(usdc), 20e6);
        bytes32[] memory leaves = _leaves(allocs);
        address[] memory tokens = new address[](2);
        (tokens[0], tokens[1]) = (address(blocking), address(usdc));
        uint256[] memory totals = new uint256[](2);
        (totals[0], totals[1]) = (30e6, 30e6);
        uint256 id = _publish(Merkle.root(leaves), tokens, totals);
        vm.warp(block.timestamp + DELAY);
        blocking.blockAccount(alice);

        // Alice's claim in that token cannot be paid...
        vm.expectRevert(bytes("blocked"));
        rewards.claim(_single(id, alice, address(blocking), 10e6, Merkle.proof(leaves, 0)));

        // ...and one batch with all she is owed fails with it. Sent apart, her other token is paid.
        IndexHolderRewards.Claim[] memory both = new IndexHolderRewards.Claim[](2);
        both[0] = IndexHolderRewards.Claim(id, alice, address(blocking), 10e6, Merkle.proof(leaves, 0));
        both[1] = IndexHolderRewards.Claim(id, alice, address(usdc), 10e6, Merkle.proof(leaves, 2));
        vm.expectRevert(bytes("blocked"));
        rewards.claim(both);
        rewards.claim(_single(id, alice, address(usdc), 10e6, Merkle.proof(leaves, 2)));
        assertEq(usdc.balanceOf(alice), 10e6);

        // Bob is not affected at all.
        rewards.claim(_single(id, bob, address(blocking), 20e6, Merkle.proof(leaves, 1)));
        assertEq(blocking.balanceOf(bob), 20e6);
        assertEq(rewards.reserved(address(blocking)), 10e6, "Alice's stays set aside for her");

        // Once the token lets her receive again, she is paid.
        blocking.blockAccount(address(0));
        rewards.claim(_single(id, alice, address(blocking), 10e6, Merkle.proof(leaves, 0)));
        assertEq(blocking.balanceOf(alice), 10e6);
    }

    function test_token_thatReportsFailure_isNotCountedAsPaid() public {
        FalseToken quiet = new FalseToken();
        quiet.mint(address(rewards), 10e18);
        Alloc[] memory allocs = new Alloc[](1);
        allocs[0] = Alloc(alice, address(quiet), 10e18);
        (uint256 id,) = _publishIn(quiet, allocs, 10e18);

        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(quiet)));
        rewards.claim(_single(id, alice, address(quiet), 10e18, new bytes32[](0)));
        assertFalse(rewards.claimed(id, alice, address(quiet)));
        assertEq(rewards.reserved(address(quiet)), 10e18);
    }

    function test_token_thatReturnsNothing_isPaidAllTheSame() public {
        // USDT's way: `transfer` returns no value at all.
        NoReturnToken old = new NoReturnToken();
        old.mint(address(rewards), 10e6);
        Alloc[] memory allocs = new Alloc[](1);
        allocs[0] = Alloc(alice, address(old), 10e6);
        leavesOf = _leaves(allocs);
        (address[] memory tokens, uint256[] memory totals) = _one(address(old), 10e6);
        uint256 id = _publish(Merkle.root(leavesOf), tokens, totals);
        vm.warp(block.timestamp + DELAY);

        rewards.claim(_single(id, alice, address(old), 10e6, new bytes32[](0)));
        assertEq(old.balanceOf(alice), 10e6);
        assertEq(rewards.reserved(address(old)), 0);
    }

    function test_token_whoseBalanceShrinks_paysWhileItCan_andPublishesNoMore() public {
        ShrinkingToken melting = new ShrinkingToken();
        melting.mint(address(rewards), 100e18);
        Alloc[] memory allocs = new Alloc[](2);
        allocs[0] = Alloc(alice, address(melting), 60e18);
        allocs[1] = Alloc(bob, address(melting), 40e18);
        (uint256 id, bytes32[] memory leaves) = _publishIn(melting, allocs, 100e18);

        // The token halves every balance: the contract now holds less than it set aside.
        melting.halve(address(rewards));
        assertEq(melting.balanceOf(address(rewards)), 50e18);
        assertEq(rewards.reserved(address(melting)), 100e18);
        assertEq(rewards.budget(address(melting)), 0, "nothing is budget while less is held than is owed");

        // Whoever comes first is paid in full; the next claim cannot be.
        rewards.claim(_single(id, bob, address(melting), 40e18, Merkle.proof(leaves, 1)));
        assertEq(melting.balanceOf(bob), 40e18);
        vm.expectRevert();
        rewards.claim(_single(id, alice, address(melting), 60e18, Merkle.proof(leaves, 0)));

        // And no new epoch can promise what is not there.
        (address[] memory tokens, uint256[] memory totals) = _one(address(melting), 1);
        uint64 from = rewards.nextFromBlock();
        vm.prank(deal_);
        vm.expectRevert(abi.encodeWithSelector(IndexHolderRewards.InsufficientBudget.selector, address(melting)));
        rewards.publishEpoch(keccak256("more"), from, uint64(block.number - 1), tokens, totals, "");
    }

    function test_token_thatTakesAFee_isBudgetedByWhatArrived() public {
        FeeToken fee = new FeeToken();
        fee.mint(address(this), 100e18);
        fee.transfer(address(rewards), 100e18);
        // One percent went to the token; the budget is what the contract holds.
        assertEq(rewards.budget(address(fee)), 99e18);

        Alloc[] memory allocs = new Alloc[](1);
        allocs[0] = Alloc(alice, address(fee), 99e18);
        (address[] memory tokens, uint256[] memory totals) = _one(address(fee), 100e18);
        uint64 from = rewards.nextFromBlock();
        vm.prank(deal_);
        vm.expectRevert(abi.encodeWithSelector(IndexHolderRewards.InsufficientBudget.selector, address(fee)));
        rewards.publishEpoch(keccak256("too much"), from, uint64(block.number - 1), tokens, totals, "");

        (uint256 id,) = _publishIn(fee, allocs, 99e18);
        rewards.claim(_single(id, alice, address(fee), 99e18, new bytes32[](0)));
        // The contract sent all it set aside; what the holder nets is the token's business.
        assertEq(fee.balanceOf(address(rewards)), 0);
        assertEq(rewards.reserved(address(fee)), 0);
        assertEq(fee.balanceOf(alice), 99e18 - 99e18 / 100);
    }

    /*//////////////////////////////////////////////////////////////
                           CANCEL, THEN PUBLISH AGAIN
    //////////////////////////////////////////////////////////////*/

    function test_window_closesForCancellingInTheSecondItOpensForClaiming() public {
        (uint256 id, Alloc[] memory allocs, bytes32[] memory leaves) = _usdcEpoch();
        uint64 claimableAt = rewards.epoch(id).claimableAt;
        usdc.mint(address(rewards), 10e6);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 10e6);
        vm.roll(block.number + 10);

        // One second before: no claim, no next epoch; cancelling is still possible.
        vm.warp(claimableAt - 1);
        vm.expectRevert(abi.encodeWithSelector(IndexHolderRewards.ClaimsNotOpen.selector, claimableAt));
        rewards.claim(_single(id, alice, address(usdc), 60e6, Merkle.proof(leaves, 0)));
        uint64 from = rewards.nextFromBlock();
        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.PreviousEpochNotFinal.selector);
        rewards.publishEpoch(keccak256("next"), from, uint64(block.number - 1), tokens, totals, "");
        uint256 before = vm.snapshotState();
        vm.prank(deal_);
        rewards.cancelEpoch(id);
        vm.revertToState(before);

        // The very second: claims are open, the next epoch can follow, and it is final.
        vm.warp(claimableAt);
        vm.prank(deal_);
        vm.expectRevert(IndexHolderRewards.EpochIsFinal.selector);
        rewards.cancelEpoch(id);
        _claim(id, allocs[0], Merkle.proof(leaves, 0));
        assertEq(usdc.balanceOf(alice), 60e6);
        _publish(keccak256("next"), tokens, totals);
    }

    function test_cancel_leavesEarlierEpochsUnclaimedAmountsSetAside() public {
        // Epoch 1 is final and half claimed. Epoch 2 is published and withdrawn.
        (uint256 first, Alloc[] memory allocs, bytes32[] memory leaves) = _usdcEpoch();
        vm.warp(block.timestamp + DELAY);
        vm.roll(block.number + 100);
        _claim(first, allocs[0], Merkle.proof(leaves, 0));

        usdc.mint(address(rewards), 50e6);
        main.mint(address(rewards), 7e18);
        address[] memory tokens = new address[](2);
        (tokens[0], tokens[1]) = (address(usdc), address(main));
        uint256[] memory totals = new uint256[](2);
        (totals[0], totals[1]) = (50e6, 7e18);
        uint256 second = _publish(keccak256("second"), tokens, totals);
        assertEq(rewards.reserved(address(usdc)), 90e6);
        assertEq(rewards.reserved(address(main)), 7e18);

        vm.prank(deal_);
        rewards.cancelEpoch(second);
        // Both of its tokens are budget again; what epoch 1 still owes is untouched.
        assertEq(rewards.reserved(address(usdc)), 40e6);
        assertEq(rewards.reserved(address(main)), 0);
        assertEq(rewards.budget(address(usdc)), 50e6);
        assertEq(rewards.budget(address(main)), 7e18);

        // The corrected epoch may distribute other tokens than the withdrawn one did.
        (tokens, totals) = _one(address(main), 7e18);
        _publish(keccak256("second, corrected"), tokens, totals);
        assertEq(rewards.reserved(address(main)), 7e18);
        _claim(first, allocs[1], Merkle.proof(leaves, 1));
        assertEq(rewards.reserved(address(usdc)), 10e6);
    }

    function test_cancel_theWithdrawnTreeIsDeadForGood_evenAfterItsBlocksArePaidAgain() public {
        (uint256 wrong,, bytes32[] memory wrongLeaves) = _usdcEpoch();
        vm.prank(deal_);
        rewards.cancelEpoch(wrong);

        // The corrected epoch pays other amounts for the same blocks.
        Alloc[] memory right = new Alloc[](2);
        right[0] = Alloc(alice, address(usdc), 20e6);
        right[1] = Alloc(bob, address(usdc), 80e6);
        bytes32[] memory rightLeaves = _leaves(right);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), 100e6);
        uint256 redo = _publish(Merkle.root(rightLeaves), tokens, totals);
        assertEq(rewards.reserved(address(usdc)), 100e6, "set aside once, not twice");
        vm.warp(block.timestamp + DELAY);

        // The withdrawn tree pays nothing, in its own epoch or in the new one.
        vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        rewards.claim(_single(wrong, alice, address(usdc), 60e6, Merkle.proof(wrongLeaves, 0)));
        vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        rewards.claim(_single(redo, alice, address(usdc), 60e6, Merkle.proof(wrongLeaves, 0)));

        rewards.claim(_single(redo, alice, address(usdc), 20e6, Merkle.proof(rightLeaves, 0)));
        rewards.claim(_single(redo, bob, address(usdc), 80e6, Merkle.proof(rightLeaves, 1)));
        assertEq(usdc.balanceOf(alice) + usdc.balanceOf(bob), 100e6);
        assertEq(rewards.reserved(address(usdc)), 0);
    }

    /*//////////////////////////////////////////////////////////////
                               CONSERVATION
    //////////////////////////////////////////////////////////////*/

    /// Any set of holders and amounts: everybody can claim exactly their leaf,
    /// and afterwards nothing is left set aside.
    function testFuzz_everyLeafClaimsExactly(uint256 seed, uint8 holders) public {
        uint256 n = bound(holders, 1, 40);
        Alloc[] memory allocs = new Alloc[](n);
        uint256 total;
        for (uint256 i = 0; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            allocs[i] = Alloc(address(uint160(0x1000 + i)), address(usdc), bound(seed, 1, 1_000_000e6));
            total += allocs[i].amount;
        }
        bytes32[] memory leaves = _leaves(allocs);

        usdc.mint(address(rewards), total);
        (address[] memory tokens, uint256[] memory totals) = _one(address(usdc), total);
        uint256 id = _publish(Merkle.root(leaves), tokens, totals);
        vm.warp(block.timestamp + DELAY);

        for (uint256 i = 0; i < n; i++) {
            _claim(id, allocs[i], Merkle.proof(leaves, i));
            assertEq(usdc.balanceOf(allocs[i].account), allocs[i].amount);
        }
        assertEq(usdc.balanceOf(address(rewards)), 0);
        assertEq(rewards.reserved(address(usdc)), 0);
        assertEq(rewards.epochClaimed(id, address(usdc)), total);
    }
}
