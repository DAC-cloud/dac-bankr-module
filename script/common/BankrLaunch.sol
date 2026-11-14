// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {PoolKey} from "../../src/bankr/IBankr.sol";
import {IDopplerFees} from "../../src/bankr/IDoppler.sol";

/*
 * Bankr launches its tokens through the Doppler protocol. These are the parts
 * of Doppler a token creator touches, taken from the verified sources of the
 * contracts deployed on Base.
 */

/// @notice Launch parameters of Doppler's Airlock.
struct AirlockCreateParams {
    uint256 initialSupply;
    uint256 numTokensToSell;
    address numeraire;
    address tokenFactory;
    bytes tokenFactoryData;
    address governanceFactory;
    bytes governanceFactoryData;
    address poolInitializer;
    bytes poolInitializerData;
    address liquidityMigrator;
    bytes liquidityMigratorData;
    address integrator;
    bytes32 salt;
}

struct VestingSchedule {
    uint64 cliff;
    uint64 duration;
}

struct Curve {
    int24 tickLower;
    int24 tickUpper;
    uint16 numPositions;
    uint256 shares;
}

struct BeneficiaryData {
    address beneficiary;
    uint96 shares;
}

/// @notice `InitData` of DopplerHookInitializer.
struct PoolInitData {
    uint24 fee;
    int24 tickSpacing;
    int24 farTick;
    Curve[] curves;
    BeneficiaryData[] beneficiaries;
    address dopplerHook;
    bytes onInitializationDopplerHookCalldata;
    bytes graduationDopplerHookCalldata;
}

struct FeeDistributionInfo {
    uint256 assetFeesToAssetBuybackWad;
    uint256 assetFeesToNumeraireBuybackWad;
    uint256 assetFeesToBeneficiaryWad;
    uint256 assetFeesToLpWad;
    uint256 numeraireFeesToAssetBuybackWad;
    uint256 numeraireFeesToNumeraireBuybackWad;
    uint256 numeraireFeesToBeneficiaryWad;
    uint256 numeraireFeesToLpWad;
}

/// @notice `InitData` of the Rehype hook that adds Bankr's own fees to a pool.
struct RehypeInitData {
    address numeraire;
    address buybackDst;
    uint24 startFee;
    uint24 endFee;
    uint32 durationSeconds;
    uint32 startingTime;
    uint8 feeRoutingMode;
    FeeDistributionInfo feeDistributionInfo;
    BeneficiaryData[] feeBeneficiaries;
}

interface IAirlock {
    function create(AirlockCreateParams calldata params)
        external
        returns (address asset, address pool, address governance, address timelock, address migrationPool);

    function owner() external view returns (address);
}

/// @notice The token itself, with the views the tests read. The vested
///         allocation lives inside it.
interface IDopplerToken {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function vestingStart() external view returns (uint256);
    function vestedTotalAmount() external view returns (uint256);
    function vestingSchedules(uint256 scheduleId) external view returns (uint64 cliff, uint64 duration);
    function vestingOf(address beneficiary, uint256 scheduleId)
        external
        view
        returns (uint256 totalAmount, uint256 releasedAmount);
    function computeAvailableVestedAmount(address beneficiary) external view returns (uint256);

    /// Pays the caller. Zero means everything available.
    function release(uint256 amount) external;

    /// Anyone may call; pays `beneficiary`. Zero means everything available.
    function releaseFor(address beneficiary, uint256 amount) external;
}

