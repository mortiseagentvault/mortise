// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice A stand-in for the verifier's `isVerified`: tests mark there what a proof would, in its first slot.
contract VerifierRecord {
    mapping(bytes32 statement => bool) public isVerified;
}
