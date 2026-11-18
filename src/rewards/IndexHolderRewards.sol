// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/// @title IndexHolderRewards
/// @notice Pays rewards to the holders of one token, a Bankr index or a token
///         paired with one, without ever touching their tokens. Holders keep
///         the Bankr-issued token in their own wallet; what they are owed is
///         worked out off-chain from the token's transfer history and published
///         here as Merkle roots.
///
///         Funding. Whatever is sent to this contract is budget for the holders:
///         the deal's share of unlocked rewards, a slice of the index fees, a
///         sponsor's tokens. A plain transfer is enough, and nothing ever leaves
///         except through claims.
///
///         Epochs. The deal publishes one root per epoch. An epoch covers a block
///         range that starts where the previous one ended, so every block is paid
///         for exactly once, and it states how much of each token it distributes.
///         Whoever publishes names the range the allocations were worked out
///         for, and it has to be exactly that one: a root computed for other
///         blocks is refused.
///         That amount is set aside from the budget at once, and claims against an
///         epoch can never exceed it: a wrong root can misdirect one epoch's
///         amounts, never anything else.
///
///         Challenge window. Claims open `claimDelay` after an epoch is published.
///         Until then the deal can cancel it (its staked agents by proposal, or
///         the DAC by message) and the amounts return to the budget. After the
///         window an epoch is final.
///
///         Claims pay the holder whoever sends the transaction, so a bot, a keeper
///         or a friend can claim on a holder's behalf. A claim that was paid
///         already is passed over, not refused: a keeper's batch does not fail
///         because somebody else sent one of its claims first.
///
///         Leaves follow OpenZeppelin's StandardMerkleTree with the value
///         `(address account, address token, uint256 amount)`.
contract IndexHolderRewards is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant MAX_EPOCH_TOKENS = 16;
    uint64 public constant MAX_CLAIM_DELAY = 30 days;

    struct Epoch {
        bytes32 root;
        uint64 fromBlock;
        uint64 toBlock;
        uint64 claimableAt;
        bool cancelled;
        address[] tokens;
    }

    struct Claim {
        uint256 epochId;
        address account;
        address token;
        uint256 amount;
        bytes32[] proof;
    }

    /// The token whose holders are paid. Informational: allocations are computed off-chain.
    address public immutable index;
    /// The only address that can publish or cancel epochs.
    address public immutable deal;
    uint64 public immutable claimDelay;

    /// Epoch ids start at 1.
    uint256 public epochCount;
    /// First block the next epoch has to cover.
    uint64 public nextFromBlock;

    mapping(uint256 => Epoch) internal _epochs;
    mapping(uint256 => mapping(address => uint256)) public epochTotal; // epoch => token => set aside
    mapping(uint256 => mapping(address => uint256)) public epochClaimed; // epoch => token => paid out
    mapping(uint256 => mapping(address => mapping(address => bool))) public claimed; // epoch => account => token
    /// token => set aside for published epochs and not paid out yet
    mapping(address => uint256) public reserved;

    event EpochPublished(
        uint256 indexed epochId,
        bytes32 indexed root,
        uint64 fromBlock,
        uint64 toBlock,
        uint64 claimableAt,
        address[] tokens,
        uint256[] totals,
        string uri
    );
    event EpochCancelled(uint256 indexed epochId);
    event Claimed(uint256 indexed epochId, address indexed account, address indexed token, uint256 amount);

    error NotDeal();
    error InvalidEpoch();
    error InvalidBlockRange();
    error PreviousEpochNotFinal();
    error InsufficientBudget(address token);
    error EpochNotFound();
    error EpochIsCancelled();
    error EpochIsFinal();
    error ClaimsNotOpen(uint64 claimableAt);
    error InvalidProof();
    error EpochTotalExceeded();

    constructor(address index_, address deal_, uint64 claimDelay_) {
        require(index_ != address(0) && deal_ != address(0) && claimDelay_ <= MAX_CLAIM_DELAY, InvalidEpoch());
        index = index_;
        deal = deal_;
        claimDelay = claimDelay_;
        nextFromBlock = uint64(block.number);
    }

    /*//////////////////////////////////////////////////////////////
                                  EPOCHS
    //////////////////////////////////////////////////////////////*/

    /// @notice Publishes the allocations for blocks `fromBlock..toBlock` and sets
    ///         `totals` aside from the budget.
    /// @param fromBlock First block the allocations cover. Must be `nextFromBlock`.
    /// @param uri Where the full allocation list can be fetched, for anyone who
    ///        wants to recompute the root.
    function publishEpoch(
        bytes32 root,
        uint64 fromBlock,
        uint64 toBlock,
        address[] calldata tokens,
        uint256[] calldata totals,
        string calldata uri
    ) external returns (uint256 epochId) {
        require(msg.sender == deal, NotDeal());
        checkEpoch(root, fromBlock, toBlock, tokens, totals);

        epochId = ++epochCount;
        Epoch storage e = _epochs[epochId];
        e.root = root;
        e.fromBlock = fromBlock;
        e.toBlock = toBlock;
        e.claimableAt = uint64(block.timestamp) + claimDelay;
        e.tokens = tokens;
        nextFromBlock = toBlock + 1;

        for (uint256 i = 0; i < tokens.length; i++) {
            epochTotal[epochId][tokens[i]] = totals[i];
            reserved[tokens[i]] += totals[i];
        }

        emit EpochPublished(epochId, root, e.fromBlock, toBlock, e.claimableAt, tokens, totals, uri);
    }

    /// @notice Reverts, with the reason, if an epoch with these terms could not
    ///         be published right now. Lets a proposal be checked before the vote.
    function checkEpoch(
        bytes32 root,
        uint64 fromBlock,
        uint64 toBlock,
        address[] calldata tokens,
        uint256[] calldata totals
    ) public view {
        require(
            root != bytes32(0) && tokens.length > 0 && tokens.length == totals.length
                && tokens.length <= MAX_EPOCH_TOKENS,
            InvalidEpoch()
        );
        // Only finished blocks, starting exactly where the last epoch ended. The
        // start is stated, not assumed: it moves when an epoch is cancelled or
        // another is published first, and allocations worked out for one range
        // must not be paid for another.
        require(fromBlock == nextFromBlock && toBlock >= fromBlock && toBlock < block.number, InvalidBlockRange());

        // One epoch in its challenge window at a time, so a cancelled epoch can
        // always hand its block range back to the next one.
        uint256 last = epochCount;
        if (last != 0) {
            Epoch storage previous = _epochs[last];
            require(previous.cancelled || block.timestamp >= previous.claimableAt, PreviousEpochNotFinal());
        }

        for (uint256 i = 0; i < tokens.length; i++) {
            address token = tokens[i];
            require(totals[i] > 0, InvalidEpoch());
            for (uint256 j = 0; j < i; j++) {
                require(tokens[j] != token, InvalidEpoch());
            }
            require(budget(token) >= totals[i], InsufficientBudget(token));
        }
    }

    /// @notice Withdraws an epoch during its challenge window. Its amounts return
    ///         to the budget and its blocks to the next epoch.
    function cancelEpoch(uint256 epochId) external {
        require(msg.sender == deal, NotDeal());
        Epoch storage e = _epochs[epochId];
        require(e.root != bytes32(0), EpochNotFound());
        require(!e.cancelled, EpochIsCancelled());
        require(block.timestamp < e.claimableAt, EpochIsFinal());

        e.cancelled = true;
        // No later epoch can exist: publishing waits for this one to be final.
        nextFromBlock = e.fromBlock;
        for (uint256 i = 0; i < e.tokens.length; i++) {
            address token = e.tokens[i];
            reserved[token] -= epochTotal[epochId][token];
        }

        emit EpochCancelled(epochId);
    }

    /*//////////////////////////////////////////////////////////////
                                  CLAIMS
    //////////////////////////////////////////////////////////////*/

    /// @notice Pays each claim to its `account`. Anyone may send this. Claims
    ///         that were paid already are passed over; anything else that
    ///         cannot be paid fails the whole call.
    function claim(Claim[] calldata claims) external nonReentrant {
        for (uint256 i = 0; i < claims.length; i++) {
            Claim calldata c = claims[i];
            Epoch storage e = _epochs[c.epochId];

            require(e.root != bytes32(0), EpochNotFound());
            require(!e.cancelled, EpochIsCancelled());
            require(block.timestamp >= e.claimableAt, ClaimsNotOpen(e.claimableAt));
            if (claimed[c.epochId][c.account][c.token]) continue;

            bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(c.account, c.token, c.amount))));
            require(MerkleProof.verifyCalldata(c.proof, e.root, leaf), InvalidProof());

            // The root's sums cannot be checked on-chain. Capping what an epoch
            // pays at what was set aside for it keeps a malformed root from
            // reaching other epochs or the unallocated budget.
            uint256 paid = epochClaimed[c.epochId][c.token] + c.amount;
            require(paid <= epochTotal[c.epochId][c.token], EpochTotalExceeded());

            claimed[c.epochId][c.account][c.token] = true;
            epochClaimed[c.epochId][c.token] = paid;
            reserved[c.token] -= c.amount;
            IERC20(c.token).safeTransfer(c.account, c.amount);

            emit Claimed(c.epochId, c.account, c.token, c.amount);
        }
    }

    /*//////////////////////////////////////////////////////////////
                                  VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice What is held in `token` and not set aside for any epoch yet.
    function budget(address token) public view returns (uint256) {
        uint256 balance = IERC20(token).balanceOf(address(this));
        uint256 r = reserved[token];
        return balance > r ? balance - r : 0;
    }

    function epoch(uint256 epochId) external view returns (Epoch memory) {
        return _epochs[epochId];
    }
}

/// @notice Deploys one rewards contract per caller, so deals do not carry its
///         creation code in their own bytecode.
contract IndexHolderRewardsFactory {
    event HolderRewardsDeployed(address indexed deal, address indexed index, address rewards);

    function deploy(address index, uint64 claimDelay) external returns (address rewards) {
        rewards = address(new IndexHolderRewards(index, msg.sender, claimDelay));
        emit HolderRewardsDeployed(msg.sender, index, rewards);
    }
}
