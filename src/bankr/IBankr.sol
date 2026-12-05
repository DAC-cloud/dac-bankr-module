// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// Minimal interfaces for Bankr's index contracts on Base, trimmed from the ABIs
// Bankr publishes (docs.bankr.bot/index-tokens/abis, contracts commit 5bef984).
// Only the calls the module makes are declared; shapes match the ABIs exactly.

struct ModeConfig {
    uint8 mode; // 0 = Off, 1 = Manual, 2 = Auto
    uint8 rule; // 0 = none, 1 = monthly, 2 = drift
    uint16 driftBps;
}

struct Target {
    address token;
    uint16 weightBps;
}

struct CreateParams {
    string name;
    string symbol;
    address[] components;
    uint16[] weightsBps;
    ModeConfig rebalance;
    address rebalancer;
    address feeRecipient;
    address payToken;
    uint256 deadMintAmount;
    uint256 creatorBuyAmount;
    uint256 creatorBuyMinShares;
    bytes32 salt;
    uint16 feeBps;
    uint16 holderShareBps;
}

struct ModeView {
    ModeConfig current;
    ModeConfig pending;
    uint64 pendingEffectiveAt;
    uint64 since;
}

struct PlanView {
    uint64 id;
    uint8 status;
    bool isAuto;
    uint64 proposedAt;
    uint64 startAt;
    uint64 expiresAt;
    bool usesSigned;
    uint16 lossBudgetBps;
    uint16 soldCapBps;
    uint128 navPerShareStartE18;
    uint128 lossPerShareE18;
    uint128 lossReservedPerShareE18;
    uint128 soldPerShareE18;
    uint128 signedSoldPerShareE18;
    uint128 bucketPerShareE18;
    uint64 bucketUpdatedAt;
    uint64 frozenAt;
    uint8 freezeReason;
    uint64 signerEpochAtStart;
    uint64 trancheCount;
    Target[] targets;
}

struct ComponentConfig {
    bool listed;
    bool buyable;
    uint8 assetClass;
    uint8 decimals;
    uint16 swapBandBps;
    uint16 offHoursBandBps;
    uint32 revision;
}

// Uniswap v4 PoolKey (currencies and hooks as plain addresses).
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

interface IIndexFactory {
    function createIndex(CreateParams calldata p) external returns (address vault);
    function predictVault(address creator, bytes32 salt) external view returns (address);
    function isVault(address vault) external view returns (bool);
    function creationOpen() external view returns (bool);
    function isReservedSymbol(string calldata symbol) external view returns (bool);
    function symbolOwner(string calldata symbol) external view returns (address vault);
    function seedFloorUsdE18() external view returns (uint256);
}

interface IRebalancer {
    function proposePlan(address vault, Target[] calldata targets) external returns (uint64 planId);
    function cancelPlan(address vault) external;
    function setMode(address vault, ModeConfig calldata mode) external;
    function applyMode(address vault) external;
    function cancelModeChange(address vault) external;
    function transferRebalancer(address vault, address pending) external;
    function acceptRebalancer(address vault) external;
    function rebalancerOf(address vault) external view returns (address);
    function pendingRebalancerOf(address vault) external view returns (address);
    function modeOf(address vault) external view returns (ModeView memory m);
    function planOf(address vault) external view returns (PlanView memory);
    function nextProposalAt(address vault) external view returns (uint64);
}

interface IFeeSplitter {
    function claim(address token) external returns (uint256);
    function claimTo(address token, address to) external returns (uint256);
    function claimable(address account, address token) external view returns (uint256);
    function setCreatorRecipient(address vault, address newRecipient) external;
    function creatorRecipientOf(address vault) external view returns (address);
    function creatorShareBpsOf(address vault) external view returns (uint16);
    function lifetimeAccrued(address vault, address token) external view returns (uint256);
}

interface IIndexHook {
    function feeBpsOf(address vault) external view returns (uint16);
    function poolsOf(address vault) external view returns (PoolKey memory stableKey, PoolKey memory wethKey);
    function buysPaused(address vault) external view returns (bool);
    function sellsPaused() external view returns (bool);
    function passRequired(address vault) external view returns (bool);
}

// Also a standard ERC-20 with 18 decimals.
interface IIndexVault {
    function components() external view returns (address[] memory);
    function targetWeightBps(address token) external view returns (uint16);
    function circulatingSupply() external view returns (uint256);
    function seedHolder() external view returns (address);
    function createdAt() external view returns (uint64);
    function isLocked() external view returns (bool);
    /// Shares sold or redeemed in this transaction that have not settled yet. Zero in any other.
    function pendingSold() external view returns (uint256);
    /// Shares the index is still streaming to its holders (Bankr's own holder share of the fee).
    function unvested() external view returns (uint256);
    function redeem(
        uint256 shares,
        address to,
        address[] calldata listed,
        uint256[] calldata minAmountsOut,
        address[] calldata forfeit
    ) external returns (address[] memory tokens, uint256[] memory amounts, bool[] memory deferred);
}

interface IIndexLens {
    /// The price module the lens values every component with.
    function priceModule() external view returns (address);
    function navUsdE18(address vault)
        external
        view
        returns (uint256 nav, uint256 circulating, uint256 navPerShareE18, bool complete);
    function previewRedeem(address vault, uint256 shares)
        external
        view
        returns (address[] memory tokens, uint256[] memory amounts);
}

interface IPriceModule {
    function price(address asset) external view returns (uint256 usdE18, uint8 mode, uint64 observedAt);
    /// What `amount` of the asset is worth at that price. Reverts when the asset has no fresh price.
    function valueUsd(address asset, uint256 amount, bool roundUp) external view returns (uint256 usdE18, uint8 mode);
}

interface IComponentRegistry {
    function componentConfig(address token) external view returns (ComponentConfig memory c);
    function isListed(address token) external view returns (bool);
    function isBuyable(address token) external view returns (bool);
}

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPermit2Allowance {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}
