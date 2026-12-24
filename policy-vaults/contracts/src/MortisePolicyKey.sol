// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IValidator, MODULE_TYPE_VALIDATOR, VALIDATION_FAILED} from "erc7579/interfaces/IERC7579Module.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IKeystoreVerifier} from "./interfaces/IKeystoreVerifier.sol";
import {SAFE7579} from "./interfaces/ISafe.sol";
import {PolicyStatement} from "./PolicyStatement.sol";
import {PolicyStore} from "./PolicyStore.sol";
import {RecentRoot} from "./RecentRoot.sol";

/// @title MortisePolicyKey
/// @notice The key of a vault held by a policy in the policy store (draft ERC "Private Policy Keystore",
/// ethereum/ERCs#2413). The vault keeps one hash, sender_policy_hash = KECCAK256(salt, A), which names neither the
/// policy, nor where it is stored, nor the owner's other vaults. An operation runs once a zero-knowledge proof shows
/// that the policy in force at A approved it, and the policy changes at A alone, for every vault at once.
/// @dev The proof is brought to the verifier beforehand, by anyone. The operation's signature is then
/// abi.encode(bytes header, bytes32 policyKey): the header of the block whose state root the proof reads, and zero, or
/// the key itself to use the draft's escape hatch.
contract MortisePolicyKey is IValidator {
    /// @notice The draft's 64 slots, in seconds: how old the state root of a spend may be.
    uint256 public constant MAX_ROOT_AGE = 64 * 12;

    bytes4 private constant ERC1271_INVALID = 0xffffffff;
    bytes1 private constant CALLTYPE_SINGLE = 0x00;
    bytes1 private constant CALLTYPE_BATCH = 0x01;

    IKeystoreVerifier public immutable VERIFIER;
    PolicyStore public immutable STORE;

    /// @notice Each account's sender_policy_hash, set once.
    mapping(address account => bytes32) public policyHashOf;

    event PolicyKeySet(address indexed account, bytes32 senderPolicyHash);

    error ZeroAddress();
    error InvalidPolicyHash();
    error KeyIsForLife();

    /// @param store The policy store. Its verifier is this module's too.
    constructor(address store) {
        if (store == address(0)) revert ZeroAddress();
        STORE = PolicyStore(store);
        VERIFIER = PolicyStore(store).VERIFIER();
    }

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    /// @param data abi.encode(bytes32 senderPolicyHash).
    function onInstall(bytes calldata data) external {
        if (policyHashOf[msg.sender] != bytes32(0)) revert AlreadyInitialized(msg.sender);
        bytes32 senderPolicyHash = data.length == 32 ? abi.decode(data, (bytes32)) : bytes32(0);
        if (senderPolicyHash == bytes32(0)) revert InvalidPolicyHash();
        policyHashOf[msg.sender] = senderPolicyHash;
        emit PolicyKeySet(msg.sender, senderPolicyHash);
    }

    /// @dev An account's sender_policy_hash is fixed for its life, as the draft says.
    function onUninstall(bytes calldata) external pure {
        revert KeyIsForLife();
    }

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_VALIDATOR;
    }

    function isInitialized(address account) external view returns (bool) {
        return policyHashOf[account] != bytes32(0);
    }

    /*//////////////////////////////////////////////////////////////
                              VALIDATION
    //////////////////////////////////////////////////////////////*/

    /// @dev The operation's hash binds the vault, the chain, the nonce, the calls and the fees, so an approval serves one
    /// operation once. The EntryPoint holds it to the root's age. Validation reads the history contract, the verifier and,
    /// through the escape hatch, the store: a bundler that keeps every rule of ERC-7562 refuses such reads, so an
    /// operation goes to one that does not, or straight to the EntryPoint.
    function validateUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash) external view returns (uint256) {
        bytes32 senderPolicyHash = policyHashOf[msg.sender];
        if (senderPolicyHash == bytes32(0) || !_isSpend(msg.sender, userOp.callData)) return VALIDATION_FAILED;
        (bytes calldata header, bytes32 policyKey) = _decode(userOp.signature);
        (bool ok, bytes32 root, uint256 timestamp) = RecentRoot.read(header);
        if (!ok) return VALIDATION_FAILED;
        if (!VERIFIER.isVerified(statementOf(msg.sender, userOpHash, root, policyKey))) return VALIDATION_FAILED;
        // validUntil. A block's timestamp fits 48 bits, as the EntryPoint's own fields assume.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(uint48(timestamp + MAX_ROOT_AGE)) << 160;
    }

    /// @notice The statement whose proof lets `account` run the userOp of this hash.
    /// @param policyKey Zero, or the policy's key in the clear for the escape hatch. The store's entry is then read now,
    /// not under `root`.
    function statementOf(address account, bytes32 userOpHash, bytes32 root, bytes32 policyKey)
        public
        view
        returns (bytes32)
    {
        bytes32 senderPolicyHash = policyHashOf[account];
        if (policyKey == bytes32(0)) return PolicyStatement.spend(account, userOpHash, root, senderPolicyHash);
        return PolicyStatement.spendInTheClear(
            account, userOpHash, root, senderPolicyHash, policyKey, STORE.policyCommitments(policyKey)
        );
    }

    /// @dev The vault signs no messages: a signature would outlive the policy that approved it.
    function isValidSignatureWithSender(address, bytes32, bytes calldata) external pure returns (bytes4) {
        return ERC1271_INVALID;
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev A policy that was replaced can still spend until the last root before the change is too old. The draft lets it
    /// rebind nothing, so an approval changes nothing of the vault itself: no module, no call to the vault, to Safe7579 or
    /// to this module, and no delegatecall. What it spends is not judged: an allowance it gives outlives it.
    function _isSpend(address account, bytes calldata callData) private view returns (bool) {
        if (callData.length < 4 || bytes4(callData[:4]) != IERC7579Account.execute.selector) return false;
        bytes1 callType = callData[4];
        // execute(bytes32 mode, bytes executionCalldata)
        bytes calldata calls = _bytesAt(callData[4:], 1);
        if (callType == CALLTYPE_SINGLE) {
            (address target,,) = ExecutionLib.decodeSingle(calls);
            return _isOutside(account, target);
        }
        if (callType != CALLTYPE_BATCH) return false;
        Execution[] calldata batch = ExecutionLib.decodeBatch(calls);
        for (uint256 i; i < batch.length; ++i) {
            if (!_isOutside(account, batch[i].target)) return false;
        }
        return true;
    }

    function _isOutside(address account, address target) private view returns (bool) {
        return target != account && target != SAFE7579 && target != address(this);
    }

    function _decode(bytes calldata signature) private pure returns (bytes calldata header, bytes32 policyKey) {
        return (_bytesAt(signature, 0), bytes32(signature[32:64]));
    }

    /// @dev The bytes whose offset is the `i`th word of ABI-encoded arguments. Out of bounds reverts.
    function _bytesAt(bytes calldata arguments, uint256 i) private pure returns (bytes calldata) {
        uint256 start = uint256(bytes32(arguments[32 * i:32 * i + 32]));
        uint256 length = uint256(bytes32(arguments[start:start + 32]));
        return arguments[start + 32:start + 32 + length];
    }
}
