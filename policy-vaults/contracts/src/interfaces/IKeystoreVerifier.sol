// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice The keystore proof's verifier. It takes a proof in several calls of anyone's, and keeps that its statement is
/// verified once every part of it is.
interface IKeystoreVerifier {
    /// @notice Whether the statement of this hash (see PolicyStatement) was proven. Once true, it is never false again.
    function isVerified(bytes32 statement) external view returns (bool);
}
