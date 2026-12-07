// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice A stateless post-quantum signature verifier, such as SlhDsaVerifier. It must read no storage, so a
/// validator can call it while validating a userOp.
interface IPqVerifier {
    function verify(bytes calldata publicKey, bytes calldata context, bytes calldata message, bytes calldata signature)
        external
        view
        returns (bool);
}
