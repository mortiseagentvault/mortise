// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IModule,
    IValidator,
    MODULE_TYPE_VALIDATOR,
    MODULE_TYPE_EXECUTOR,
    MODULE_TYPE_FALLBACK,
    MODULE_TYPE_HOOK,
    VALIDATION_SUCCESS,
    VALIDATION_FAILED
} from "erc7579/interfaces/IERC7579Module.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {WebAuthn} from "solady/utils/WebAuthn.sol";
import {LmsVerifier} from "./LmsVerifier.sol";
import {SAFE7579} from "./interfaces/ISafe.sol";
import {MortiseSigner} from "./MortiseSigner.sol";
import {MortiseTimelock} from "./MortiseTimelock.sol";

/// @notice Safe7579's view of the account's global hook.
interface IActiveHook {
    function getActiveHook() external view returns (address);
}

/// @title MortiseQuantumLock
/// @notice The root of a quantum-locked Mortise vault. Every root operation needs two signatures: the vault's
/// existing keys (one to ten ECDSA signers or WebAuthn passkeys, with a threshold) and a hash-based HSS signature
/// (RFC 8554, NIST SP 800-208). A quantum computer that breaks the first still cannot forge the second.
/// Guardians the root names can replace the root after a delay the root can cancel.
/// @dev The HSS key has two levels of LMS_SHA256_M32_H10 with LMOTS_SHA256_N32_W4: 2^20 signatures. Each signature
/// carries the leaf index of both levels, and a userOp is accepted only when that index is above every index the
/// vault accepted before, so a one-time key never signs twice on chain. The last RESERVED indices only rotate the
/// key. ERC-1271 messages need no signature here: MortiseSigner asks isRootSignature, which answers for digests
/// the root approved on chain, so no one-time key is spent where its use could not be recorded.
/// The lock deploys the signer and the timelock that work with it, so it knows its own module set: the Gate, the
/// sub-vault manager as a parent only, that signer and that timelock. A root operation that calls the vault's own Safe
/// or Safe7579 functions other than installing those modules or removing any module, installs any other module, or
/// calls any module's onInstall or onUninstall directly, runs but marks the vault tainted for good, since such an
/// operation can leave a way in that no getter shows. The exception is a direct onUninstall of the sub-vault manager
/// or the timelock right before installing it (see _isCleanup). Removing the lock marks the vault too, and a removal
/// that skips onUninstall leaves the vault without the lock, which the check refuses all the same.
contract MortiseQuantumLock is IValidator {
    uint256 public constant MAX_MEMBERS = 10;
    uint256 public constant MAX_GUARDIANS = 10;
    uint256 public constant MIN_RECOVERY_DELAY = 7 days;
    uint256 public constant MAX_RECOVERY_DELAY = 90 days;

    uint256 public constant HSS_LEVELS = 2;
    uint256 public constant LMS_TYPE = 6; // LMS_SHA256_M32_H10
    uint256 public constant OTS_TYPE = 3; // LMOTS_SHA256_N32_W4
    uint256 public constant CAPACITY = 1 << 20;
    uint256 public constant RESERVED = 1024;
    /// @notice Bytes of one HSS signature: Nspk, the top LMS signature, the bottom public key, the bottom signature.
    uint256 public constant HSS_SIGNATURE_BYTES = 5076;
    uint256 private constant BOTTOM_KEY_AT = 2512;
    // u32str(HSS_LEVELS) || u32str(LMS_TYPE) || u32str(OTS_TYPE).
    bytes12 private constant HSS_KEY_PREFIX = 0x000000020000000600000003;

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

    // Fixed size on purpose: every slot read or written during userOp validation is keccak(account, slot) + n
    // with n <= 36, inside the 0..128 that ERC-7562 lets a bundler accept.
    struct Root {
        uint256 threshold;
        uint256 count;
        Member[MAX_MEMBERS] members;
        // When set, a userOp must name a paymaster, so the vault's own ETH never pays its gas.
        bool paymasterOnly;
        bytes16 quantumId;
        bytes32 quantumRoot;
        uint256 nextIndex;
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
    bytes1 private constant CALLTYPE_SINGLE = 0x00;
    bytes1 private constant CALLTYPE_BATCH = 0x01;
    bytes1 private constant EXECTYPE_DEFAULT = 0x00;
    // MortiseTimelock.schedule(bytes): with the timelock as hook, a rotation is scheduled before it runs.
    // casting to bytes4 is safe because a selector is the first four bytes of the hash by definition
    // forge-lint: disable-next-line(unsafe-typecast)
    bytes4 private constant SCHEDULE_SELECTOR = bytes4(keccak256("schedule(bytes)"));

    mapping(address account => Root) private _roots;
    mapping(address account => Guardians) private _guardians;
    // Never reset, so approvals given before a root change, a guardian change, a cancel or a reinstall stay void.
    mapping(address account => uint256) public recoveryNonce;
    mapping(address account => mapping(uint256 nonce => mapping(bytes32 rootHash => Recovery))) private _recoveries;
    // Every HSS key a vault ever held. A key is never installed twice, so its indices never start over.
    mapping(address account => mapping(bytes32 keyHash => bool)) private _usedKeys;
    // Raised on uninstall, on recovery and on every key change, which voids every digest approved before.
    mapping(address account => uint256) public approvalEpoch;
    mapping(address account => mapping(uint256 epoch => mapping(bytes32 digest => bool))) private _approved;
    // Set for good by a root operation outside the lock's module set, or by removing the lock (see the notes above).
    mapping(address account => bool) private _tainted;
    // One more than the recovery nonce under which a guardian last approved, so zero means never.
    mapping(address account => uint256) private _approvedNonce;

    address public immutable GATE;
    address public immutable SUB_VAULTS;
    address public immutable SIGNER;
    address public immutable TIMELOCK;

    event RootSet(address indexed account, Member[] members, uint256 threshold, bytes16 quantumId, bytes32 quantumRoot);
    event RootCleared(address indexed account);
    event GuardiansSet(address indexed account, address[] guardians, uint256 threshold, uint256 delay);
    event RecoveryApproved(
        address indexed account, address indexed guardian, bytes32 indexed rootHash, uint256 approvals
    );
    event RecoveryReady(address indexed account, bytes32 indexed rootHash, uint256 readyAt, bytes newRoot);
    event RecoveryExecuted(address indexed account, bytes32 indexed rootHash);
    event RecoveryCancelled(address indexed account, uint256 nonce);
    event PaymasterOnlySet(address indexed account, bool required);
    event DigestApproved(address indexed account, bytes32 indexed digest, bool approved);

    error InvalidKey();
    error InvalidRoot();
    error KeyUsedBefore(bytes32 keyHash);
    error InvalidGuardians();
    error NotGuardian(address caller);
    error RecoveryNotReady(bytes32 rootHash);
    error HookInstalled();
    error ZeroAddress();
    error NotInstalled(address account);

    constructor(address gate, address subVaults) {
        if (gate == address(0) || subVaults == address(0)) revert ZeroAddress();
        GATE = gate;
        SUB_VAULTS = subVaults;
        address signer = address(new MortiseSigner(address(this)));
        SIGNER = signer;
        TIMELOCK = address(new MortiseTimelock(gate, address(this), subVaults, signer));
    }

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    /// @param data abi.encode(Member[] members, uint256 threshold, bytes16 quantumId, bytes32 quantumRoot).
    /// Installed on a vault that already has a hook, such as the timelock, the lock starts in paymaster-only mode,
    /// which setPaymasterOnly keeps while a hook is installed.
    /// Only an account that reports the lock as an installed validator can set a root, so a genuine vault that does
    /// not list it, such as a sub-vault, cannot get one.
    function onInstall(bytes calldata data) external {
        if (_roots[msg.sender].count != 0) revert AlreadyInitialized(msg.sender);
        if (!IERC7579Account(msg.sender).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(this), "")) {
            revert NotInstalled(msg.sender);
        }
        _setRoot(msg.sender, data);
        if (_hookOf(msg.sender) != address(0)) {
            _roots[msg.sender].paymasterOnly = true;
            emit PaymasterOnlySet(msg.sender, true);
        }
    }

    function onUninstall(bytes calldata) external {
        _tainted[msg.sender] = true;
        delete _roots[msg.sender];
        delete _guardians[msg.sender];
        recoveryNonce[msg.sender] += 1;
        approvalEpoch[msg.sender] += 1;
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

    /// @dev Only Safe7579's execute, installModule and uninstallModule can be called, and execute only with plain
    /// calls: no DELEGATECALL, no call back into the vault's own execute and no call to Safe7579 itself, which
    /// would accept a sender the vault appends. An operation outside the lock's module set taints the vault (see
    /// the contract notes). The signature is the HSS
    /// signature on abi.encodePacked(userOpHash), HSS_SIGNATURE_BYTES long, followed by the keys' signature: a
    /// one-key root's signature as is, a larger root's abi.encode(MemberSignature[]) with strictly increasing
    /// indices, at least `threshold` of them, all valid. A signature that does not decode reverts (AA23).
    function validateUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash) external returns (uint256) {
        Root storage r = _roots[msg.sender];
        (bool allowed, bool taints) = _review(msg.sender, userOp.callData);
        if (r.count == 0 || !allowed) return VALIDATION_FAILED;
        if (r.paymasterOnly && !_namesPaymaster(userOp.paymasterAndData)) return VALIDATION_FAILED;
        bytes calldata signature = userOp.signature;
        if (signature.length <= HSS_SIGNATURE_BYTES) return VALIDATION_FAILED;
        if (!_isKeysSignature(r, userOpHash, signature[HSS_SIGNATURE_BYTES:], true)) return VALIDATION_FAILED;
        (bool ok, uint256 index) = _verifyHss(r, abi.encodePacked(userOpHash), signature[:HSS_SIGNATURE_BYTES]);
        if (!ok || index < r.nextIndex) return VALIDATION_FAILED;
        if (index >= CAPACITY - RESERVED && !_isRotation(msg.sender, userOp.callData, true)) return VALIDATION_FAILED;
        r.nextIndex = index + 1;
        if (taints && !_tainted[msg.sender]) _tainted[msg.sender] = true;
        return VALIDATION_SUCCESS;
    }

    function isValidSignatureWithSender(address, bytes32, bytes calldata) external pure returns (bytes4) {
        return ERC1271_INVALID;
    }

    /// @notice True when the root approved `hash` on chain for `account` (see approveDigest). The signature is
    /// not read: a quantum-locked root answers ERC-1271 only for what it approved in a recorded root operation.
    /// Used by MortiseSigner.
    function isRootSignature(address account, bytes32 hash, bytes calldata) external view returns (bool) {
        return _roots[account].count != 0 && _approved[account][approvalEpoch[account]][hash];
    }

    /*//////////////////////////////////////////////////////////////
                    ROOT AND GUARDIANS (CALLED BY THE VAULT)
    //////////////////////////////////////////////////////////////*/

    /// @notice Replaces the root: keys, threshold and HSS key. Only the vault itself can call this, so only the
    /// current root. The new HSS key must be one the vault never held. Any pending recovery is cancelled and
    /// every approved digest is voided.
    function setRootKey(bytes calldata data) external {
        if (_roots[msg.sender].count == 0) revert NotInitialized(msg.sender);
        _setRoot(msg.sender, data);
        _cancelRecovery(msg.sender);
        approvalEpoch[msg.sender] += 1;
    }

    /// @notice Replaces only the HSS key, with one the vault never held. Its indices start from zero. Every
    /// approved digest is voided.
    function setQuantumKey(bytes16 quantumId, bytes32 quantumRoot) external {
        Root storage r = _roots[msg.sender];
        if (r.count == 0) revert NotInitialized(msg.sender);
        _setQuantumKey(msg.sender, r, quantumId, quantumRoot);
        approvalEpoch[msg.sender] += 1;
        emit RootSet(msg.sender, _members(r), r.threshold, quantumId, quantumRoot);
    }

    /// @notice Approves or withdraws `digest` for ERC-1271 through MortiseSigner, which computes the digest the
    /// vault's root would sign (MortiseSigner.digestOf).
    function approveDigest(bytes32 digest, bool approved) external {
        if (_roots[msg.sender].count == 0) revert NotInitialized(msg.sender);
        _approved[msg.sender][approvalEpoch[msg.sender]][digest] = approved;
        emit DigestApproved(msg.sender, digest, approved);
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
        if (!required && _hookOf(msg.sender) != address(0)) revert HookInstalled();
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
        _approvedNonce[account] = recoveryNonce[account] + 1;
        uint256 approvals = _popcount(r.approvals);
        emit RecoveryApproved(account, msg.sender, rootHash, approvals);
        if (r.readyAt == 0 && approvals >= g.threshold) {
            // The delay is measured in days; seconds of sequencer drift do not matter.
            // forge-lint: disable-next-line(block-timestamp)
            r.readyAt = block.timestamp + g.delay;
            emit RecoveryReady(account, rootHash, r.readyAt, newRoot);
        }
    }

    /// @notice Anyone may apply a recovery once its delay has passed. It also voids every approved digest.
    function executeRecovery(address account, bytes calldata newRoot) external {
        if (_roots[account].count == 0) revert NotInitialized(account);
        bytes32 rootHash = keccak256(newRoot);
        uint256 readyAt = _recoveries[account][recoveryNonce[account]][rootHash].readyAt;
        // forge-lint: disable-next-line(block-timestamp)
        if (readyAt == 0 || block.timestamp < readyAt) revert RecoveryNotReady(rootHash);
        _setRoot(account, newRoot);
        recoveryNonce[account] += 1;
        approvalEpoch[account] += 1;
        emit RecoveryExecuted(account, rootHash);
    }

    /*//////////////////////////////////////////////////////////////
                                VIEWS
    //////////////////////////////////////////////////////////////*/

    function isPaymasterOnly(address account) external view returns (bool) {
        return _roots[account].paymasterOnly;
    }

    function rootOf(address account) external view returns (Member[] memory members, uint256 threshold) {
        Root storage r = _roots[account];
        return (_members(r), r.threshold);
    }

    /// @notice The account's HSS key and the lowest leaf index its next userOp may use. Indices from
    /// CAPACITY - RESERVED on only rotate the key.
    function quantumKeyOf(address account)
        external
        view
        returns (bytes16 quantumId, bytes32 quantumRoot, uint256 nextIndex)
    {
        Root storage r = _roots[account];
        return (r.quantumId, r.quantumRoot, r.nextIndex);
    }

    /// @notice The HSS public key as RFC 8554 encodes it (u32 levels, then the top LMS public key).
    function hssPublicKey(address account) external view returns (bytes memory) {
        Root storage r = _roots[account];
        return abi.encodePacked(HSS_KEY_PREFIX, r.quantumId, r.quantumRoot);
    }

    /// @notice True once a root operation of `account` went outside the lock's module set, or the lock was removed.
    function isTainted(address account) external view returns (bool) {
        return _tainted[account];
    }

    /// @notice True while a guardian approval stands under the account's current recovery nonce: until the
    /// recovery runs, or the vault cancels it, sets its guardians or its root keys again, or removes the lock through
    /// its onUninstall.
    function hasPendingRecovery(address account) external view returns (bool) {
        return _approvedNonce[account] == recoveryNonce[account] + 1;
    }

    function isKeyUsed(address account, bytes16 quantumId, bytes32 quantumRoot) external view returns (bool) {
        return _usedKeys[account][_keyHash(quantumId, quantumRoot)];
    }

    function isDigestApproved(address account, bytes32 digest) external view returns (bool) {
        return _approved[account][approvalEpoch[account]][digest];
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
        (Member[] memory members, uint256 threshold, bytes16 quantumId, bytes32 quantumRoot) = _decodeRoot(data);
        Root storage r = _roots[account];
        for (uint256 i; i < MAX_MEMBERS; ++i) {
            if (i < members.length) r.members[i] = members[i];
            else delete r.members[i];
        }
        r.count = members.length;
        r.threshold = threshold;
        _setQuantumKey(account, r, quantumId, quantumRoot);
        emit RootSet(account, members, threshold, quantumId, quantumRoot);
    }

    function _setQuantumKey(address account, Root storage r, bytes16 quantumId, bytes32 quantumRoot) private {
        if (quantumId == bytes16(0) || quantumRoot == bytes32(0)) revert InvalidKey();
        bytes32 keyHash = _keyHash(quantumId, quantumRoot);
        if (_usedKeys[account][keyHash]) revert KeyUsedBefore(keyHash);
        _usedKeys[account][keyHash] = true;
        r.quantumId = quantumId;
        r.quantumRoot = quantumRoot;
        r.nextIndex = 0;
    }

    function _decodeRoot(bytes calldata data)
        private
        pure
        returns (Member[] memory members, uint256 threshold, bytes16 quantumId, bytes32 quantumRoot)
    {
        (members, threshold, quantumId, quantumRoot) = abi.decode(data, (Member[], uint256, bytes16, bytes32));
        uint256 count = members.length;
        if (count == 0 || count > MAX_MEMBERS || threshold == 0 || threshold > count) revert InvalidRoot();
        if (quantumId == bytes16(0) || quantumRoot == bytes32(0)) revert InvalidKey();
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

    function _members(Root storage r) private view returns (Member[] memory members) {
        members = new Member[](r.count);
        for (uint256 i; i < members.length; ++i) {
            members[i] = r.members[i];
        }
    }

    function _keyHash(bytes16 quantumId, bytes32 quantumRoot) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(quantumId, quantumRoot));
    }

    /// @dev Both levels must use the vault's parameters: the top level is the stored key, the bottom level's types
    /// are read from the signed public key the top level signs.
    function _verifyHss(Root storage r, bytes memory message, bytes calldata hss)
        private
        view
        returns (bool ok, uint256 index)
    {
        if (
            uint32(bytes4(hss[BOTTOM_KEY_AT:BOTTOM_KEY_AT + 4])) != LMS_TYPE
                || uint32(bytes4(hss[BOTTOM_KEY_AT + 4:BOTTOM_KEY_AT + 8])) != OTS_TYPE
        ) return (ok, index);
        LmsVerifier.Key memory key = LmsVerifier.Key(LMS_TYPE, OTS_TYPE, r.quantumId, r.quantumRoot);
        return LmsVerifier.verifyHss(HSS_LEVELS, key, message, hss);
    }

    /// @dev EntryPoint v0.7 reads the paymaster from the first 20 bytes and treats address(0) as no paymaster,
    /// in which case the account pays; so a paymaster must be named and not be zero.
    function _namesPaymaster(bytes calldata paymasterAndData) private pure returns (bool) {
        return paymasterAndData.length >= 20 && bytes20(paymasterAndData[:20]) != bytes20(0);
    }

    /// @dev Whether a root userOp may run, and whether it leaves the lock's module set.
    function _review(address account, bytes calldata callData) private view returns (bool allowed, bool taints) {
        if (callData.length < 4) return (allowed, taints);
        bytes4 sel = bytes4(callData[:4]);
        allowed = sel == IERC7579Account.installModule.selector || sel == IERC7579Account.uninstallModule.selector;
        if (allowed) return (allowed, !_isKnownModuleChange(callData));
        if (sel != IERC7579Account.execute.selector) return (allowed, taints);
        (bytes32 mode, bytes calldata args) = _bytesArg(callData, 36);
        if (mode[0] == CALLTYPE_SINGLE) {
            (address target,, bytes calldata data) = ExecutionLib.decodeSingle(args);
            return _reviewCall(account, target, data);
        }
        allowed = mode[0] == CALLTYPE_BATCH;
        if (!allowed) return (allowed, taints);
        Execution[] calldata calls = ExecutionLib.decodeBatch(args);
        bool reverting = mode[1] == EXECTYPE_DEFAULT;
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bool t) = _reviewCall(account, calls[i].target, calls[i].callData);
            if (!ok) return (ok, ok);
            if (t && reverting && i + 1 < calls.length && _isCleanup(account, calls[i], calls[i + 1])) t = false;
            taints = taints || t;
        }
    }

    /// @dev The sub-vault module's or the timelock's onUninstall called directly, then that module installed as
    /// part of the set, in a batch that reverts as a whole. Safe7579 refuses to install a module that is installed,
    /// so the pair runs only when it was not: it clears what an agent left by calling the module's onInstall as
    /// the vault, which would otherwise keep the module from ever being installed.
    function _isCleanup(address account, Execution calldata direct, Execution calldata next)
        private
        view
        returns (bool)
    {
        address module = direct.target;
        bytes calldata call = direct.callData;
        if (module != SUB_VAULTS && module != TIMELOCK) return false;
        if (call.length < 4 || bytes4(call[:4]) != IModule.onUninstall.selector) return false;
        bytes calldata install = next.callData;
        if (next.target != account || install.length < 68) return false;
        if (bytes4(install[:4]) != IERC7579Account.installModule.selector) return false;
        (, address installed) = abi.decode(install[4:68], (uint256, address));
        return installed == module && _isKnownModuleChange(install);
    }

    /// @dev Calls to Safe7579 itself and back into the vault's execute are refused. Any other call into the vault
    /// reaches its Safe or Safe7579 functions and taints it, unless it installs or removes a module of the set. A
    /// module's onInstall or onUninstall called directly taints it too: only Safe7579 should run them, and a direct
    /// call can rewrite what an installed module lets others do, such as the parent the sub-vault manager obeys.
    function _reviewCall(address account, address target, bytes calldata data)
        private
        view
        returns (bool allowed, bool taints)
    {
        allowed = target != SAFE7579;
        if (!allowed) return (allowed, taints);
        bytes4 sel = data.length >= 4 ? bytes4(data[:4]) : bytes4(0);
        if (target != account) {
            return (allowed, sel == IModule.onInstall.selector || sel == IModule.onUninstall.selector);
        }
        allowed = sel != IERC7579Account.execute.selector;
        bool moduleChange =
            sel == IERC7579Account.installModule.selector || sel == IERC7579Account.uninstallModule.selector;
        taints = allowed && (!moduleChange || !_isKnownModuleChange(data));
    }

    /// @dev Removing a module is always known: removing the lock taints the vault in onUninstall. Installing is
    /// known only for the lock's module set: the sub-vault manager only as a parent, since a sub-vault's parent
    /// can make it call the lock, and the signer as fallback only for the ERC-5267 domain.
    function _isKnownModuleChange(bytes calldata data) private view returns (bool) {
        if (bytes4(data[:4]) == IERC7579Account.uninstallModule.selector) return true;
        (uint256 moduleType, address module) = abi.decode(data[4:68], (uint256, address));
        if (moduleType == MODULE_TYPE_EXECUTOR) {
            if (module == GATE) return true;
            if (module != SUB_VAULTS) return false;
            // MortiseSubVaults reads empty init data as a parent and abi.encode(parent) as a sub-vault.
            (, bytes calldata parentData) = _bytesArg(data, 68);
            return parentData.length == 0;
        }
        if (moduleType == MODULE_TYPE_VALIDATOR) return module == SIGNER;
        if (moduleType == MODULE_TYPE_HOOK) return module == TIMELOCK;
        if (moduleType != MODULE_TYPE_FALLBACK || module != SIGNER) return false;
        // Safe7579 reads a fallback's init data as abi.encode(bytes4 selector, CallType, bytes).
        (, bytes calldata initData) = _bytesArg(data, 68);
        return initData.length >= 32 && bytes4(initData[:4]) == MortiseSigner.eip712Domain.selector;
    }

    /// @dev A single plain execute with no value that calls setQuantumKey or setRootKey on this module, or, when
    /// `scheduled` is allowed, that schedules such a call on the vault's active hook.
    function _isRotation(address account, bytes calldata callData, bool scheduled) private view returns (bool) {
        (bool single, address target, bytes calldata data) = _plainSingle(callData);
        if (!single) return false;
        bytes4 sel = bytes4(data[:4]);
        if (target == address(this)) return sel == this.setQuantumKey.selector || sel == this.setRootKey.selector;
        return scheduled && sel == SCHEDULE_SELECTOR && _isScheduledRotation(account, target, data);
    }

    function _isScheduledRotation(address account, address target, bytes calldata data) private view returns (bool) {
        address hook = _hookOf(account);
        if (hook == address(0) || target != hook || data.length < 68) return false;
        (, bytes calldata inner) = _bytesArg(data, 4);
        return _isRotation(account, inner, false);
    }

    /// @dev The one call of a single, default-mode execute with no value, if callData is one.
    function _plainSingle(bytes calldata callData) private pure returns (bool ok, address target, bytes calldata data) {
        data = callData[0:0];
        if (callData.length < 100 || bytes4(callData[:4]) != IERC7579Account.execute.selector) {
            return (ok, target, data);
        }
        (bytes32 mode, bytes calldata args) = _bytesArg(callData, 36);
        if (mode[0] != CALLTYPE_SINGLE || mode[1] != EXECTYPE_DEFAULT) return (ok, target, data);
        uint256 value;
        (target, value, data) = ExecutionLib.decodeSingle(args);
        ok = value == 0 && data.length >= 4;
    }

    /// @dev Reads the bytes argument whose offset word sits at `at`, as Solidity's calldata decoder does: the same
    /// offset and length give the same bytes, and anything out of bounds reverts. Also returns the word at 4.
    function _bytesArg(bytes calldata data, uint256 at) private pure returns (bytes32 first, bytes calldata arg) {
        first = bytes32(data[4:36]);
        uint256 start = 4 + uint256(bytes32(data[at:at + 32]));
        uint256 length = uint256(bytes32(data[start:start + 32]));
        arg = data[start + 32:start + 32 + length];
    }

    function _hookOf(address account) private view returns (address) {
        return IActiveHook(account).getActiveHook();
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
    function _isKeysSignature(Root storage r, bytes32 hash, bytes calldata signature, bool prefixed)
        private
        view
        returns (bool)
    {
        uint256 count = r.count;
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
