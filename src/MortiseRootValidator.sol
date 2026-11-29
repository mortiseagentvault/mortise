// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {
    IValidator,
    MODULE_TYPE_VALIDATOR,
    VALIDATION_SUCCESS,
    VALIDATION_FAILED
} from "erc7579/interfaces/IERC7579Module.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {WebAuthn} from "solady/utils/WebAuthn.sol";

/// @title MortiseRootValidator
/// @notice Holds the single root key of each Mortise vault: an ECDSA signer or a WebAuthn passkey.
/// @dev The vault never signs ERC-1271 messages through this module.
contract MortiseRootValidator is IValidator {
    enum KeyType {
        None,
        Ecdsa,
        Passkey
    }

    struct RootKey {
        KeyType keyType;
        address signer;
        bytes32 x;
        bytes32 y;
    }

    // P-256 curve: y^2 = x^3 - 3x + b over the prime field P.
    uint256 private constant P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF;
    uint256 private constant B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B;

    bytes4 private constant ERC1271_INVALID = 0xffffffff;

    mapping(address account => RootKey) private _keys;

    event RootKeySet(address indexed account, KeyType keyType, address signer, bytes32 x, bytes32 y);
    event RootKeyCleared(address indexed account);

    error InvalidKey();

    function onInstall(bytes calldata data) external {
        if (_keys[msg.sender].keyType != KeyType.None) revert AlreadyInitialized(msg.sender);
        _setKey(msg.sender, data);
    }

    function onUninstall(bytes calldata) external {
        delete _keys[msg.sender];
        emit RootKeyCleared(msg.sender);
    }

    /// @notice Replaces the root key. Only the vault itself can call this, so only the current root.
    function setRootKey(bytes calldata data) external {
        if (_keys[msg.sender].keyType == KeyType.None) revert NotInitialized(msg.sender);
        _setKey(msg.sender, data);
    }

    function validateUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash) external view returns (uint256) {
        return
            _isRootSignature(_keys[msg.sender], userOpHash, userOp.signature) ? VALIDATION_SUCCESS : VALIDATION_FAILED;
    }

    function isValidSignatureWithSender(address, bytes32, bytes calldata) external pure returns (bytes4) {
        return ERC1271_INVALID;
    }

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_VALIDATOR;
    }

    function isInitialized(address account) external view returns (bool) {
        return _keys[account].keyType != KeyType.None;
    }

    function rootKey(address account) external view returns (RootKey memory) {
        return _keys[account];
    }

    function _setKey(address account, bytes calldata data) private {
        (KeyType keyType, address signer, bytes32 x, bytes32 y) = abi.decode(data, (KeyType, address, bytes32, bytes32));
        if (keyType == KeyType.Ecdsa) {
            if (signer == address(0) || x != 0 || y != 0) revert InvalidKey();
        } else if (keyType == KeyType.Passkey) {
            if (signer != address(0) || !_isOnCurve(uint256(x), uint256(y))) revert InvalidKey();
        } else {
            revert InvalidKey();
        }
        _keys[account] = RootKey(keyType, signer, x, y);
        emit RootKeySet(account, keyType, signer, x, y);
    }

    function _isRootSignature(RootKey storage key, bytes32 hash, bytes calldata signature) private view returns (bool) {
        if (key.keyType == KeyType.Ecdsa) {
            address recovered = ECDSA.tryRecoverCalldata(ECDSA.toEthSignedMessageHash(hash), signature);
            return recovered != address(0) && recovered == key.signer;
        }
        if (key.keyType == KeyType.Passkey) {
            return WebAuthn.verify(abi.encodePacked(hash), true, WebAuthn.tryDecodeAuth(signature), key.x, key.y);
        }
        return false;
    }

    function _isOnCurve(uint256 x, uint256 y) private pure returns (bool) {
        if (x == 0 || y == 0 || x >= P || y >= P) return false;
        uint256 lhs = mulmod(y, y, P);
        uint256 rhs = addmod(addmod(mulmod(mulmod(x, x, P), x, P), P - mulmod(3, x, P), P), B, P);
        return lhs == rhs;
    }
}
