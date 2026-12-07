// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Asks accounts whether they are a liquidity pool of the kind that
///         names its two tokens (`token0()`, `token1()`), each question with a
///         gas allowance of its own.
///
///         Never deployed, and no part of the module on-chain. The tooling
///         that works out holders' reward epochs runs this code inside an
///         `eth_call` (packages/core/src/epoch.ts, `contractExclusions`), to
///         learn which holders hold the token for others. Asked here, an
///         account's answer is the same on every node, whatever gas the node
///         gives a call; and an account that spends all the gas it is given,
///         or answers with megabytes, takes nothing from the next account's
///         question. Asked one by one from outside, or through a batching
///         contract that has no allowance per call, such an account could
///         silence the others (and a pool would be paid as a holder) or stop
///         every epoch from being built.
contract PoolProbe {
    /// Gas for one question. A pool answers from storage or from its code, in
    /// a few thousand; one behind a proxy and a beacon in under twenty.
    uint256 public constant GAS_EACH = 100_000;

    /// The whole allowance has to be there to give (a call is given at most
    /// 63/64 of what is left, after the 2,600 of a cold account): with less in
    /// hand, a pool could fail to answer, and nobody would know.
    error GasShort();

    /// @return token0 For each account, the first word of what `token0()`
    ///         returned; zero if the call failed, or returned less than a word.
    /// @return token1 The same for `token1()`.
    function ask(address[] calldata accounts) external view returns (bytes32[] memory token0, bytes32[] memory token1) {
        token0 = new bytes32[](accounts.length);
        token1 = new bytes32[](accounts.length);
        for (uint256 i; i < accounts.length; ++i) {
            token0[i] = _word(accounts[i], 0x0dfe1681); // token0()
            token1[i] = _word(accounts[i], 0xd21220a7); // token1()
        }
    }

    function _word(address account, bytes4 selector) private view returns (bytes32 word) {
        require(gasleft() > GAS_EACH + GAS_EACH / 16, GasShort());
        assembly ("memory-safe") {
            mstore(0x00, selector)
            // Only the first word of the answer is copied, however long it is.
            let ok := staticcall(GAS_EACH, account, 0x00, 0x04, 0x00, 0x20)
            if or(iszero(ok), lt(returndatasize(), 0x20)) { mstore(0x00, 0) }
            word := mload(0x00)
        }
    }
}
