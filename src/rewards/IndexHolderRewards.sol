// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title IndexHolderRewards
/// @notice Stake-to-earn rewards for the holders of one Bankr index. Holders stake
///         the index's share token and earn any number of reward tokens, each paid
///         out by fixed-rate "programs".
///
///         A program is fixed when opened: token, amount, start and end never
///         change, and nothing can be added to it. To pay more, open another
///         program. That rules out the classic top-up attack, where a dust
///         deposit stretches everybody's stream.
///
///         The contract has one privileged party, the deal that deployed it, and
///         it is not upgradeable. The deal can only allowlist reward tokens and
///         open or cancel its own programs. Programs opened by anyone else can
///         never be cancelled.
contract IndexHolderRewards is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // Per-share accumulator precision. Shares have 18 decimals while rewards may
    // have 6 (USDC), and the accumulator is advanced every time anybody stakes or
    // withdraws, so 1e18 would truncate a small per-second stream to zero.
    uint256 internal constant PRECISION = 1e36;

    uint256 public constant MAX_REWARD_TOKENS = 8;
    // Live programs are capped separately so outside funders can never crowd out
    // the deal's own streams (reward pool, fee share), and the other way round.
    uint256 public constant MAX_DEAL_PROGRAMS = 24;
    uint256 public constant MAX_EXTERNAL_PROGRAMS = 16;
    uint64 public constant MIN_DURATION = 1 days;
    uint64 public constant MAX_DURATION = 365 days;
    uint64 public constant MAX_START_DELAY = 90 days;

    struct RewardToken {
        bool allowed;
        address funder; // who besides the deal may open programs; zero = anyone
        uint256 minAmount; // smallest program in this token
        uint256 rewardPerShare; // cumulative, scaled by PRECISION
    }

    struct Program {
        address token;
        address funder;
        uint64 start;
        uint64 end;
        uint256 amount; // total paid out over [start, end]
        uint256 emitted; // accounted so far, to stakers or to `unallocated`
        uint256 unallocated; // emitted while nobody was staked; goes back to the funder
    }

    IERC20 public immutable stakingToken;
    address public immutable deal;

    uint256 public totalStaked;
    mapping(address => uint256) public balanceOf;

    address[] internal _rewardTokens;
    mapping(address => RewardToken) public rewardToken;

    mapping(address => mapping(address => uint256)) internal _paidPerShare; // account => token => accumulator
    mapping(address => mapping(address => uint256)) internal _accrued; // account => token => unpaid reward

    uint256 public programCount;
    mapping(uint256 => Program) public programs;
    uint256[] internal _livePrograms;
    uint256 public liveDealPrograms;
    uint256 public liveExternalPrograms;

    event Staked(address indexed account, uint256 shares);
    event Withdrawn(address indexed account, uint256 shares);
    event EmergencyWithdrawn(address indexed account, uint256 shares);
    event RewardPaid(address indexed account, address indexed token, uint256 amount);
    event TokenAllowed(address indexed token, address indexed funder, uint256 minAmount);
    event ProgramOpened(
        uint256 indexed programId,
        address indexed token,
        address indexed funder,
        uint256 amount,
        uint64 start,
        uint64 end
    );
    event ProgramCancelled(uint256 indexed programId, uint256 refunded);
    event UnallocatedReclaimed(uint256 indexed programId, address indexed funder, uint256 amount);

    error NotDeal();
    error DealCannotStake();
    error ZeroAmount();
    error InsufficientStake();
    error InvalidToken();
    error TooManyRewardTokens();
    error TokenNotAllowed();
    error NotFunder();
    error AmountTooSmall();
    error InvalidSchedule();
    error TooManyPrograms();
    error TransferAmountMismatch();
    error NotDealProgram();
    error ProgramNotLive();
    error ProgramNotEnded();

    constructor(address stakingToken_, address deal_) {
        require(stakingToken_ != address(0) && deal_ != address(0), InvalidToken());
        stakingToken = IERC20(stakingToken_);
        deal = deal_;
    }

    /*//////////////////////////////////////////////////////////////
                                 STAKING
    //////////////////////////////////////////////////////////////*/

    function stake(uint256 shares) external nonReentrant {
        // The deal may hold index shares of its own (seed, treasury investment).
        // Those must not dilute holders' rewards.
        require(msg.sender != deal, DealCannotStake());
        require(shares > 0, ZeroAmount());

        _accrue();
        _settle(msg.sender);

        totalStaked += shares;
        balanceOf[msg.sender] += shares;
        stakingToken.safeTransferFrom(msg.sender, address(this), shares);

        emit Staked(msg.sender, shares);
    }

    /// @notice Returns staked shares. Never touches reward tokens, so a reward token
    ///         that cannot be transferred can never trap anybody's stake.
    function withdraw(uint256 shares) public nonReentrant {
        _withdraw(msg.sender, shares);
    }

    /// @notice Pays out every reward token.
    function getReward() external nonReentrant {
        _accrue();
        _settle(msg.sender);
        uint256 n = _rewardTokens.length;
        for (uint256 i = 0; i < n; i++) {
            _pay(msg.sender, _rewardTokens[i]);
        }
    }

    /// @notice Pays out one reward token, for when another one cannot be sent.
    function getReward(address token) external nonReentrant {
        _accrue();
        _settle(msg.sender);
        _pay(msg.sender, token);
    }

    /// @notice Withdraws everything and pays out every reward token.
    function exit() external nonReentrant {
        uint256 shares = balanceOf[msg.sender];
        if (shares > 0) {
            _withdraw(msg.sender, shares);
        } else {
            _accrue();
            _settle(msg.sender);
        }
        uint256 n = _rewardTokens.length;
        for (uint256 i = 0; i < n; i++) {
            _pay(msg.sender, _rewardTokens[i]);
        }
    }

    /// @notice Returns the whole stake without running any reward accounting, and
    ///         gives up rewards not yet settled. The way out if reward accounting
    ///         ever fails: nothing in this path can be made to revert by a reward
    ///         token or a program.
    function emergencyWithdraw() external nonReentrant {
        uint256 shares = balanceOf[msg.sender];
        require(shares > 0, ZeroAmount());

        totalStaked -= shares;
        balanceOf[msg.sender] = 0;
        stakingToken.safeTransfer(msg.sender, shares);

        emit EmergencyWithdrawn(msg.sender, shares);
    }

    /*//////////////////////////////////////////////////////////////
                                 PROGRAMS
    //////////////////////////////////////////////////////////////*/

    /// @notice Adds a reward token, or changes who may fund it.
    /// @param funder Who besides the deal may open programs in `token`. Zero lets
    ///        anyone; the deal's own address makes it deal-only.
    /// @param minAmount Smallest program accepted in `token`.
    function allowToken(address token, address funder, uint256 minAmount) external {
        require(msg.sender == deal, NotDeal());
        require(token != address(0) && token != address(stakingToken), InvalidToken());

        RewardToken storage rt = rewardToken[token];
        if (!rt.allowed) {
            require(_rewardTokens.length < MAX_REWARD_TOKENS, TooManyRewardTokens());
            _rewardTokens.push(token);
            rt.allowed = true;
        }
        rt.funder = funder;
        rt.minAmount = minAmount;

        emit TokenAllowed(token, funder, minAmount);
    }

    /// @notice Opens a program and pulls `amount` of `token` from the caller.
    /// @param start Unix time the stream starts; zero means now.
    function openProgram(address token, uint256 amount, uint64 start, uint64 duration)
        external
        nonReentrant
        returns (uint256 programId)
    {
        RewardToken storage rt = rewardToken[token];
        require(rt.allowed, TokenNotAllowed());
        bool byDeal = msg.sender == deal;
        require(byDeal || rt.funder == address(0) || rt.funder == msg.sender, NotFunder());
        require(amount > 0 && amount >= rt.minAmount, AmountTooSmall());

        if (start == 0) start = uint64(block.timestamp);
        require(
            start >= block.timestamp && start <= block.timestamp + MAX_START_DELAY && duration >= MIN_DURATION
                && duration <= MAX_DURATION,
            InvalidSchedule()
        );

        // Drop finished programs first so the caps count only live ones.
        _accrue();
        if (byDeal) {
            require(liveDealPrograms < MAX_DEAL_PROGRAMS, TooManyPrograms());
            liveDealPrograms++;
        } else {
            require(liveExternalPrograms < MAX_EXTERNAL_PROGRAMS, TooManyPrograms());
            liveExternalPrograms++;
        }

        // Fee-on-transfer tokens would leave the program underfunded.
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        require(IERC20(token).balanceOf(address(this)) - balanceBefore == amount, TransferAmountMismatch());

        programId = ++programCount;
        programs[programId] = Program({
            token: token,
            funder: msg.sender,
            start: start,
            end: start + duration,
            amount: amount,
            emitted: 0,
            unallocated: 0
        });
        _livePrograms.push(programId);

        emit ProgramOpened(programId, token, msg.sender, amount, start, start + duration);
    }

    /// @notice Stops one of the deal's own programs and returns what has not been
    ///         streamed yet. What stakers already earned stays theirs.
    function cancelProgram(uint256 programId) external nonReentrant {
        require(msg.sender == deal, NotDeal());
        Program storage p = programs[programId];
        require(p.funder == deal, NotDealProgram());

        _accrue();

        (bool live, uint256 index) = _liveIndex(programId);
        require(live, ProgramNotLive());

        uint256 refund = p.amount - p.emitted;
        p.amount = p.emitted;
        p.end = uint64(block.timestamp);
        if (p.start > p.end) p.start = p.end;
        _removeLive(index, true);

        IERC20(p.token).safeTransfer(deal, refund);

        emit ProgramCancelled(programId, refund);
    }

    /// @notice After a program ends, returns to its funder whatever streamed while
    ///         nobody was staked. Anyone may trigger it; the funder is paid.
    function reclaimUnallocated(uint256 programId) external nonReentrant {
        Program storage p = programs[programId];
        require(p.funder != address(0) && block.timestamp >= p.end, ProgramNotEnded());

        _accrue();

        uint256 amount = p.unallocated;
        require(amount > 0, ZeroAmount());
        p.unallocated = 0;
        IERC20(p.token).safeTransfer(p.funder, amount);

        emit UnallocatedReclaimed(programId, p.funder, amount);
    }

    /*//////////////////////////////////////////////////////////////
                                  VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Rewards `account` could claim in `token` right now.
    function earned(address account, address token) external view returns (uint256) {
        uint256 perShare = rewardToken[token].rewardPerShare;

        if (totalStaked > 0) {
            uint256 n = _livePrograms.length;
            for (uint256 i = 0; i < n; i++) {
                Program storage p = programs[_livePrograms[i]];
                if (p.token != token) continue;
                perShare += Math.mulDiv(_dueBy(p, block.timestamp) - p.emitted, PRECISION, totalStaked);
            }
        }

        return
            _accrued[account][token]
                + Math.mulDiv(balanceOf[account], perShare - _paidPerShare[account][token], PRECISION);
    }

    function rewardTokens() external view returns (address[] memory) {
        return _rewardTokens;
    }

    function livePrograms() external view returns (uint256[] memory) {
        return _livePrograms;
    }

    /*//////////////////////////////////////////////////////////////
                                INTERNALS
    //////////////////////////////////////////////////////////////*/

    function _withdraw(address account, uint256 shares) internal {
        require(shares > 0, ZeroAmount());
        require(balanceOf[account] >= shares, InsufficientStake());

        _accrue();
        _settle(account);

        totalStaked -= shares;
        balanceOf[account] -= shares;
        stakingToken.safeTransfer(account, shares);

        emit Withdrawn(account, shares);
    }

    function _pay(address account, address token) internal {
        uint256 amount = _accrued[account][token];
        if (amount == 0) return;
        _accrued[account][token] = 0;
        IERC20(token).safeTransfer(account, amount);

        emit RewardPaid(account, token, amount);
    }

    /// @dev Cumulative amount a program has streamed by `time`. Exact at the end.
    function _dueBy(Program storage p, uint256 time) internal view returns (uint256) {
        if (time <= p.start) return 0;
        if (time >= p.end) return p.amount;
        return Math.mulDiv(p.amount, time - p.start, p.end - p.start);
    }

    /// @dev Accounts everything streamed since the last call against the current
    ///      `totalStaked`. It runs before every change to `totalStaked`, so each
    ///      interval is credited to the stake that was actually in place.
    function _accrue() internal {
        uint256 staked = totalStaked;
        uint256 i = _livePrograms.length;
        // Backwards, because finished programs are swap-removed.
        while (i > 0) {
            i--;
            Program storage p = programs[_livePrograms[i]];

            uint256 due = _dueBy(p, block.timestamp);
            uint256 delta = due - p.emitted;
            if (delta > 0) {
                p.emitted = due;
                if (staked > 0) {
                    rewardToken[p.token].rewardPerShare += Math.mulDiv(delta, PRECISION, staked);
                } else {
                    p.unallocated += delta;
                }
            }

            if (block.timestamp >= p.end) {
                _removeLive(i, p.funder == deal);
            }
        }
    }

    /// @dev Moves `account`'s share of every reward token into its unpaid balance.
    ///      Runs before every change to the account's stake.
    function _settle(address account) internal {
        uint256 balance = balanceOf[account];
        uint256 n = _rewardTokens.length;
        for (uint256 i = 0; i < n; i++) {
            address token = _rewardTokens[i];
            uint256 perShare = rewardToken[token].rewardPerShare;
            uint256 paid = _paidPerShare[account][token];
            if (perShare == paid) continue;
            if (balance > 0) {
                _accrued[account][token] += Math.mulDiv(balance, perShare - paid, PRECISION);
            }
            _paidPerShare[account][token] = perShare;
        }
    }

    function _liveIndex(uint256 programId) internal view returns (bool found, uint256 index) {
        uint256 n = _livePrograms.length;
        for (uint256 i = 0; i < n; i++) {
            if (_livePrograms[i] == programId) return (true, i);
        }
    }

    function _removeLive(uint256 index, bool byDeal) internal {
        _livePrograms[index] = _livePrograms[_livePrograms.length - 1];
        _livePrograms.pop();
        if (byDeal) liveDealPrograms--;
        else liveExternalPrograms--;
    }
}

/// @notice Deploys one rewards contract per caller, so deals do not carry its
///         creation code in their own bytecode.
contract IndexHolderRewardsFactory {
    event HolderRewardsDeployed(address indexed deal, address indexed stakingToken, address rewards);

    function deploy(address stakingToken) external returns (address rewards) {
        rewards = address(new IndexHolderRewards(stakingToken, msg.sender));
        emit HolderRewardsDeployed(msg.sender, stakingToken, rewards);
    }
}
