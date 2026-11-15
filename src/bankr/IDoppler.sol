// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {PoolKey} from "./IBankr.sol";

/*
 * Bankr launches its tokens through the Doppler protocol. These are the parts
 * of Doppler a token's creator touches, taken from the verified sources of the
 * contracts deployed on Base.
 */

/// @notice Doppler's pool initializer, which Bankr's docs call the "Fees Manager".
///         It holds the locked liquidity of every launch and splits the pool fee
///         among beneficiaries: 95% to the creator, 5% to Doppler.
interface IDopplerFees {
    /// Pulls the pool's fees in and pays the caller its share. Reverts for a
    /// pool that is not in the locked state.
    function collectFees(bytes32 poolId) external returns (uint128 fees0, uint128 fees1);

    /// Moves the caller's whole share to `newBeneficiary`. One step, no
    /// acceptance. Both are paid what they had accrued until then, so this
    /// can send fees to an address that did not ask for them.
    function updateBeneficiary(bytes32 poolId, address newBeneficiary) external;

    /// A beneficiary's share of the pool fee; 1e18 is all of it.
    function getShares(bytes32 poolId, address beneficiary) external view returns (uint256);

    /// `status` 2 is Locked: the liquidity can never be withdrawn.
    function getState(address asset)
        external
        view
        returns (
            address numeraire,
            uint256 totalTokensOnBondingCurve,
            address dopplerHook,
            bytes memory graduationDopplerHookCalldata,
            uint8 status,
            PoolKey memory poolKey,
            int24 farTick
        );
}

/// @notice A token launched through Doppler (DopplerERC20V1). The creator's
///         vested allocation sits inside the token. Its recipient is fixed at
///         launch and cannot be changed.
interface IDopplerToken {
    function vestingOf(address beneficiary, uint256 scheduleId)
        external
        view
        returns (uint256 totalAmount, uint256 releasedAmount);

    function computeAvailableVestedAmount(address beneficiary) external view returns (uint256);
    function computeAvailableVestedAmount(address beneficiary, uint256 scheduleId) external view returns (uint256);

    /// Anyone may call; pays `beneficiary`. Zero means everything available.
    function releaseFor(address beneficiary, uint256 amount) external;
    function releaseFor(address beneficiary, uint256 scheduleId, uint256 amount) external;
}

library DopplerPool {
    uint8 internal constant STATUS_LOCKED = 2;

    function id(PoolKey memory key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }
}
