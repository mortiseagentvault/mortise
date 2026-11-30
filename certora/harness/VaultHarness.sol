// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

/// @notice Stands in for every vault's isModuleInstalled in the Certora scene. Its module table starts
/// arbitrary, so a proof covers every set of validators, executors, hooks, Safe modules and guard a vault
/// can have.
contract VaultHarness {
    mapping(uint256 moduleType => mapping(address module => bool)) public moduleInstalled;
    mapping(address module => bool) public safeModule;
    address public guard;

    function isModuleInstalled(uint256 moduleType, address module, bytes calldata context)
        external
        view
        returns (bool)
    {
        // Safe7579 takes a pre-validation hook's type from the context, not from moduleType. The Gate passes
        // the same type in both, and only that case is modelled here.
        if (moduleType == 8 || moduleType == 9) {
            if (context.length != 32 || abi.decode(context, (uint256)) != moduleType) return false;
        }
        return moduleInstalled[moduleType][module];
    }

    function isModuleEnabled(address module) external view returns (bool) {
        return safeModule[module];
    }

    /// @dev Safe v1.4.1's raw storage read; only the guard slot is modelled, every other word reads zero.
    function getStorageAt(uint256 offset, uint256 length) external view returns (bytes memory result) {
        result = new bytes(length * 32);
        if (length == 1 && offset == 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8) {
            result = abi.encode(guard);
        }
    }
}
