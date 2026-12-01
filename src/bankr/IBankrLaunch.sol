// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {PoolKey} from "./IBankr.sol";

/*
 * Bankr's own launch contracts ("Bankr Launch v4", the Launch SDK's
 * `bankr_v4`): the parts a token's creator touches, taken from the verified
 * sources of the contracts deployed on Base. Since the end of November 2026
 * Bankr launches every new token through them; Doppler (IDoppler.sol) carries
 * the tokens launched before.
 *
 * A launch makes an ERC-20 and its Uniswap v4 pool behind Bankr's hook. The
 * pool's liquidity sits in Bankr's locker, which has no function to remove
 * it. The hook takes the whole trading fee and books it into the fee ledger,
 * per pool, in buckets; the creator's bucket is shared out to the launch's
 * fee recipients (and its launchpad's payees, the holders and auto-LP).
 * A creator's vested allocation sits in an escrow of its own.
 */

/// @notice The launch factory: which pool, and which vesting escrow, a token has.
interface IBankrLaunchFactory {
    /// The pool a token launched here trades in. Zero for any other token.
    function poolOf(address token) external view returns (bytes32 poolId, PoolKey memory key);

    /// The escrow that holds the token's vested allocations. Zero when it has none.
    function vestingEscrowOf(address token) external view returns (address);

    /// Who launched the token. Zero for a token not launched here.
    function launcherOf(address token) external view returns (address);

    /// The fee ledger every launch books its fees into.
    function ledger() external view returns (address);
}

/// @notice The fee ledger. Its payout functions keep Doppler's Fees Manager ABI.
interface IBankrFeeLedger {
    /// Pays the caller its share of the bucket, in both of the pool's currencies.
    /// Reverts for a caller without a share.
    function collectFees(bytes32 bucketId) external returns (uint128 fees0, uint128 fees1);

    /// Moves the caller's whole entry in the bucket to `newBeneficiary`, paying
    /// the caller what it had accrued first. One step, no acceptance. Refused
    /// for an address that already holds an entry, and for Bankr's own
    /// contracts.
    function updateBeneficiary(bytes32 bucketId, address newBeneficiary) external;

    /// A beneficiary's share of the bucket; 1e18 is all of it.
    function getShares(bytes32 bucketId, address beneficiary) external view returns (uint256);

    /// What the beneficiary could collect now, in currency0 and currency1.
    function claimable(bytes32 bucketId, address beneficiary) external view returns (uint256, uint256);

    /// Fees credited to an account outside a bucket (a takeover's settlement, a
    /// referral), waiting for it to withdraw them.
    function balances(address account, address currency) external view returns (uint256);

    /// Pays the caller its balances in `currencies`, after settling `bucketIds` into them.
    function withdraw(bytes32[] calldata bucketIds, address[] calldata currencies) external;

    /// With claims restricted, only the account itself (and its claim operators)
    /// can have its fees paid out. Bankr names a contract as a launch's fee
    /// recipient only once it has restricted its claims.
    function setClaimRestricted(bool restricted) external;

    function claimRestricted(address account) external view returns (bool);

    /// True for a creator bucket whose launch allowed a community takeover:
    /// Bankr's takeover authority can move the creators' share to somebody
    /// else, after a public notice.
    function ctoEligible(bytes32 bucketId) external view returns (bool);
}

/// @notice The escrow that holds a token's vested allocations (an EIP-1167
///         clone per launch). Its beneficiaries are fixed at launch.
interface IBankrVestingEscrow {
    function token() external view returns (address);

    /// The schedules held for a beneficiary.
    function getScheduleIdsOf(address beneficiary) external view returns (uint256[] memory);

    function scheduleOf(uint256 scheduleId)
        external
        view
        returns (address beneficiary, uint256 total, uint256 released, uint64 cliff, uint64 duration, bool push);

    /// What the beneficiary can release now from its pull schedules (a creator's vest is one).
    function computeAvailableVestedAmount(address beneficiary) external view returns (uint256);

    /// Pays the caller `amount` of what has vested to it on its pull schedules.
    /// Only the beneficiary itself can release them.
    function release(uint256 amount) external;
}

/// @notice The fee ledger's bucket ids, as BucketIds.sol in Bankr's sources.
library BankrBuckets {
    /// The creators' bucket: the launch's fee recipients, its launchpad's payees, holders and auto-LP.
    function creatorId(bytes32 poolId) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(poolId, "creator"));
    }

    /// The early-trading surplus above the steady fee, on a launchpad that splits it.
    function decayId(bytes32 poolId) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(poolId, "decay"));
    }
}
