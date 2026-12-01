// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SAFE7579, SAFE_L2_SINGLETON, SAFE_PROXY_FACTORY, ISafe, ISafeProxyFactory} from "./interfaces/ISafe.sol";
import {MortiseSetup} from "./MortiseSetup.sol";

/// @title MortiseFactory
/// @notice Creates Mortise vaults: a Safe v1.4.1 proxy running Safe7579 v2.0.0 with the root
/// validator and the Gate installed.
/// @dev The vault address commits to the whole setup, so anyone may pay to create it.
contract MortiseFactory {
    /// @notice Only owner of every vault's Safe layer. It has no code and nobody holds its key, so
    /// Safe's own signature check never passes and the root validator is the only way in.
    address public constant SEALED_OWNER = address(uint160(uint256(keccak256("Mortise sealed Safe owner"))));

    address public immutable SETUP;

    event VaultCreated(address indexed vault, uint256 salt);

    error ZeroAddress();
    error UnexpectedVault(address created, address predicted);

    constructor(address setupContract) {
        if (setupContract == address(0)) revert ZeroAddress();
        SETUP = setupContract;
    }

    /// @notice Creates the vault for this root (see MortiseSetup.setup) and salt, or returns it if it already exists.
    function createVault(bytes calldata rootKey, uint256 salt) external returns (address vault) {
        vault = predictVault(rootKey, salt);
        if (vault.code.length != 0) return vault;
        emit VaultCreated(vault, salt);
        address created =
            ISafeProxyFactory(SAFE_PROXY_FACTORY).createProxyWithNonce(SAFE_L2_SINGLETON, _initializer(rootKey), salt);
        if (created != vault) revert UnexpectedVault(created, vault);
    }

    function predictVault(bytes calldata rootKey, uint256 salt) public view returns (address) {
        bytes32 create2Salt = keccak256(abi.encodePacked(keccak256(_initializer(rootKey)), salt));
        bytes32 codeHash = keccak256(
            abi.encodePacked(
                ISafeProxyFactory(SAFE_PROXY_FACTORY).proxyCreationCode(), uint256(uint160(SAFE_L2_SINGLETON))
            )
        );
        return
            address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), SAFE_PROXY_FACTORY, create2Salt, codeHash))))
            );
    }

    function _initializer(bytes calldata rootKey) private view returns (bytes memory) {
        address[] memory owners = new address[](1);
        owners[0] = SEALED_OWNER;
        bytes memory setupData = abi.encodeCall(MortiseSetup.setup, (rootKey));
        return abi.encodeCall(ISafe.setup, (owners, 1, SETUP, setupData, SAFE7579, address(0), 0, payable(address(0))));
    }
}
