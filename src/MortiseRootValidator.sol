// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IValidator,
    MODULE_TYPE_VALIDATOR,
    VALIDATION_SUCCESS,
    VALIDATION_FAILED
} from "erc7579/interfaces/IERC7579Module.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {WebAuthn} from "solady/utils/WebAuthn.sol";

/// @notice Safe7579's view of the account's global hook.
interface IActiveHook {
    function getActiveHook() external view returns (address);
}

/// @title MortiseRootValidator
/// @notice Holds the root of each Mortise vault: one to ten keys (ECDSA signers or WebAuthn passkeys) and
/// how many of them must sign. Guardians the root names can replace the root after a delay the root can cancel.
/// @dev The vault never signs ERC-1271 messages through this module; MortiseSigner does, if installed.
contract MortiseRootValidator is IValidator {
    uint256 public constant MAX_MEMBERS = 10;
    uint256 public constant MAX_GUARDIANS = 10;
    uint256 public constant MIN_RECOVERY_DELAY = 7 days;
    uint256 public constant MAX_RECOVERY_DELAY = 90 days;

    enum KeyType {
        None,
        Ecdsa,
        Passkey
    }

    struct Member {
        KeyType keyType;
        address signer;
        bytes32 x;
        bytes32 y;
    }

    // Fixed size on purpose: every slot read during userOp validation is keccak(account, slot) + n with n <= 32,
    // inside the 0..128 that ERC-7562 lets a bundler accept. A dynamic array would live at a second hash.
    struct Root {
        uint256 threshold;
        uint256 count;
        Member[MAX_MEMBERS] members;
        // When set, a userOp must name a paymaster, so the vault's own ETH never pays its gas.
        bool paymasterOnly;
    }

    struct MemberSignature {
        uint256 index;
        bytes signature;
    }

    struct Guardians {
        uint256 threshold;
        uint256 count;
        uint256 delay;
        address[MAX_GUARDIANS] list;
    }

    struct Recovery {
        // Bit i is set once guardian i approved.
        uint256 approvals;
        uint256 readyAt;
    }

    // P-256 curve: y^2 = x^3 - 3x + b over the prime field P.
    uint256 private constant P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF;
    uint256 private constant B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B;

    bytes4 private constant ERC1271_INVALID = 0xffffffff;

    mapping(address account => Root) private _roots;
    mapping(address account => Guardians) private _guardians;
    // Never reset, so approvals given before a root change, a guardian change, a cancel or a reinstall stay void.
    mapping(address account => uint256) public recoveryNonce;
    mapping(address account => mapping(uint256 nonce => mapping(bytes32 rootHash => Recovery))) private _recoveries;

    event RootSet(address indexed account, Member[] members, uint256 threshold);
    event RootCleared(address indexed account);
    event GuardiansSet(address indexed account, address[] guardians, uint256 threshold, uint256 delay);
    event RecoveryApproved(
        address indexed account, address indexed guardian, bytes32 indexed rootHash, uint256 approvals
    );
    event RecoveryReady(address indexed account, bytes32 indexed rootHash, uint256 readyAt, bytes newRoot);
    event RecoveryExecuted(address indexed account, bytes32 indexed rootHash);
    event RecoveryCancelled(address indexed account, uint256 nonce);
    event PaymasterOnlySet(address indexed account, bool required);

    error InvalidKey();
    error InvalidRoot();
    error InvalidGuardians();
    error NotGuardian(address caller);
    error RecoveryNotReady(bytes32 rootHash);
    error HookInstalled();

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    /// @param data abi.encode(Member[] members, uint256 threshold).
    function onInstall(bytes calldata data) external {
        if (_roots[msg.sender].count != 0) revert AlreadyInitialized(msg.sender);
        _setRoot(msg.sender, data);
    }

    function onUninstall(bytes calldata) external {
        delete _roots[msg.sender];
        delete _guardians[msg.sender];
        recoveryNonce[msg.sender] += 1;
        emit RootCleared(msg.sender);
    }

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_VALIDATOR;
    }

    function isInitialized(address account) external view returns (bool) {
        return _roots[account].count != 0;
    }

    /*//////////////////////////////////////////////////////////////
                              VALIDATION
    //////////////////////////////////////////////////////////////*/

    /// @dev Only Safe7579's execute, installModule and uninstallModule can be called; other account functions
    /// reachable from the EntryPoint (validateUserOp, the initializers) are refused. A one-key root takes that
    /// key's signature as is. A larger root takes abi.encode(MemberSignature[]) with strictly increasing
    /// indices, at least `threshold` of them, all valid; a signature that does not decode reverts (AA23).
    function validateUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash) external view returns (uint256) {
        Root storage r = _roots[msg.sender];
        if (!_isRootCall(userOp.callData)) return VALIDATION_FAILED;
        if (r.paymasterOnly && !_namesPaymaster(userOp.paymasterAndData)) return VALIDATION_FAILED;
        return _isRootSignature(r, userOpHash, userOp.signature, true) ? VALIDATION_SUCCESS : VALIDATION_FAILED;
    }

    function isValidSignatureWithSender(address, bytes32, bytes calldata) external pure returns (bytes4) {
        return ERC1271_INVALID;
    }

    /*//////////////////////////////////////////////////////////////
                    ROOT AND GUARDIANS (CALLED BY THE VAULT)
    //////////////////////////////////////////////////////////////*/

    /// @notice Replaces the root. Only the vault itself can call this, so only the current root.
    /// Any pending recovery is cancelled.
    function setRootKey(bytes calldata data) external {
        if (_roots[msg.sender].count == 0) revert NotInitialized(msg.sender);
        _setRoot(msg.sender, data);
        _cancelRecovery(msg.sender);
    }

    /// @notice Names who may replace the root, how many must agree and how long the change waits.
    /// An empty list with threshold 0 and delay 0 removes recovery. Any pending recovery is cancelled.
    function setGuardians(address[] calldata guardians, uint256 threshold, uint256 delay) external {
        if (_roots[msg.sender].count == 0) revert NotInitialized(msg.sender);
        uint256 count = guardians.length;
        if (count == 0) {
            if (threshold != 0 || delay != 0) revert InvalidGuardians();
        } else if (
            count > MAX_GUARDIANS || threshold == 0 || threshold > count || delay < MIN_RECOVERY_DELAY
                || delay > MAX_RECOVERY_DELAY
        ) {
            revert InvalidGuardians();
        }
        Guardians storage g = _guardians[msg.sender];
        for (uint256 i; i < MAX_GUARDIANS; ++i) {
            if (i < count) {
                address guardian = guardians[i];
                if (guardian == address(0) || guardian == msg.sender) revert InvalidGuardians();
                for (uint256 j; j < i; ++j) {
                    if (guardians[j] == guardian) revert InvalidGuardians();
                }
                g.list[i] = guardian;
            } else {
                delete g.list[i];
            }
        }
        g.count = count;
        g.threshold = threshold;
        g.delay = delay;
        emit GuardiansSet(msg.sender, guardians, threshold, delay);
        _cancelRecovery(msg.sender);
    }

    /// @notice Voids every pending recovery of the calling vault.
    function cancelRecovery() external {
        _cancelRecovery(msg.sender);
    }

    /// @notice With `required`, every userOp of the vault must name a paymaster. Without it, whoever holds the
    /// root can spend the vault's ETH as gas fees, which a timelock cannot stop: the EntryPoint takes the fee
    /// before the hook runs. So the requirement cannot be dropped while the vault has a hook installed.
    function setPaymasterOnly(bool required) external {
        if (_roots[msg.sender].count == 0) revert NotInitialized(msg.sender);
        if (!required && IActiveHook(msg.sender).getActiveHook() != address(0)) revert HookInstalled();
        _roots[msg.sender].paymasterOnly = required;
        emit PaymasterOnlySet(msg.sender, required);
    }

    /*//////////////////////////////////////////////////////////////
                         RECOVERY (GUARDIANS)
    //////////////////////////////////////////////////////////////*/

    /// @notice A guardian approves replacing the account's root with `newRoot`. Once `threshold` guardians
    /// approve the same bytes, the delay starts.
    function approveRecovery(address account, bytes calldata newRoot) external {
        Guardians storage g = _guardians[account];
        uint256 index = _guardianIndex(g, msg.sender);
        _decodeRoot(newRoot);
        bytes32 rootHash = keccak256(newRoot);
        Recovery storage r = _recoveries[account][recoveryNonce[account]][rootHash];
        r.approvals |= 1 << index;
        uint256 approvals = _popcount(r.approvals);
        emit RecoveryApproved(account, msg.sender, rootHash, approvals);
        if (r.readyAt == 0 && approvals >= g.threshold) {
            // The delay is measured in days; seconds of sequencer drift do not matter.
            // forge-lint: disable-next-line(block-timestamp)
            r.readyAt = block.timestamp + g.delay;
            emit RecoveryReady(account, rootHash, r.readyAt, newRoot);
        }
    }

    /// @notice Anyone may apply a recovery once its delay has passed.
    function executeRecovery(address account, bytes calldata newRoot) external {
        if (_roots[account].count == 0) revert NotInitialized(account);
        bytes32 rootHash = keccak256(newRoot);
        uint256 readyAt = _recoveries[account][recoveryNonce[account]][rootHash].readyAt;
        // forge-lint: disable-next-line(block-timestamp)
        if (readyAt == 0 || block.timestamp < readyAt) revert RecoveryNotReady(rootHash);
        _setRoot(account, newRoot);
        recoveryNonce[account] += 1;
        emit RecoveryExecuted(account, rootHash);
    }

    /*//////////////////////////////////////////////////////////////
                                VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice True when the account's root signed `hash` itself (ECDSA without the EIP-191 prefix, as for an
    /// EIP-712 digest), in the same format as for userOps. Used by MortiseSigner.
    function isRootSignature(address account, bytes32 hash, bytes calldata signature) external view returns (bool) {
        return _isRootSignature(_roots[account], hash, signature, false);
    }

    function isPaymasterOnly(address account) external view returns (bool) {
        return _roots[account].paymasterOnly;
    }

    function rootOf(address account) external view returns (Member[] memory members, uint256 threshold) {
        Root storage r = _roots[account];
        members = new Member[](r.count);
        for (uint256 i; i < members.length; ++i) {
            members[i] = r.members[i];
        }
        threshold = r.threshold;
    }

    function guardiansOf(address account)
        external
        view
        returns (address[] memory guardians, uint256 threshold, uint256 delay)
    {
        Guardians storage g = _guardians[account];
        guardians = new address[](g.count);
        for (uint256 i; i < guardians.length; ++i) {
            guardians[i] = g.list[i];
        }
        threshold = g.threshold;
        delay = g.delay;
    }

    /// @notice State of a recovery to `rootHash` under the account's current nonce.
    function recoveryOf(address account, bytes32 rootHash) external view returns (Recovery memory) {
        return _recoveries[account][recoveryNonce[account]][rootHash];
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _setRoot(address account, bytes calldata data) private {
        (Member[] memory members, uint256 threshold) = _decodeRoot(data);
        Root storage r = _roots[account];
        for (uint256 i; i < MAX_MEMBERS; ++i) {
            if (i < members.length) r.members[i] = members[i];
            else delete r.members[i];
        }
        r.count = members.length;
        r.threshold = threshold;
        emit RootSet(account, members, threshold);
    }

    function _decodeRoot(bytes calldata data) private pure returns (Member[] memory members, uint256 threshold) {
        (members, threshold) = abi.decode(data, (Member[], uint256));
        uint256 count = members.length;
        if (count == 0 || count > MAX_MEMBERS || threshold == 0 || threshold > count) revert InvalidRoot();
        for (uint256 i; i < count; ++i) {
            Member memory m = members[i];
            if (m.keyType == KeyType.Ecdsa) {
                if (m.signer == address(0) || m.x != 0 || m.y != 0) revert InvalidKey();
            } else if (m.keyType == KeyType.Passkey) {
                if (m.signer != address(0) || !_isOnCurve(uint256(m.x), uint256(m.y))) revert InvalidKey();
            } else {
                revert InvalidKey();
            }
            for (uint256 j; j < i; ++j) {
                Member memory o = members[j];
                if (o.keyType == m.keyType && o.signer == m.signer && o.x == m.x && o.y == m.y) revert InvalidRoot();
            }
        }
    }

    /// @dev EntryPoint v0.7 reads the paymaster from the first 20 bytes and treats address(0) as no paymaster,
    /// in which case the account pays; so a paymaster must be named and not be zero.
    function _namesPaymaster(bytes calldata paymasterAndData) private pure returns (bool) {
        return paymasterAndData.length >= 20 && bytes20(paymasterAndData[:20]) != bytes20(0);
    }

    function _isRootCall(bytes calldata callData) private pure returns (bool) {
        if (callData.length < 4) return false;
        bytes4 sel = bytes4(callData[:4]);
        return sel == IERC7579Account.execute.selector || sel == IERC7579Account.installModule.selector
            || sel == IERC7579Account.uninstallModule.selector;
    }

    function _cancelRecovery(address account) private {
        uint256 nonce = recoveryNonce[account];
        recoveryNonce[account] = nonce + 1;
        emit RecoveryCancelled(account, nonce);
    }

    function _guardianIndex(Guardians storage g, address guardian) private view returns (uint256) {
        for (uint256 i; i < g.count; ++i) {
            if (g.list[i] == guardian) return i;
        }
        revert NotGuardian(guardian);
    }

    /// @param prefixed Whether ECDSA members sign the EIP-191 hash of `hash` (userOps) or `hash` itself.
    function _isRootSignature(Root storage r, bytes32 hash, bytes calldata signature, bool prefixed)
        private
        view
        returns (bool)
    {
        uint256 count = r.count;
        if (count == 0) return false;
        // A one-key root always has threshold 1.
        if (count == 1) return _isMemberSignature(r.members[0], hash, signature, prefixed);
        MemberSignature[] memory sigs = abi.decode(signature, (MemberSignature[]));
        if (sigs.length < r.threshold) return false;
        uint256 next = 0;
        for (uint256 i; i < sigs.length; ++i) {
            uint256 index = sigs[i].index;
            if (index < next || index >= count) return false;
            if (!_isMemberSignature(r.members[index], hash, sigs[i].signature, prefixed)) return false;
            next = index + 1;
        }
        return true;
    }

    function _isMemberSignature(Member storage m, bytes32 hash, bytes memory signature, bool prefixed)
        private
        view
        returns (bool)
    {
        if (m.keyType == KeyType.Ecdsa) {
            address recovered = ECDSA.tryRecover(prefixed ? ECDSA.toEthSignedMessageHash(hash) : hash, signature);
            return recovered != address(0) && recovered == m.signer;
        }
        if (m.keyType == KeyType.Passkey) {
            return WebAuthn.verify(abi.encodePacked(hash), true, WebAuthn.tryDecodeAuth(signature), m.x, m.y);
        }
        return false;
    }

    function _popcount(uint256 bits) private pure returns (uint256 n) {
        for (; bits != 0; bits &= bits - 1) {
            ++n;
        }
    }

    function _isOnCurve(uint256 x, uint256 y) private pure returns (bool) {
        if (x == 0 || y == 0 || x >= P || y >= P) return false;
        uint256 lhs = mulmod(y, y, P);
        uint256 rhs = addmod(addmod(mulmod(mulmod(x, x, P), x, P), P - mulmod(3, x, P), P), B, P);
        return lhs == rhs;
    }
}
