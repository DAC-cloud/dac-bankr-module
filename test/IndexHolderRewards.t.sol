// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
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

        vm.expectRevert(IndexHolderRewards.AlreadyClaimed.selector);
        rewards.claim(claims);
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
