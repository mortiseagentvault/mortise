// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

// Canonical contracts every Mortise vault is built on.
// Safe v1.4.1: safe-global/safe-deployments, code hashes checked on Robinhood Chain (4663).
// Safe7579 v2.0.0: CREATE2 address of the official artifact through the Safe singleton factory,
// with the salt from the release's Deploy.toml.
address constant SAFE_L2_SINGLETON = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
address constant SAFE_PROXY_FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
address constant SAFE7579 = 0x7579d6Dd6F1e9F57729a59049174ed6Fd7fC0003;
// keccak256("guard_manager.guard.address"): Safe v1.4.1 keeps its guard here and has no getter for it.
bytes32 constant SAFE_GUARD_SLOT = 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8;

/// @notice Same ABI as Safe7579's ModuleInit.
struct ModuleInit {
    address module;
    bytes initData;
    uint256 moduleType;
}

/// @notice Same ABI as Safe7579's RegistryInit.
struct RegistryInit {
    address registry;
    address[] attesters;
    uint8 threshold;
}

interface ISafe {
    function setup(
        address[] memory owners,
        uint256 threshold,
        address to,
        bytes memory data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;

    function enableModule(address module) external;

    function isModuleEnabled(address module) external view returns (bool);

    function getStorageAt(uint256 offset, uint256 length) external view returns (bytes memory);
}

interface ISafeProxyFactory {
    function proxyCreationCode() external pure returns (bytes memory);

    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address proxy);
}

interface ISafe7579Init {
    function initializeAccount(ModuleInit[] memory modules, RegistryInit memory registryInit) external;
}
