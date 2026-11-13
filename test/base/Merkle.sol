// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice A small Merkle tree for tests, hashed the way IndexHolderRewards and
///         OpenZeppelin's MerkleProof expect: double-hashed leaves, sorted pairs.
library Merkle {
    function leaf(address account, address token, uint256 amount) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, token, amount))));
    }

    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        bytes32[] memory layer = leaves;
        while (layer.length > 1) {
            layer = _parents(layer);
        }
        return layer[0];
    }

    function proof(bytes32[] memory leaves, uint256 index) internal pure returns (bytes32[] memory path) {
        bytes32[] memory layer = leaves;
        bytes32[] memory buffer = new bytes32[](32);
        uint256 n;
        while (layer.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < layer.length) buffer[n++] = layer[sibling];
            layer = _parents(layer);
            index /= 2;
        }
        path = new bytes32[](n);
        for (uint256 i = 0; i < n; i++) {
            path[i] = buffer[i];
        }
    }

    function _parents(bytes32[] memory layer) private pure returns (bytes32[] memory parents) {
        parents = new bytes32[]((layer.length + 1) / 2);
        for (uint256 i = 0; i < layer.length; i += 2) {
            // An unpaired node moves up unchanged.
            parents[i / 2] = i + 1 < layer.length ? _pair(layer[i], layer[i + 1]) : layer[i];
        }
    }

    function _pair(bytes32 a, bytes32 b) private pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }
}
