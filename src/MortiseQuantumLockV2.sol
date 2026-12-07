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
import {IPqVerifier} from "./interfaces/IPqVerifier.sol";
import {SAFE7579} from "./interfaces/ISafe.sol";
import {MortiseSigner} from "./MortiseSigner.sol";
import {MortiseTimelock} from "./MortiseTimelock.sol";

/// @notice Safe7579's view of the account's global hook.
interface IActiveHookV2 {
    function getActiveHook() external view returns (address);
}

/// @title MortiseQuantumLockV2
/// @notice The root of a quantum-locked Mortise vault, with a post-quantum scheme that can change in place. Every
/// root operation needs the vault's keys (one to ten ECDSA signers or WebAuthn passkeys, with a threshold) and every
/// post-quantum key the vault holds: an HSS key (RFC 8554, NIST SP 800-208), a key of a stateless scheme checked by
/// a verifier contract (such as SLH-DSA, FIPS 205), or both.
/// A vault changes its post-quantum keys in two steps: a root operation proposes the new set with a signature from
/// each new key (proof that its holder agreed), then anyone applies it once KEY_CHANGE_DELAY has passed and before
/// KEY_CHANGE_WINDOW more has. The root or any guardian can cancel it meanwhile. An HSS key may also be rotated at
/// once for another HSS key, as the first lock allows, while no change is pending. A key is never installed twice on
/// the same vault.
/// @dev The lock accepts any verifier contract: whether a verifier is one to trust is for MortiseQuantumCheckV2 to
/// say. HSS keys are two levels of LMS_SHA256_M32_H10 with LMOTS_SHA256_N32_W4, and a userOp is accepted only above
/// every leaf index the vault used before; the last RESERVED indices only change keys.
/// The lock deploys the signer and the timelock that work with it, so it knows its own module set, and it marks a
/// vault tainted for good on the same root operations as the first lock (see MortiseQuantumLock).
contract MortiseQuantumLockV2 is IValidator {
    uint256 public constant MAX_MEMBERS = 10;
    uint256 public constant MAX_GUARDIANS = 10;
    uint256 public constant MIN_RECOVERY_DELAY = 7 days;
    uint256 public constant MAX_RECOVERY_DELAY = 90 days;
    uint256 public constant KEY_CHANGE_DELAY = 3 days;
    /// @notice How long a proposal can be applied once ready; after that it can only be cancelled.
    uint256 public constant KEY_CHANGE_WINDOW = 14 days;

    uint256 public constant HSS_LEVELS = 2;
    uint256 public constant LMS_TYPE = 6; // LMS_SHA256_M32_H10
    uint256 public constant OTS_TYPE = 3; // LMOTS_SHA256_N32_W4
    uint256 public constant CAPACITY = 1 << 20;
    uint256 public constant RESERVED = 1024;
    /// @notice Leaves in each bottom LMS tree; a new key proves possession with one of its first tree.
    uint256 public constant FIRST_TREE_LEAVES = 1024;
    uint256 public constant HSS_SIGNATURE_BYTES = 5076;
    uint256 private constant BOTTOM_KEY_AT = 2512;
    bytes12 private constant HSS_KEY_PREFIX = 0x000000020000000600000003;

    /// @notice FIPS 205 context of every stateless signature on a userOp hash.
    bytes public constant OP_CONTEXT = "mortise/lock/v2/op";
    /// @notice FIPS 205 context of a new key's proof of possession.
    bytes public constant POSSESSION_CONTEXT = "mortise/lock/v2/possession";
    bytes32 public constant POSSESSION_TAG = keccak256("mortise/lock/v2/possession");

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

    /// @notice The post-quantum keys of a vault. An unused part is zero, and at least one part is set.
    /// keyHash is keccak256 of the stateless public key, which every signature carries.
    struct PqKeys {
        bytes16 lmsId;
        bytes32 lmsRoot;
        address verifier;
        bytes32 keyHash;
    }

    // Fixed size on purpose: every slot read or written during userOp validation is keccak(account, slot) + n with a
    // small n, inside what ERC-7562 lets a bundler accept.
    struct Root {
        uint256 threshold;
        uint256 count;
        Member[MAX_MEMBERS] members;
        bool paymasterOnly;
        PqKeys pq;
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
        uint256 approvals;
        uint256 readyAt;
    }

    struct PendingKeys {
        PqKeys pq;
        // Where the HSS key's indices start: one past the index its proof of possession used.
        uint256 nextIndex;
        uint256 readyAt;
    }

    uint256 private constant P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF;
    uint256 private constant B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B;

    bytes4 private constant ERC1271_INVALID = 0xffffffff;
    bytes1 private constant CALLTYPE_SINGLE = 0x00;
    bytes1 private constant CALLTYPE_BATCH = 0x01;
    bytes1 private constant EXECTYPE_DEFAULT = 0x00;
    // casting to bytes4 is safe because a selector is the first four bytes of the hash by definition
    // forge-lint: disable-next-line(unsafe-typecast)
    bytes4 private constant SCHEDULE_SELECTOR = bytes4(keccak256("schedule(bytes)"));

    mapping(address account => Root) private _roots;
    mapping(address account => Guardians) private _guardians;
    mapping(address account => uint256) public recoveryNonce;
    mapping(address account => mapping(uint256 nonce => mapping(bytes32 rootHash => Recovery))) private _recoveries;
    // Every post-quantum key a vault ever held, by _lmsKeyHash or _statelessKeyHash.
    mapping(address account => mapping(bytes32 keyHash => bool)) private _usedKeys;
    mapping(address account => uint256) public approvalEpoch;
    mapping(address account => mapping(uint256 epoch => mapping(bytes32 digest => bool))) private _approved;
    mapping(address account => bool) private _tainted;
    mapping(address account => uint256) private _approvedNonce;
    mapping(address account => PendingKeys) private _pending;
    // Raised whenever a proposal ends, so a proof of possession signs one proposal only.
    mapping(address account => uint256) public keyChangeNonce;

    address public immutable GATE;
    address public immutable SUB_VAULTS;
    address public immutable SIGNER;
    address public immutable TIMELOCK;

    event RootSet(address indexed account, Member[] members, uint256 threshold, PqKeys pq);
    event RootCleared(address indexed account);
    event KeysProposed(address indexed account, PqKeys pq, uint256 nextIndex, uint256 readyAt);
    event KeysChanged(address indexed account, PqKeys pq);
    event KeyChangeCancelled(address indexed account, address indexed by);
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
    error NoHssKey();
    error SameKeys();
    error InvalidPossession();
    error NoKeyChange(address account);
    error KeyChangeNotReady(uint256 readyAt);
    error KeyChangeExpired(uint256 expiredAt);
    error KeyChangePending();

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

    /// @param data abi.encode(Member[] members, uint256 threshold, PqKeys pq).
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
        delete _pending[msg.sender];
        keyChangeNonce[msg.sender] += 1;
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

    /// @dev The signature is abi.encode(bytes keys, bytes hss, bytes publicKey, bytes pqSignature): the keys'
    /// signature as in the first lock, the HSS signature on abi.encodePacked(userOpHash) when the vault holds an HSS
    /// key, and the stateless public key and its signature on the same bytes with OP_CONTEXT when it holds a stateless
    /// key. A part the vault does not use must be empty. A signature that does not decode reverts (AA23).
    function validateUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash) external returns (uint256) {
        Root storage r = _roots[msg.sender];
        (bool allowed, bool taints) = _review(msg.sender, userOp.callData);
        if (r.count == 0 || !allowed) return VALIDATION_FAILED;
        if (r.paymasterOnly && !_namesPaymaster(userOp.paymasterAndData)) return VALIDATION_FAILED;
        bytes calldata signature = userOp.signature;
        if (!_isKeysSignature(r, userOpHash, _part(signature, 0), true)) return VALIDATION_FAILED;
        bytes memory message = abi.encodePacked(userOpHash);
        if (!_isStatelessSignature(r.pq, message, _part(signature, 2), _part(signature, 3), OP_CONTEXT)) {
            return VALIDATION_FAILED;
        }
        bytes calldata hss = _part(signature, 1);
        if (r.pq.lmsRoot == bytes32(0)) {
            if (hss.length != 0) return VALIDATION_FAILED;
        } else {
            (bool ok, uint256 index) = _verifyHss(r.pq.lmsId, r.pq.lmsRoot, message, hss);
            if (!ok || index < r.nextIndex) return VALIDATION_FAILED;
            if (index >= CAPACITY - RESERVED && !_isKeyChange(msg.sender, userOp.callData, true)) {
                return VALIDATION_FAILED;
            }
            r.nextIndex = index + 1;
        }
        if (taints && !_tainted[msg.sender]) _tainted[msg.sender] = true;
        return VALIDATION_SUCCESS;
    }

    function isValidSignatureWithSender(address, bytes32, bytes calldata) external pure returns (bytes4) {
        return ERC1271_INVALID;
    }

    /// @notice True when the root approved `hash` on chain for `account` (see approveDigest). Used by MortiseSigner.
    function isRootSignature(address account, bytes32 hash, bytes calldata) external view returns (bool) {
        return _roots[account].count != 0 && _approved[account][approvalEpoch[account]][hash];
    }

    /*//////////////////////////////////////////////////////////////
                    ROOT AND GUARDIANS (CALLED BY THE VAULT)
    //////////////////////////////////////////////////////////////*/

    /// @notice Replaces the vault's keys and threshold; the post-quantum keys stay. Any pending recovery is
    /// cancelled and every approved digest is voided.
    function setMembers(Member[] calldata members, uint256 threshold) external {
        Root storage r = _roots[msg.sender];
        if (r.count == 0) revert NotInitialized(msg.sender);
        _checkMembers(members, threshold);
        _writeMembers(r, members, threshold);
        _cancelRecovery(msg.sender);
        approvalEpoch[msg.sender] += 1;
        emit RootSet(msg.sender, _members(r), threshold, r.pq);
    }

    /// @notice Replaces the HSS key at once with one the vault never held; its indices start from zero. Only a vault
    /// that holds an HSS key can, while no key change is pending, and every approved digest is voided.
    function setQuantumKey(bytes16 lmsId, bytes32 lmsRoot) external {
        Root storage r = _roots[msg.sender];
        if (r.count == 0) revert NotInitialized(msg.sender);
        if (r.pq.lmsRoot == bytes32(0)) revert NoHssKey();
        // A pending proposal was proved against the current keys and may carry the new key's first leaf.
        if (_pending[msg.sender].readyAt != 0) revert KeyChangePending();
        if (lmsId == bytes16(0) || lmsRoot == bytes32(0)) revert InvalidKey();
        _useKey(msg.sender, _lmsKeyHash(lmsId, lmsRoot));
        r.pq.lmsId = lmsId;
        r.pq.lmsRoot = lmsRoot;
        r.nextIndex = 0;
        approvalEpoch[msg.sender] += 1;
        emit RootSet(msg.sender, _members(r), r.threshold, r.pq);
    }

    /// @notice Proposes new post-quantum keys, which anyone may apply with executeKeys after KEY_CHANGE_DELAY. A new
    /// proposal replaces the pending one.
    /// @param possession abi.encode(bytes hss, bytes publicKey, bytes pqSignature): for each new key, its signature
    /// on possessionMessage(vault, pq). A part whose key does not change must be empty. A new HSS key signs with a
    /// leaf of its first bottom tree, so almost all of its leaves stay for userOps, which start above that one.
    function proposeKeys(PqKeys calldata pq, bytes calldata possession) external {
        Root storage r = _roots[msg.sender];
        if (r.count == 0) revert NotInitialized(msg.sender);
        _checkPq(pq);
        bool newHss = pq.lmsRoot != r.pq.lmsRoot || pq.lmsId != r.pq.lmsId;
        bool newStateless = pq.verifier != r.pq.verifier || pq.keyHash != r.pq.keyHash;
        if (!newHss && !newStateless) revert SameKeys();
        if (newHss && pq.lmsRoot != bytes32(0) && _usedKeys[msg.sender][_lmsKeyHash(pq.lmsId, pq.lmsRoot)]) {
            revert KeyUsedBefore(_lmsKeyHash(pq.lmsId, pq.lmsRoot));
        }
        if (newStateless && pq.verifier != address(0) && _usedKeys[msg.sender][_statelessKeyHash(pq)]) {
            revert KeyUsedBefore(_statelessKeyHash(pq));
        }

        bytes memory message = abi.encodePacked(possessionMessage(msg.sender, pq));
        bytes calldata hss = _part(possession, 0);
        uint256 nextIndex = r.nextIndex;
        if (newHss && pq.lmsRoot != bytes32(0)) {
            (bool ok, uint256 index) = _verifyHss(pq.lmsId, pq.lmsRoot, message, hss);
            if (!ok || index >= FIRST_TREE_LEAVES) revert InvalidPossession();
            nextIndex = index + 1;
        } else if (hss.length != 0) {
            revert InvalidPossession();
        }
        PqKeys memory proving = pq;
        if (!newStateless) proving.verifier = address(0);
        if (!_isStatelessSignature(proving, message, _part(possession, 1), _part(possession, 2), POSSESSION_CONTEXT)) {
            revert InvalidPossession();
        }

        PendingKeys storage p = _pending[msg.sender];
        p.pq = pq;
        p.nextIndex = pq.lmsRoot == bytes32(0) ? 0 : nextIndex;
        // The delay is measured in days; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        p.readyAt = block.timestamp + KEY_CHANGE_DELAY;
        // The only external calls before it are static calls to verifiers, which cannot change state.
        // forge-lint: disable-next-line(reentrancy-events)
        emit KeysProposed(msg.sender, pq, p.nextIndex, p.readyAt);
    }

    /// @notice Applies a proposal whose delay has passed, within KEY_CHANGE_WINDOW. Any pending recovery is cancelled
    /// and every approved digest is voided.
    function executeKeys(address account) external {
        PendingKeys storage p = _pending[account];
        uint256 readyAt = p.readyAt;
        if (readyAt == 0) revert NoKeyChange(account);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < readyAt) revert KeyChangeNotReady(readyAt);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > readyAt + KEY_CHANGE_WINDOW) revert KeyChangeExpired(readyAt + KEY_CHANGE_WINDOW);
        Root storage r = _roots[account];
        PqKeys memory pq = p.pq;
        if (pq.lmsRoot != r.pq.lmsRoot || pq.lmsId != r.pq.lmsId) {
            if (pq.lmsRoot != bytes32(0)) _useKey(account, _lmsKeyHash(pq.lmsId, pq.lmsRoot));
            r.nextIndex = p.nextIndex;
        }
        if (pq.verifier != address(0) && (pq.verifier != r.pq.verifier || pq.keyHash != r.pq.keyHash)) {
            _useKey(account, _statelessKeyHash(pq));
        }
        r.pq = pq;
        delete _pending[account];
        keyChangeNonce[account] += 1;
        _cancelRecovery(account);
        approvalEpoch[account] += 1;
        emit KeysChanged(account, pq);
        emit RootSet(account, _members(r), r.threshold, pq);
    }

    /// @notice Cancels the calling vault's pending key change.
    function cancelKeys() external {
        _cancelKeys(msg.sender);
    }

    /// @notice A guardian of `account` cancels its pending key change.
    function cancelKeysAsGuardian(address account) external {
        _guardianIndex(_guardians[account], msg.sender);
        _cancelKeys(account);
    }

    function approveDigest(bytes32 digest, bool approved) external {
        if (_roots[msg.sender].count == 0) revert NotInitialized(msg.sender);
        _approved[msg.sender][approvalEpoch[msg.sender]][digest] = approved;
        emit DigestApproved(msg.sender, digest, approved);
    }

    /// @notice Names who may replace the root, how many must agree and how long the change waits. An empty list with
    /// threshold 0 and delay 0 removes recovery. Any pending recovery is cancelled.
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

    function cancelRecovery() external {
        _cancelRecovery(msg.sender);
    }

    /// @notice With `required`, every userOp of the vault must name a paymaster. It cannot be dropped while the vault
    /// has a hook installed (see MortiseQuantumLock.setPaymasterOnly).
    function setPaymasterOnly(bool required) external {
        if (_roots[msg.sender].count == 0) revert NotInitialized(msg.sender);
        if (!required && _hookOf(msg.sender) != address(0)) revert HookInstalled();
        _roots[msg.sender].paymasterOnly = required;
        emit PaymasterOnlySet(msg.sender, required);
    }

    /*//////////////////////////////////////////////////////////////
                         RECOVERY (GUARDIANS)
    //////////////////////////////////////////////////////////////*/

    /// @notice A guardian approves replacing the account's root with `newRoot` (install data). Once `threshold`
    /// guardians approve the same bytes, the delay starts.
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
            // forge-lint: disable-next-line(block-timestamp)
            r.readyAt = block.timestamp + g.delay;
            emit RecoveryReady(account, rootHash, r.readyAt, newRoot);
        }
    }

    /// @notice Anyone may apply a recovery once its delay has passed. It also ends any pending key change and voids
    /// every approved digest.
    function executeRecovery(address account, bytes calldata newRoot) external {
        if (_roots[account].count == 0) revert NotInitialized(account);
        bytes32 rootHash = keccak256(newRoot);
        uint256 readyAt = _recoveries[account][recoveryNonce[account]][rootHash].readyAt;
        // forge-lint: disable-next-line(block-timestamp)
        if (readyAt == 0 || block.timestamp < readyAt) revert RecoveryNotReady(rootHash);
        _setRoot(account, newRoot);
        if (_pending[account].readyAt != 0) _cancelKeys(account);
        recoveryNonce[account] += 1;
        approvalEpoch[account] += 1;
        emit RecoveryExecuted(account, rootHash);
    }

    /*//////////////////////////////////////////////////////////////
                                VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice What each new key signs to prove its holder agreed to `pq` for `account`.
    function possessionMessage(address account, PqKeys memory pq) public view returns (bytes32) {
        return keccak256(abi.encode(POSSESSION_TAG, block.chainid, address(this), account, pq, keyChangeNonce[account]));
    }

    function isPaymasterOnly(address account) external view returns (bool) {
        return _roots[account].paymasterOnly;
    }

    function rootOf(address account) external view returns (Member[] memory members, uint256 threshold) {
        Root storage r = _roots[account];
        return (_members(r), r.threshold);
    }

    /// @notice The account's post-quantum keys and the lowest HSS leaf index its next userOp may use.
    function pqKeysOf(address account) external view returns (PqKeys memory pq, uint256 nextIndex) {
        Root storage r = _roots[account];
        return (r.pq, r.nextIndex);
    }

    /// @notice The account's pending key change, the first HSS leaf its userOps would use after it, and when it can
    /// be applied; readyAt is zero when there is none.
    function pendingKeysOf(address account)
        external
        view
        returns (PqKeys memory pq, uint256 nextIndex, uint256 readyAt)
    {
        PendingKeys storage p = _pending[account];
        return (p.pq, p.nextIndex, p.readyAt);
    }

    /// @notice The HSS public key as RFC 8554 encodes it, or empty when the account holds none.
    function hssPublicKey(address account) external view returns (bytes memory) {
        Root storage r = _roots[account];
        if (r.pq.lmsRoot == bytes32(0)) return "";
        return abi.encodePacked(HSS_KEY_PREFIX, r.pq.lmsId, r.pq.lmsRoot);
    }

    function isTainted(address account) external view returns (bool) {
        return _tainted[account];
    }

    function hasPendingRecovery(address account) external view returns (bool) {
        return _approvedNonce[account] == recoveryNonce[account] + 1;
    }

    function isHssKeyUsed(address account, bytes16 lmsId, bytes32 lmsRoot) external view returns (bool) {
        return _usedKeys[account][_lmsKeyHash(lmsId, lmsRoot)];
    }

    function isStatelessKeyUsed(address account, address verifier, bytes32 keyHash) external view returns (bool) {
        return _usedKeys[account][_statelessKeyHash(PqKeys(bytes16(0), bytes32(0), verifier, keyHash))];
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

    function recoveryOf(address account, bytes32 rootHash) external view returns (Recovery memory) {
        return _recoveries[account][recoveryNonce[account]][rootHash];
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _setRoot(address account, bytes calldata data) private {
        (Member[] memory members, uint256 threshold, PqKeys memory pq) = _decodeRoot(data);
        Root storage r = _roots[account];
        _writeMembers(r, members, threshold);
        if (pq.lmsRoot != bytes32(0)) _useKey(account, _lmsKeyHash(pq.lmsId, pq.lmsRoot));
        if (pq.verifier != address(0)) _useKey(account, _statelessKeyHash(pq));
        r.pq = pq;
        r.nextIndex = 0;
        emit RootSet(account, members, threshold, pq);
    }

    function _writeMembers(Root storage r, Member[] memory members, uint256 threshold) private {
        for (uint256 i; i < MAX_MEMBERS; ++i) {
            if (i < members.length) r.members[i] = members[i];
            else delete r.members[i];
        }
        r.count = members.length;
        r.threshold = threshold;
    }

    function _useKey(address account, bytes32 keyHash) private {
        if (_usedKeys[account][keyHash]) revert KeyUsedBefore(keyHash);
        _usedKeys[account][keyHash] = true;
    }

    function _decodeRoot(bytes calldata data)
        private
        view
        returns (Member[] memory members, uint256 threshold, PqKeys memory pq)
    {
        (members, threshold, pq) = abi.decode(data, (Member[], uint256, PqKeys));
        _checkMembers(members, threshold);
        _checkPq(pq);
    }

    function _checkMembers(Member[] memory members, uint256 threshold) private pure {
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

    /// @dev At least one part set; a set part complete, an unset part all zero; a verifier must have code.
    function _checkPq(PqKeys memory pq) private view {
        bool hss = pq.lmsRoot != bytes32(0);
        bool stateless = pq.verifier != address(0);
        if (!hss && !stateless) revert InvalidKey();
        if (hss != (pq.lmsId != bytes16(0))) revert InvalidKey();
        if (stateless != (pq.keyHash != bytes32(0))) revert InvalidKey();
        if (stateless && pq.verifier.code.length == 0) revert InvalidKey();
    }

    function _cancelKeys(address account) private {
        if (_pending[account].readyAt == 0) revert NoKeyChange(account);
        delete _pending[account];
        keyChangeNonce[account] += 1;
        emit KeyChangeCancelled(account, msg.sender);
    }

    function _members(Root storage r) private view returns (Member[] memory members) {
        members = new Member[](r.count);
        for (uint256 i; i < members.length; ++i) {
            members[i] = r.members[i];
        }
    }

    function _lmsKeyHash(bytes16 lmsId, bytes32 lmsRoot) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(lmsId, lmsRoot));
    }

    function _statelessKeyHash(PqKeys memory pq) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(pq.verifier, pq.keyHash));
    }

    /// @dev Both levels must use the lock's parameters: the top level is the given key, the bottom level's types are
    /// read from the public key the top level signs.
    function _verifyHss(bytes16 lmsId, bytes32 lmsRoot, bytes memory message, bytes calldata hss)
        private
        view
        returns (bool ok, uint256 index)
    {
        if (hss.length != HSS_SIGNATURE_BYTES) return (ok, index);
        if (
            uint32(bytes4(hss[BOTTOM_KEY_AT:BOTTOM_KEY_AT + 4])) != LMS_TYPE
                || uint32(bytes4(hss[BOTTOM_KEY_AT + 4:BOTTOM_KEY_AT + 8])) != OTS_TYPE
        ) return (ok, index);
        LmsVerifier.Key memory key = LmsVerifier.Key(LMS_TYPE, OTS_TYPE, lmsId, lmsRoot);
        return LmsVerifier.verifyHss(HSS_LEVELS, key, message, hss);
    }

    /// @dev True when the keys hold no stateless key and both parts are empty, or when the public key hashes to the
    /// stored hash and the verifier accepts the signature. A verifier that reverts or answers badly counts as no.
    function _isStatelessSignature(
        PqKeys memory pq,
        bytes memory message,
        bytes calldata publicKey,
        bytes calldata pqSignature,
        bytes memory context
    ) private view returns (bool) {
        if (pq.verifier == address(0)) {
            return publicKey.length == 0 && pqSignature.length == 0;
        }
        if (keccak256(publicKey) != pq.keyHash) return false;
        (bool ok, bytes memory ret) =
            pq.verifier.staticcall(abi.encodeCall(IPqVerifier.verify, (publicKey, context, message, pqSignature)));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1;
    }

    /// @dev The i-th bytes field of abi.encode(bytes, bytes, ...) in `blob`, read as Solidity's decoder does: out of
    /// bounds reverts.
    function _part(bytes calldata blob, uint256 i) private pure returns (bytes calldata) {
        uint256 start = uint256(bytes32(blob[32 * i:32 * i + 32]));
        uint256 length = uint256(bytes32(blob[start:start + 32]));
        return blob[start + 32:start + 32 + length];
    }

    function _namesPaymaster(bytes calldata paymasterAndData) private pure returns (bool) {
        return paymasterAndData.length >= 20 && bytes20(paymasterAndData[:20]) != bytes20(0);
    }

    /// @dev Whether a root userOp may run, and whether it leaves the lock's module set (as in MortiseQuantumLock).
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

    function _isKnownModuleChange(bytes calldata data) private view returns (bool) {
        if (bytes4(data[:4]) == IERC7579Account.uninstallModule.selector) return true;
        (uint256 moduleType, address module) = abi.decode(data[4:68], (uint256, address));
        if (moduleType == MODULE_TYPE_EXECUTOR) {
            if (module == GATE) return true;
            if (module != SUB_VAULTS) return false;
            (, bytes calldata parentData) = _bytesArg(data, 68);
            return parentData.length == 0;
        }
        if (moduleType == MODULE_TYPE_VALIDATOR) return module == SIGNER;
        if (moduleType == MODULE_TYPE_HOOK) return module == TIMELOCK;
        if (moduleType != MODULE_TYPE_FALLBACK || module != SIGNER) return false;
        (, bytes calldata initData) = _bytesArg(data, 68);
        return initData.length >= 32 && bytes4(initData[:4]) == MortiseSigner.eip712Domain.selector;
    }

    /// @dev A single plain execute with no value that calls setQuantumKey or proposeKeys on this module, or, when
    /// `scheduled` is allowed, that schedules such a call on the vault's active hook.
    function _isKeyChange(address account, bytes calldata callData, bool scheduled) private view returns (bool) {
        (bool single, address target, bytes calldata data) = _plainSingle(callData);
        if (!single) return false;
        bytes4 sel = bytes4(data[:4]);
        if (target == address(this)) {
            return
                sel == this.setQuantumKey.selector || sel == this.proposeKeys.selector
                    || sel == this.cancelKeys.selector;
        }
        return scheduled && sel == SCHEDULE_SELECTOR && _isScheduledKeyChange(account, target, data);
    }

    function _isScheduledKeyChange(address account, address target, bytes calldata data) private view returns (bool) {
        address hook = _hookOf(account);
        if (hook == address(0) || target != hook || data.length < 68) return false;
        (, bytes calldata inner) = _bytesArg(data, 4);
        return _isKeyChange(account, inner, false);
    }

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

    function _bytesArg(bytes calldata data, uint256 at) private pure returns (bytes32 first, bytes calldata arg) {
        first = bytes32(data[4:36]);
        uint256 start = 4 + uint256(bytes32(data[at:at + 32]));
        uint256 length = uint256(bytes32(data[start:start + 32]));
        arg = data[start + 32:start + 32 + length];
    }

    function _hookOf(address account) private view returns (address) {
        return IActiveHookV2(account).getActiveHook();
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
