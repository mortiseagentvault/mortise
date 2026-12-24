// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IKeystoreVerifier} from "./interfaces/IKeystoreVerifier.sol";
import {PolicyStatement} from "./PolicyStatement.sol";

/// @title PolicyStore
/// @notice The policy store of the draft ERC "Private Policy Keystore" (ethereum/ERCs#2413). A key A is itself a
/// commitment to a policy, KECCAK256(secret, defaultPolicy); the policy in force at A is policyCommitments[A], or A
/// while that is zero. Only the policy in force can replace itself, by a zero-knowledge proof that it approved.
/// @dev No owner and no upgrade. The proof is brought to the verifier beforehand, by anyone: it is longer than one
/// transaction of this chain.
contract PolicyStore {
    /// @notice The only address a proof reads an entry at: the program holds it. A store elsewhere would take updates
    /// that no spend ever sees, so that a replaced policy would stay in force. It cannot depend on this contract's code,
    /// because the code depends, through the verifier, on the program.
    address public constant POLICY_STORE_ADDRESS = 0xDa0bf42bf807cb09Ad50ee9f25aa2FB11cbA4d65;

    // The first storage variable, so that policyCommitments[A] is the slot KECCAK256(A, 0), which proofs read.
    mapping(bytes32 key => bytes32) public policyCommitments;
    /// @notice How many times the key's entry was set. An approval names the count, so it serves once.
    mapping(bytes32 key => uint64) public nonces;

    IKeystoreVerifier public immutable VERIFIER;

    event PolicySet(bytes32 indexed key, uint64 indexed nonce, bytes32 commitment);

    error NotAtItsAddress();
    error NoVerifier();
    error ZeroCommitment();
    error NotApproved(bytes32 statement);

    constructor(address verifier) {
        if (address(this) != POLICY_STORE_ADDRESS) revert NotAtItsAddress();
        if (verifier.code.length == 0) revert NoVerifier();
        VERIFIER = IKeystoreVerifier(verifier);
    }

    /// @notice Puts `newCommitment`, KECCAK256(secret, policy), in force at `key`. Anyone may call it, once the policy
    /// in force approved updateSighash(key, newCommitment) and the proof is verified.
    /// @dev An entry never goes back to zero: the default policy, whose keys may have been retired since, would be in
    /// force again.
    function set(bytes32 key, bytes32 newCommitment) external {
        if (newCommitment == bytes32(0)) revert ZeroCommitment();
        bytes32 statement = updateStatement(key, newCommitment);
        if (!VERIFIER.isVerified(statement)) revert NotApproved(statement);
        uint64 nonce = nonces[key];
        nonces[key] = nonce + 1;
        policyCommitments[key] = newCommitment;
        emit PolicySet(key, nonce, newCommitment);
    }

    /// @notice What the policy in force must approve for this update: KECCAK256(bytes8(chainid), store, key,
    /// nonces[key], newCommitment).
    function updateSighash(bytes32 key, bytes32 newCommitment) public view returns (bytes32) {
        // The draft takes the chain id as bytes8.
        // forge-lint: disable-next-line(unsafe-typecast)
        return keccak256(abi.encodePacked(uint64(block.chainid), address(this), key, nonces[key], newCommitment));
    }

    /// @notice The statement whose proof this update takes.
    function updateStatement(bytes32 key, bytes32 newCommitment) public view returns (bytes32) {
        return PolicyStatement.update(address(this), updateSighash(key, newCommitment), key, policyCommitments[key]);
    }
}
