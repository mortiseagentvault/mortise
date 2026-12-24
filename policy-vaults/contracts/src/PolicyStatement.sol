// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title PolicyStatement
/// @notice The public parameters of the policy keystore's program (draft ERC "Private Policy Keystore"), hashed as
/// its verifier keeps them. A value the draft calls NULL is a zero flag and zeros, another is the flag one and itself.
library PolicyStatement {
    bytes8 private constant NULL = 0;
    /// @dev The program reads words lowest byte first.
    bytes8 private constant SOME = 0x0100000000000000;

    /// @notice An account's operation: the proof reads the key's entry under `root`, and names neither.
    function spend(address account, bytes32 sighash, bytes32 root, bytes32 senderPolicyHash)
        internal
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encodePacked(sender(account), sighash, root, SOME, senderPolicyHash, NULL, bytes32(0), NULL, bytes32(0))
        );
    }

    /// @notice An account's operation through the escape hatch: the key is given in the clear, with what the store
    /// holds for it now.
    function spendInTheClear(
        address account,
        bytes32 sighash,
        bytes32 root,
        bytes32 senderPolicyHash,
        bytes32 policyKey,
        bytes32 policyHash
    ) internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(sender(account), sighash, root, SOME, senderPolicyHash, SOME, policyKey, SOME, policyHash)
        );
    }

    /// @notice An update of the key's entry in `store`, which alone passes a NULL sender_policy_hash.
    function update(address store, bytes32 sighash, bytes32 policyKey, bytes32 policyHash)
        internal
        view
        returns (bytes32)
    {
        return keccak256(
            abi.encodePacked(sender(store), sighash, bytes32(0), NULL, bytes32(0), SOME, policyKey, SOME, policyHash)
        );
    }

    /// @notice The draft's sender_commitment.
    function sender(address account) internal view returns (bytes32) {
        // The draft takes the chain id as bytes8.
        // forge-lint: disable-next-line(unsafe-typecast)
        return keccak256(abi.encodePacked(uint64(block.chainid), account));
    }
}
