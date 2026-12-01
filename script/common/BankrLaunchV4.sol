// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IBankrLaunchFactory} from "../../src/bankr/IBankrLaunch.sol";

/*
 * Launching a token through Bankr's own contracts (Launch v4, the Launch SDK's
 * `bankr_v4`), for tests and scripts on a fork of Base. The structs are those
 * of Bankr's verified IBankrLaunchFactory.sol and IBankrLaunchpadRegistry.sol.
 *
 * A launch names a launchpad. Bankr's own (id 0) takes only launches Bankr has
 * signed; a launchpad registered with no signer takes anybody's. So a launch
 * here goes through a launchpad of its own, registered on the fork with the
 * registry's bond, and with a new launchpad's settings: the same economics as
 * a bankrbot launch on a white-label pad, and no community takeover.
 */

struct FeeSchedule {
    uint24 startPips;
    uint24 steadyPips;
    uint32 decaySecs;
}

struct LaunchEconomics {
    FeeSchedule buy;
    FeeSchedule sell;
    uint16 referrerBps;
    uint16 holdersBps;
    uint16 autoLpBps;
    uint16 buybackBps;
    uint16 vestToHoldersBps;
    uint64 vestToHoldersCliff;
    uint64 vestToHoldersDuration;
}

struct FeeRecipient {
    address recipient;
    uint16 shareBps;
}

struct VestingAllocation {
    address recipient;
    uint256 amount;
    uint64 cliff;
    uint64 duration;
    bool push;
}

struct LaunchAuthorization {
    bytes32 nonce;
    uint256 deadline;
    bytes signature;
}

struct PriceAttestation {
    uint256 priceUsdE18;
    uint64 observedAt;
    uint64 expiresAt;
    bytes signature;
}

struct LaunchExtension {
    uint8 id;
    bytes params;
    address payee;
    address ext;
    bytes32 codehash;
    uint24 maxBuyPips;
    uint24 maxSellPips;
    bool quoteOnly;
    uint32 sunsetSecs;
    uint24 quoteGas;
    uint24 afterGas;
}

struct LaunchParams {
    string name;
    string symbol;
    string metadataUri;
    address metadataAdmin;
    bytes32 salt;
    address quote;
    uint256 totalSupply;
    int24 expectedStartTick;
    uint256 deadline;
    uint256 curveId;
    LaunchEconomics econ;
    FeeRecipient[] feeRecipients;
    bool allowOpenCodeFeeRecipients;
    address vestingRecipient;
    uint16 vestBps;
    bool allowCodeVestingRecipient;
    VestingAllocation[] extraAllocations;
    address[] capExclusions;
    uint256 devBuyAmountIn;
    uint256 devBuyMinOut;
    uint64 launchpadId;
    uint16 maxOperatorShareBps;
    bytes32 operatorPayeesHash;
    LaunchAuthorization authorization;
    PriceAttestation priceAttestation;
    LaunchExtension extension;
    uint64 startTime;
    bytes options;
}

struct LaunchResult {
    address token;
    bytes32 poolId;
    address distributor;
    address vestingEscrow;
    uint256 devBuyOut;
}

interface IBankrLauncher {
    function launch(LaunchParams calldata p) external payable returns (LaunchResult memory);
}

interface IBankrLaunchpadRegistry {
    function register(
        address signer,
        address[] calldata payees,
        uint256[] calldata steadySharesWad,
        string calldata uri
    ) external payable returns (uint64 id);
    function registrationBondWei() external view returns (uint256);
}

library BankrLaunchV4 {
    IBankrLaunchFactory internal constant FACTORY = IBankrLaunchFactory(0x8cdE4Edb9A51909eef93F102f5Ce1b950769792E);
    IBankrLaunchpadRegistry internal constant REGISTRY =
        IBankrLaunchpadRegistry(0x893Bfef8dD523e9cf28f91498eE305Cbeb37ac80);
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    /// The default supply and the creator's vest on a new launchpad: 15% over a year after a 30-day cliff.
    uint256 internal constant SUPPLY = 100_000_000_000e18;
    uint256 internal constant VESTED = SUPPLY * 1_500 / 10_000;
    uint64 internal constant CLIFF = 30 days;
    uint64 internal constant DURATION = 365 days;
    /// The fee schedule after the opening decay: 1% each way.
    uint24 internal constant STEADY_PIPS = 10_000;
    uint32 internal constant DECAY_SECS = 20;

    /// @dev A WETH-quoted launch as Bankr's launch flow writes one (taken from a
    ///      live launch on Base of 2026-11-30): 1% each way after a 50% opening
    ///      fee that decays over twenty seconds, 11.67% of the creator side to the
    ///      holders and 30% to auto-LP, 15% vested to `recipient`. `recipient`
    ///      is also the sole fee recipient; a contract may be either only if the
    ///      launch says so, as it does here. The start tick is the one that
    ///      launch used, valid for WETH's price around that block.
    function params(string memory name, string memory symbol, uint64 launchpadId, address recipient, bytes32 salt)
        internal
        view
        returns (LaunchParams memory p)
    {
        p.name = name;
        p.symbol = symbol;
        p.salt = salt;
        p.quote = WETH;
        p.expectedStartTick = -235_200;
        p.deadline = block.timestamp + 20 minutes;
        p.econ.buy = FeeSchedule(500_000, STEADY_PIPS, DECAY_SECS);
        p.econ.sell = FeeSchedule(500_000, STEADY_PIPS, DECAY_SECS);
        p.econ.holdersBps = 1_167;
        p.econ.autoLpBps = 3_000;
        p.feeRecipients = new FeeRecipient[](1);
        p.feeRecipients[0] = FeeRecipient(recipient, 10_000);
        p.vestingRecipient = recipient;
        p.vestBps = 1_500;
        p.allowCodeVestingRecipient = true;
        p.launchpadId = launchpadId;
    }

    /// @dev Registers an open launchpad: no signer, no payees.
    function registerOpenPad() internal returns (uint64 id) {
        uint256 bond = REGISTRY.registrationBondWei();
        id = REGISTRY.register{value: bond}(address(0), new address[](0), new uint256[](0), "");
    }
}
