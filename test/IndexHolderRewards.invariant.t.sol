// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IndexHolderRewards, IndexHolderRewardsFactory} from "../src/rewards/IndexHolderRewards.sol";
import {TestToken} from "./IndexHolderRewards.t.sol";
import {Merkle} from "./base/Merkle.sol";

/// @notice Drives a rewards contract with random funding, epochs, cancellations
///         and claims, and keeps its own books of what should have happened.
///         Every call states what the contract must do with it, whether that
///         is paying or refusing, so a wrong refusal fails as surely as a wrong
///         payment.
contract RewardsHandler is Test {
    struct Alloc {
        address account;
        address token;
        uint256 amount;
    }

    IndexHolderRewards public immutable rewards;
    address public immutable deal;
    TestToken[2] public tokens;
    address[6] public holders;

    uint256 public epochs;
    mapping(uint256 => Alloc[]) internal _allocs;
    mapping(uint256 => bytes32[]) internal _leaves;
    mapping(uint256 => bool) public cancelled;
    mapping(uint256 => mapping(address => uint256)) public total; // epoch => token => set aside
    mapping(bytes32 => bool) internal _claimed;

    mapping(address => uint256) public funded;
    mapping(address => uint256) public paid;
    mapping(address => mapping(address => uint256)) public received; // account => token

    // How often each thing happened, to see that a run did exercise the contract.
    uint256 public published;
    uint256 public cancellations;
    uint256 public claims;
    uint256 public repeats;
    uint256 public refusals;

    constructor(IndexHolderRewards rewards_, address deal_, TestToken a, TestToken b) {
        rewards = rewards_;
        deal = deal_;
        tokens[0] = a;
        tokens[1] = b;
        for (uint256 i = 0; i < holders.length; i++) {
            holders[i] = address(uint160(0xC0FFEE00 + i));
        }
    }

    function allocCount(uint256 epochId) external view returns (uint256) {
        return _allocs[epochId].length;
    }

    /*//////////////////////////////////////////////////////////////
                                 ACTIONS
    //////////////////////////////////////////////////////////////*/

    function fund(uint256 which, uint256 amount) external {
        TestToken token = tokens[which % 2];
        amount = bound(amount, 1, 1e24);
        token.mint(address(rewards), amount);
        funded[address(token)] += amount;
    }

    function pass(uint256 time) external {
        vm.warp(block.timestamp + bound(time, 1, 2 days));
        vm.roll(block.number + 1 + time % 40);
    }

    /// @param mode 0: the total is half of what the leaves add up to (a wrong
    ///        root); 1: the total is more than the leaves; otherwise exact.
    function publish(uint256 seed, uint8 entries, uint8 mode) external {
        vm.roll(block.number + 1 + seed % 20);
        uint256 id = epochs + 1;
        (address[] memory list, uint256[] memory totals) = _draw(id, seed, bound(entries, 1, 12), mode);
        if (list.length == 0) return;

        bytes32[] memory leaves = new bytes32[](_allocs[id].length);
        for (uint256 i = 0; i < leaves.length; i++) {
            Alloc memory a = _allocs[id][i];
            leaves[i] = Merkle.leaf(a.account, a.token, a.amount);
        }
        bytes32 root = Merkle.root(leaves);
        uint64 from = rewards.nextFromBlock();
        uint64 to = uint64(block.number - 1);

        // One epoch in its challenge window at a time. Most of the time the
        // agents wait for the previous one; sometimes they try too early.
        if (epochs > 0 && !cancelled[epochs] && mode % 5 != 0) _waitFor(epochs);
        if (epochs > 0 && !cancelled[epochs] && block.timestamp < rewards.epoch(epochs).claimableAt) {
            vm.expectRevert(IndexHolderRewards.PreviousEpochNotFinal.selector);
            vm.prank(deal);
            rewards.publishEpoch(root, from, to, list, totals, "");
            refusals++;
            return;
        }

        vm.prank(deal);
        assertEq(rewards.publishEpoch(root, from, to, list, totals, ""), id);
        epochs = id;
        _leaves[id] = leaves;
        for (uint256 i = 0; i < list.length; i++) {
            total[id][list[i]] = totals[i];
        }
        published++;
    }

    /// @dev Draws the allocations of epoch `id` into storage: up to twelve
    ///      (holder, token) pairs, each at most once, starting somewhere at
    ///      random. Returns the tokens the epoch distributes and how much it
    ///      sets aside of each; no tokens when there is nothing to publish.
    function _draw(uint256 id, uint256 seed, uint256 n, uint8 mode)
        internal
        returns (address[] memory list, uint256[] memory totals)
    {
        delete _allocs[id];
        uint256[2] memory budget = [rewards.budget(address(tokens[0])), rewards.budget(address(tokens[1]))];
        uint256[2] memory sum;
        uint256 first = seed % 12;
        for (uint256 i = 0; i < n; i++) {
            uint256 pair = (first + i) % 12;
            if (budget[pair % 2] == 0) continue;
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 amount = bound(seed, 0, budget[pair % 2] / 12);
            _allocs[id].push(Alloc(holders[pair / 2], address(tokens[pair % 2]), amount));
            sum[pair % 2] += amount;
        }

        list = new address[](2);
        totals = new uint256[](2);
        uint256 count;
        for (uint256 t = 0; t < 2 && _allocs[id].length > 0; t++) {
            uint256 amount = sum[t];
            if (mode % 4 == 0) amount = sum[t] / 2;
            else if (mode % 4 == 1) amount = sum[t] + (budget[t] - sum[t]) / 3;
            if (amount == 0) continue;
            (list[count], totals[count]) = (address(tokens[t]), amount);
            count++;
        }
        assembly {
            mstore(list, count)
            mstore(totals, count)
        }
    }

    function cancel(uint256 seed) external {
        if (epochs == 0) return;
        // Mostly the latest epoch, the only one that can still be in its window.
        uint256 id = seed % 4 == 0 ? 1 + seed % epochs : epochs;

        if (cancelled[id]) {
            vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        } else if (block.timestamp >= rewards.epoch(id).claimableAt) {
            vm.expectRevert(IndexHolderRewards.EpochIsFinal.selector);
        } else {
            cancelled[id] = true;
            cancellations++;
            vm.prank(deal);
            rewards.cancelEpoch(id);
            return;
        }
        refusals++;
        vm.prank(deal);
        rewards.cancelEpoch(id);
    }

    /// @dev One leaf of one epoch, whatever state both are in.
    function claim(uint256 epochSeed, uint256 leafSeed) external {
        if (epochs == 0) return;
        uint256 id = 1 + epochSeed % epochs;
        Alloc memory a = _allocs[id][leafSeed % _allocs[id].length];
        bytes32[] memory proof = Merkle.proof(_leaves[id], leafSeed % _allocs[id].length);
        // Holders mostly come once claims are open; sometimes one is early.
        if (!cancelled[id] && epochSeed % 7 != 0) _waitFor(id);

        if (_expectRefusal(id, a.account, a.token, a.amount)) {
            refusals++;
            rewards.claim(_single(id, a, proof));
            return;
        }
        // Paid already: the call goes through and moves nothing.
        bool again = _claimed[_key(id, a.account, a.token)];
        rewards.claim(_single(id, a, proof));
        if (again) repeats++;
        else _record(id, a);
    }

    /// @dev A real proof with another amount, or for another account: never paid.
    function claimForged(uint256 epochSeed, uint256 leafSeed, uint256 tweak) external {
        if (epochs == 0) return;
        uint256 id = 1 + epochSeed % epochs;
        uint256 i = leafSeed % _allocs[id].length;
        Alloc memory a = _allocs[id][i];
        if (tweak % 2 == 0) a.amount += 1 + tweak % 1e6;
        else a.account = address(uint160(a.account) + 1 + uint160(tweak % 1000));

        IndexHolderRewards.Epoch memory e = rewards.epoch(id);
        if (cancelled[id]) {
            vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        } else if (block.timestamp < e.claimableAt) {
            vm.expectRevert(abi.encodeWithSelector(IndexHolderRewards.ClaimsNotOpen.selector, e.claimableAt));
        } else if (_claimed[_key(id, a.account, a.token)]) {
            // The forged amount is for an account and token already paid: passed over before the proof is looked at.
            repeats++;
            rewards.claim(_single(id, a, Merkle.proof(_leaves[id], i)));
            return;
        } else {
            vm.expectRevert(IndexHolderRewards.InvalidProof.selector);
        }
        refusals++;
        rewards.claim(_single(id, a, Merkle.proof(_leaves[id], i)));
    }

    /// @dev Everything still claimable in one epoch, as a keeper would send it: in one batch.
    function claimEpoch(uint256 epochSeed) external {
        if (epochs == 0) return;
        uint256 id = 1 + epochSeed % epochs;
        if (cancelled[id]) return;
        _waitFor(id);

        Alloc[] storage allocs = _allocs[id];
        IndexHolderRewards.Claim[] memory batch = new IndexHolderRewards.Claim[](allocs.length);
        uint256 count;
        uint256[2] memory running =
            [rewards.epochClaimed(id, address(tokens[0])), rewards.epochClaimed(id, address(tokens[1]))];
        for (uint256 i = 0; i < allocs.length; i++) {
            Alloc memory a = allocs[i];
            bool again = _claimed[_key(id, a.account, a.token)];
            uint256 t = a.token == address(tokens[0]) ? 0 : 1;
            // A wrong root's leaves stop being payable when its total is used up.
            if (!again && running[t] + a.amount > total[id][a.token]) continue;
            batch[count++] = IndexHolderRewards.Claim(id, a.account, a.token, a.amount, Merkle.proof(_leaves[id], i));
            // What others claimed first stays in the batch, as it would in a keeper's: it is passed over.
            if (again) {
                repeats++;
            } else {
                running[t] += a.amount;
                _record(id, a);
            }
        }
        assembly {
            mstore(batch, count)
        }
        rewards.claim(batch);
    }

    /*//////////////////////////////////////////////////////////////
                                 HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Moves the clock to the end of an epoch's challenge window, if it is not over yet.
    function _waitFor(uint256 id) internal {
        uint256 claimableAt = rewards.epoch(id).claimableAt;
        if (block.timestamp < claimableAt) vm.warp(claimableAt);
    }

    /// @dev Sets up `vm.expectRevert` with the refusal the contract owes this claim, if it owes one.
    function _expectRefusal(uint256 id, address account, address token, uint256 amount) internal returns (bool) {
        IndexHolderRewards.Epoch memory e = rewards.epoch(id);
        if (cancelled[id]) {
            vm.expectRevert(IndexHolderRewards.EpochIsCancelled.selector);
        } else if (block.timestamp < e.claimableAt) {
            vm.expectRevert(abi.encodeWithSelector(IndexHolderRewards.ClaimsNotOpen.selector, e.claimableAt));
        } else if (_claimed[_key(id, account, token)]) {
            return false;
        } else if (rewards.epochClaimed(id, token) + amount > total[id][token]) {
            vm.expectRevert(IndexHolderRewards.EpochTotalExceeded.selector);
        } else {
            return false;
        }
        return true;
    }

    function _record(uint256 id, Alloc memory a) internal {
        _claimed[_key(id, a.account, a.token)] = true;
        paid[a.token] += a.amount;
        received[a.account][a.token] += a.amount;
        claims++;
    }

    function _key(uint256 id, address account, address token) internal pure returns (bytes32) {
        return keccak256(abi.encode(id, account, token));
    }

    function _single(uint256 id, Alloc memory a, bytes32[] memory proof)
        internal
        pure
        returns (IndexHolderRewards.Claim[] memory list)
    {
        list = new IndexHolderRewards.Claim[](1);
        list[0] = IndexHolderRewards.Claim(id, a.account, a.token, a.amount, proof);
    }
}

/// @notice What must hold for a rewards contract after any sequence of
///         funding, publishing, cancelling and claiming.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 200
/// forge-config: default.invariant.fail-on-revert = true
contract IndexHolderRewardsInvariantTest is Test {
    IndexHolderRewards rewards;
    RewardsHandler handler;
    TestToken[2] tokens;
    uint256 startBlock;

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.roll(1_000);
        startBlock = block.number;

        tokens[0] = new TestToken("USDC", 6);
        tokens[1] = new TestToken("MAIN", 18);
        address deal = makeAddr("deal");
        IndexHolderRewardsFactory factory = new IndexHolderRewardsFactory();
        vm.prank(deal);
        rewards = IndexHolderRewards(factory.deploy(makeAddr("index"), 1 days));

        handler = new RewardsHandler(rewards, deal, tokens[0], tokens[1]);
        targetContract(address(handler));
    }

    /// The contract holds exactly what was sent to it less what it paid, what it
    /// has set aside is what its live epochs still owe, and no epoch has paid
    /// more than it set aside.
    function invariant_everyTokenIsAccountedFor() public view {
        uint256 epochs = handler.epochs();
        for (uint256 t = 0; t < 2; t++) {
            address token = address(tokens[t]);
            uint256 balance = tokens[t].balanceOf(address(rewards));
            assertEq(balance, handler.funded(token) - handler.paid(token), "holds funded less paid");

            uint256 owed;
            for (uint256 id = 1; id <= epochs; id++) {
                uint256 set = rewards.epochTotal(id, token);
                uint256 out = rewards.epochClaimed(id, token);
                assertEq(set, handler.total(id, token), "the total an epoch was published with");
                assertLe(out, set, "an epoch never pays more than it set aside");
                if (!handler.cancelled(id)) owed += set - out;
                else assertEq(out, 0, "a cancelled epoch paid nothing");
            }
            assertEq(rewards.reserved(token), owed, "set aside: what live epochs still owe");
            assertLe(owed, balance, "everything owed is there to be paid");
            assertEq(rewards.budget(token), balance - owed, "the rest is budget");
        }
    }

    /// Every holder has received exactly the leaves that were claimed for them.
    function invariant_nobodyIsPaidMoreThanTheirLeaves() public view {
        for (uint256 i = 0; i < 6; i++) {
            address holder = handler.holders(i);
            for (uint256 t = 0; t < 2; t++) {
                assertEq(tokens[t].balanceOf(holder), handler.received(holder, address(tokens[t])));
            }
        }
    }

    /// The live epochs cover the blocks since the contract's first one, with no
    /// gap and no overlap, and the next epoch starts where they end.
    function invariant_everyBlockIsPaidForOnce() public view {
        uint256 next = startBlock;
        uint256 epochs = handler.epochs();
        assertEq(rewards.epochCount(), epochs);
        for (uint256 id = 1; id <= epochs; id++) {
            IndexHolderRewards.Epoch memory e = rewards.epoch(id);
            assertEq(e.cancelled, handler.cancelled(id));
            if (e.cancelled) continue;
            assertEq(e.fromBlock, next, "starts where the last live epoch ended");
            assertGe(e.toBlock, e.fromBlock);
            next = uint256(e.toBlock) + 1;
        }
        assertEq(rewards.nextFromBlock(), next);
    }

    /// Not an invariant of the contract: shows what a run did, so that a run
    /// that never published or claimed anything does not pass for a test.
    function afterInvariant() public view {
        console2.log("epochs published", handler.published());
        console2.log("  cancelled     ", handler.cancellations());
        console2.log("claims paid     ", handler.claims());
        console2.log("  sent again    ", handler.repeats());
        console2.log("calls refused   ", handler.refusals());
    }
}