/// @notice Doppler on Base, and the configuration Bankr launched "Index Maxi"
///         with (block 56,250,850), the example of a token paired with an index.
library BankrLaunch {
    IAirlock internal constant AIRLOCK = IAirlock(0x660eAaEdEBc968f8f3694354FA8EC0b4c5Ba8D12);
    IDopplerFees internal constant FEES = IDopplerFees(0xBDF938149ac6a781F94FAa0ed45E6A0e984c6544);
    address internal constant TOKEN_FACTORY = 0x89C261C05B5F9b6BcBA07C199b8DeE7cFaD45292;
    address internal constant GOVERNANCE_FACTORY = 0x40Bcb4dDA3BcF7dba30C5d10c31EE2791ed9ddCa;
    address internal constant NOOP_MIGRATOR = 0x6ddfED58D238Ca3195E49d8ac3d4cEa6386E5C33;
    address internal constant REHYPE_HOOK = 0x9982538F41f2ae29ddb9d3D9307010052984FDbB;
    /// Doppler's owner: 5% of the pool fee, required by the protocol.
    address internal constant PROTOCOL_OWNER = 0x21E2ce70511e4FE542a97708e89520471DAa7A66;
    /// Bankr's launcher account: the token's `integrator` and balance-limit `controller`.
    address internal constant BANKR_INTEGRATOR = 0xF60633D02690e2A15A54AB919925F3d038Df163e;

    uint256 internal constant SUPPLY = 100_000_000_000e18;
    uint256 internal constant VESTED = 15_000_000_000e18;
    uint64 internal constant CLIFF = 30 days;
    uint64 internal constant VESTING = 365 days;

    function poolId(PoolKey memory key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }

    /// @dev Index Maxi's launch, with the name, the salt and the creator replaced.
    ///      `creator` receives the vested 15% and 95% of the pool fee.
    function params(string memory name, string memory symbol, address index, address creator, bytes32 salt)
        internal
        view
        returns (AirlockCreateParams memory p)
    {
        p.initialSupply = SUPPLY;
        p.numTokensToSell = SUPPLY - VESTED;
        p.numeraire = index;
        p.tokenFactory = TOKEN_FACTORY;
        p.tokenFactoryData = _tokenData(name, symbol, creator);
        p.governanceFactory = GOVERNANCE_FACTORY;
        p.governanceFactoryData = abi.encode(address(0)); // no timelock: nobody can swap the pool's hook
        p.poolInitializer = address(FEES);
        p.poolInitializerData = abi.encode(_poolData(index, creator));
        p.liquidityMigrator = NOOP_MIGRATOR;
        p.integrator = BANKR_INTEGRATOR;
        p.salt = salt;
    }

    function _tokenData(string memory name, string memory symbol, address creator) private view returns (bytes memory) {
        VestingSchedule[] memory schedules = new VestingSchedule[](1);
        schedules[0] = VestingSchedule({cliff: CLIFF, duration: VESTING});
        address[] memory beneficiaries = new address[](1);
        beneficiaries[0] = creator;
        uint256[] memory scheduleIds = new uint256[](1);
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = VESTED;

        // Routers and pool contracts that may hold more than the launch cap.
        address[] memory uncapped = new address[](12);
        uncapped[0] = 0xBF4195ab0B03e1eB3345dd1e83BeD7650b1ed123;
        uncapped[1] = REHYPE_HOOK;
        uncapped[2] = 0xb92fe925DC43a0ECdE6c8b1a2709c170Ec4fFf4f;
        uncapped[3] = 0x7747F8D2a76BD6345Cc29622a946A929647F2359;
        uncapped[4] = 0x8F10B468b06c6FD214B65F87778827F7D113f996;
        uncapped[5] = 0x6fF5693b99212Da76ad316178A184AB56D299b43;
        uncapped[6] = 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;
        uncapped[7] = 0x09AD820aaC5779683B481c4674208A4e1B024Afa;
        uncapped[8] = 0x20F6ee51340aDEed01A59B0e65cB3703f3dc860c;
        uncapped[9] = address(FEES);
        uncapped[10] = NOOP_MIGRATOR;
        uncapped[11] = 0x498581fF718922c3f8e6A244956aF099B2652b2b;

        return abi.encode(
            name,
            symbol,
            schedules,
            beneficiaries,
            scheduleIds,
            amounts,
            "ipfs://bafkreib5yci2z5wsy7lqlmj3k74towcqordlrozy7izefvdble3c6mauge",
            SUPPLY / 50, // nobody may hold more than 2%...
            uint48(block.timestamp + 5 minutes), // ...for the first five minutes
            BANKR_INTEGRATOR,
            uncapped
        );
    }

    function _poolData(address index, address creator) private pure returns (PoolInitData memory d) {
        d.fee = 7000; // 0.7% pool fee
        d.tickSpacing = 200;
        d.farTick = 887_000;

        d.curves = new Curve[](3);
        d.curves[0] = Curve({tickLower: -170_800, tickUpper: -163_800, numPositions: 1, shares: 0.03e18});
        d.curves[1] = Curve({tickLower: -163_800, tickUpper: -53_800, numPositions: 1, shares: 0.95e18});
        d.curves[2] = Curve({tickLower: -53_800, tickUpper: 887_200, numPositions: 1, shares: 0.02e18});

        // Doppler wants the beneficiaries in address order.
        d.beneficiaries = new BeneficiaryData[](2);
        BeneficiaryData memory protocol = BeneficiaryData({beneficiary: PROTOCOL_OWNER, shares: 0.05e18});
        BeneficiaryData memory own = BeneficiaryData({beneficiary: creator, shares: 0.95e18});
        (d.beneficiaries[0], d.beneficiaries[1]) = creator < PROTOCOL_OWNER ? (own, protocol) : (protocol, own);

        d.dopplerHook = REHYPE_HOOK;
        d.onInitializationDopplerHookCalldata = abi.encode(_hookData(index));
    }

    /// @dev Bankr's add-on: 1.05% on top of the pool fee, starting at 80% and
    ///      falling over the first 14 seconds; part compounds as locked liquidity,
    ///      the rest is paid in the index token to two Bankr accounts.
    function _hookData(address index) private pure returns (RehypeInitData memory h) {
        h.numeraire = index;
        h.buybackDst = 0x000000000000000000000000000000000000dEaD;
        h.startFee = 800_000;
        h.endFee = 10_500;
        h.durationSeconds = 14;
        h.feeRoutingMode = 1;
        h.feeDistributionInfo.assetFeesToNumeraireBuybackWad = 714285714285714286;
        h.feeDistributionInfo.assetFeesToLpWad = 285714285714285714;
        h.feeDistributionInfo.numeraireFeesToBeneficiaryWad = 714285714285714286;
        h.feeDistributionInfo.numeraireFeesToLpWad = 285714285714285714;
        h.feeBeneficiaries = new BeneficiaryData[](2);
        h.feeBeneficiaries[0] =
            BeneficiaryData({beneficiary: 0x042455f9990098e11592be1fBd72E6dC68419b13, shares: 333333333333333333});
        h.feeBeneficiaries[1] =
            BeneficiaryData({beneficiary: 0x5f8DA8F88eC81e27f2E22fCB9CA5D926c595E508, shares: 666666666666666667});
    }
}
