// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IValidator,
    MODULE_TYPE_VALIDATOR,
    MODULE_TYPE_FALLBACK,
    VALIDATION_FAILED
} from "erc7579/interfaces/IERC7579Module.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {MortiseRootValidator} from "./MortiseRootValidator.sol";

interface IActiveHook {
    function getActiveHook() external view returns (address);
}

/// @title MortiseSigner
/// @notice Optional module that lets a vault's root sign ERC-1271 messages, wrapped as ERC-7739 says
/// (TypedDataSign or PersonalSign) so a signature is bound to one vault and cannot be replayed on another vault
/// held by the same keys. Installed as a validator for ERC-1271 and as a static fallback for eip712Domain().
/// @dev Never validates a userOp. Keeps no state: Safe7579 only asks it while it is installed. A sub-vault has
/// no root, so it cannot sign. It signs nothing while the vault has a hook installed: Safe7579 lets a signed
/// message remove a hook after one day (emergencyUninstallHook), and a signature is root power the timelock
/// never sees, so signing and the timelock cannot be on together. Safe7579 sends an empty signature to Safe's
/// own approved-hash check, so the ERC-7739 detection call isValidSignature(0x7739...7739, "") does not reach
/// this module.
contract MortiseSigner is IValidator {
    string public constant NAME = "Mortise";
    string public constant VERSION = "1";

    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant PERSONAL_SIGN_TYPEHASH = keccak256("PersonalSign(bytes prefixed)");
    bytes32 private constant NAME_HASH = keccak256(bytes(NAME));
    bytes32 private constant VERSION_HASH = keccak256(bytes(VERSION));
    bytes4 private constant ERC1271_MAGIC = 0x1626ba7e;
    bytes4 private constant ERC1271_INVALID = 0xffffffff;

    MortiseRootValidator public immutable ROOT_VALIDATOR;

    error ZeroAddress();

    constructor(address rootValidator) {
        if (rootValidator == address(0)) revert ZeroAddress();
        ROOT_VALIDATOR = MortiseRootValidator(rootValidator);
    }

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    // forge-lint: disable-next-line(empty-block)
    function onInstall(bytes calldata) external {}

    // forge-lint: disable-next-line(empty-block)
    function onUninstall(bytes calldata) external {}

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_VALIDATOR || moduleTypeId == MODULE_TYPE_FALLBACK;
    }

    /// @notice True when the account has a root that can sign.
    function isInitialized(address account) external view returns (bool) {
        return ROOT_VALIDATOR.isInitialized(account);
    }

    /*//////////////////////////////////////////////////////////////
                              SIGNATURES
    //////////////////////////////////////////////////////////////*/

    function validateUserOp(PackedUserOperation calldata, bytes32) external pure returns (uint256) {
        return VALIDATION_FAILED;
    }

    /// @dev msg.sender is the vault: Safe7579 calls validators from the account.
    function isValidSignatureWithSender(address, bytes32 hash, bytes calldata signature)
        external
        view
        returns (bytes4)
    {
        if (IActiveHook(msg.sender).getActiveHook() != address(0)) return ERC1271_INVALID;
        (bool ok, bytes32 digest, bytes calldata rootSignature) = _digest(msg.sender, hash, signature);
        if (!ok) return ERC1271_INVALID;
        return ROOT_VALIDATOR.isRootSignature(msg.sender, digest, rootSignature) ? ERC1271_MAGIC : ERC1271_INVALID;
    }

    /// @notice ERC-5267 domain of the calling vault, served through Safe7579's static fallback.
    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        )
    {
        return (hex"0f", NAME, VERSION, block.chainid, msg.sender, bytes32(0), new uint256[](0));
    }

    /// @notice The digest the vault's root signs for `hash` and `signature`, as isValidSignatureWithSender
    /// computes it. ok is false when the signature carries a TypedDataSign envelope with an invalid name.
    function digestOf(address vault, bytes32 hash, bytes calldata signature)
        external
        view
        returns (bool ok, bytes32 digest)
    {
        (ok, digest,) = _digest(vault, hash, signature);
    }

    /*//////////////////////////////////////////////////////////////
                               ERC-7739
    //////////////////////////////////////////////////////////////*/

    /// @dev TypedDataSign when the signature ends with APP_DOMAIN_SEPARATOR, contents, contentsDescription and
    /// its uint16 length, and keccak256(0x1901, APP_DOMAIN_SEPARATOR, contents) equals `hash`; PersonalSign
    /// over the whole signature otherwise.
    function _digest(address vault, bytes32 hash, bytes calldata signature)
        private
        view
        returns (bool ok, bytes32 digest, bytes calldata rootSignature)
    {
        uint256 total = signature.length;
        if (total >= 66) {
            uint256 c = uint16(bytes2(signature[total - 2:]));
            uint256 appended = c + 66;
            if (c != 0 && total >= appended) {
                uint256 o = total - appended;
                bytes32 appDomain = bytes32(signature[o:o + 32]);
                bytes32 contents = bytes32(signature[o + 32:o + 64]);
                if (keccak256(abi.encodePacked(hex"1901", appDomain, contents)) == hash) {
                    (ok, digest) = _typedDataSignDigest(vault, appDomain, contents, signature[o + 64:o + 64 + c]);
                    return (ok, digest, signature[:o]);
                }
            }
        }
        bytes32 domainSeparator = keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, vault));
        bytes32 personal = keccak256(abi.encode(PERSONAL_SIGN_TYPEHASH, hash));
        ok = true;
        digest = keccak256(abi.encodePacked(hex"1901", domainSeparator, personal));
        rootSignature = signature;
    }

    function _typedDataSignDigest(address vault, bytes32 appDomain, bytes32 contents, bytes calldata description)
        private
        view
        returns (bool ok, bytes32 digest)
    {
        bytes32 typehash;
        (ok, typehash) = _typedDataSignTypehash(description);
        bytes32 structHash =
            keccak256(abi.encode(typehash, contents, NAME_HASH, VERSION_HASH, block.chainid, vault, bytes32(0)));
        digest = keccak256(abi.encodePacked(hex"1901", appDomain, structHash));
    }

    /// @dev Implicit mode: the description is contentsType, which ends with ")" and starts with contentsName.
    /// Explicit mode: the description is contentsType followed by contentsName. The name must be non-empty,
    /// must not start with a-z or "(", and must not hold ",", " ", "(", ")" or a zero byte.
    function _typedDataSignTypehash(bytes calldata description) private pure returns (bool ok, bytes32 typehash) {
        uint256 c = description.length;
        bytes calldata contentsType;
        bytes calldata contentsName;
        if (description[c - 1] == ")") {
            contentsType = description;
            uint256 end = 0;
            while (end < c && description[end] != "(") {
                ++end;
            }
            contentsName = description[:end];
        } else {
            uint256 k = c;
            while (k != 0 && description[k - 1] != ")") {
                --k;
            }
            contentsType = description[:k];
            contentsName = description[k:];
        }
        ok = _isValidName(contentsName);
        // ERC-7739 defines the type string as this concatenation; the signer hashes the same string.
        typehash = keccak256(
            bytes.concat(
                "TypedDataSign(",
                contentsName,
                " contents,string name,string version,uint256 chainId,address verifyingContract,bytes32 salt)",
                contentsType
            )
        );
    }

    function _isValidName(bytes calldata name) private pure returns (bool) {
        if (name.length == 0) return false;
        bytes1 first = name[0];
        if ((first >= "a" && first <= "z") || first == "(") return false;
        for (uint256 i; i < name.length; ++i) {
            bytes1 b = name[i];
            if (b == "," || b == " " || b == "(" || b == ")" || b == 0x00) return false;
        }
        return true;
    }
}
