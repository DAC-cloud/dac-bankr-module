// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {PoolKey, IUniversalRouter} from "./IBankr.sol";

/// @notice Builds the Universal Router call that trades a Bankr index against
///         its quote token. Bankr's hook takes over the swap, so the only route
///         is a single exact-input v4 swap on the index's own pool.
library BankrTrade {
    // Universal Router command and v4 action ids.
    bytes1 internal constant CMD_V4_SWAP = 0x10;
    bytes1 internal constant ACT_SWAP_EXACT_IN_SINGLE = 0x06;
    bytes1 internal constant ACT_SETTLE = 0x0b;
    bytes1 internal constant ACT_TAKE_ALL = 0x0f;

    struct ExactInputSingle {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        bytes hookData;
    }

    /// @dev The caller must have approved `tokenIn` to Permit2 and Permit2 to the router.
    function swapExactIn(
        IUniversalRouter router,
        PoolKey memory key,
        address tokenIn,
        uint128 amountIn,
        uint128 minAmountOut,
        uint256 deadline
    ) internal {
        bool zeroForOne = tokenIn == key.currency0;
        address tokenOut = zeroForOne ? key.currency1 : key.currency0;

        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(tokenIn, uint256(amountIn), true);
        params[1] = abi.encode(
            ExactInputSingle({
                poolKey: key,
                zeroForOne: zeroForOne,
                amountIn: amountIn,
                amountOutMinimum: minAmountOut,
                hookData: bytes("")
            })
        );
        params[2] = abi.encode(tokenOut, uint256(minAmountOut));

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(abi.encodePacked(ACT_SETTLE, ACT_SWAP_EXACT_IN_SINGLE, ACT_TAKE_ALL), params);

        router.execute(abi.encodePacked(CMD_V4_SWAP), inputs, deadline);
    }
}
