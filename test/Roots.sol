// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";

/// @notice Install data for the root validator.
library Roots {
    function ecdsa(address signer) internal pure returns (bytes memory) {
        MortiseRootValidator.Member[] memory members = new MortiseRootValidator.Member[](1);
        members[0] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Ecdsa, signer, bytes32(0), bytes32(0));
        return abi.encode(members, uint256(1));
    }

    function passkey(bytes32 x, bytes32 y) internal pure returns (bytes memory) {
        MortiseRootValidator.Member[] memory members = new MortiseRootValidator.Member[](1);
        members[0] = MortiseRootValidator.Member(MortiseRootValidator.KeyType.Passkey, address(0), x, y);
        return abi.encode(members, uint256(1));
    }

    function single(MortiseRootValidator.KeyType keyType, address signer, bytes32 x, bytes32 y)
        internal
        pure
        returns (bytes memory)
    {
        MortiseRootValidator.Member[] memory members = new MortiseRootValidator.Member[](1);
        members[0] = MortiseRootValidator.Member(keyType, signer, x, y);
        return abi.encode(members, uint256(1));
    }
}
