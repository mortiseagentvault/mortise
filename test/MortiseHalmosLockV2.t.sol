// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {VALIDATION_FAILED} from "erc7579/interfaces/IERC7579Module.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {NoHookVault} from "./MortiseHalmosQuantum.t.sol";

/// @notice Symbolic proofs with Halmos for Lock v2's key rules. Each check_ function holds for every value of its
/// fixed-size arguments, and for byte arguments at the lengths Halmos tries (0, 65 and 1024). Signature
/// verification is covered by the NIST ACVP and RFC 8554 vectors and the fork tests; these proofs cover what the
/// lock does with keys, proposals, delays and approvals. The proposals here drop the HSS key and keep the stateless
/// one, the one change that needs no new signature.
/// @custom:halmos --loop 2
contract MortiseHalmosLockV2Test is Test {
    MortiseQuantumLockV2 internal lock;
    address internal constant VAULT = address(0x1001);
    address internal constant GATE = address(0x2002);
    address internal constant SIGNER = address(0x3003);
    address internal constant SUB_VAULTS = address(0x4004);
    // Any code will do: these proofs never reach a verifier call.
    address internal constant VERIFIER = address(0x5005);

    function setUp() public {
        lock = new MortiseQuantumLockV2(GATE, SUB_VAULTS);
        vm.etch(VAULT, address(new NoHookVault()).code);
        vm.etch(VERIFIER, address(new NoHookVault()).code);
    }

    function _pq(bytes16 id, bytes32 root, bytes32 keyHash) internal pure returns (MortiseQuantumLockV2.PqKeys memory) {
        return MortiseQuantumLockV2.PqKeys(id, root, keyHash == bytes32(0) ? address(0) : VERIFIER, keyHash);
    }

    function _rootData(bytes16 id, bytes32 root, bytes32 keyHash) internal pure returns (bytes memory) {
        MortiseQuantumLockV2.Member[] memory members = new MortiseQuantumLockV2.Member[](1);
        members[0] = MortiseQuantumLockV2.Member(MortiseQuantumLockV2.KeyType.Ecdsa, SIGNER, bytes32(0), bytes32(0));
        return abi.encode(members, uint256(1), _pq(id, root, keyHash));
    }

    function _install(bytes16 id, bytes32 root, bytes32 keyHash) internal {
        vm.prank(VAULT);
        lock.onInstall(_rootData(id, root, keyHash));
    }

    function _noSignatures() internal pure returns (bytes memory) {
        return abi.encode(bytes(""), bytes(""), bytes(""));
    }

    /// @dev Installs HSS + stateless keys, then proposes dropping the HSS key.
    function _proposeDrop(bytes16 id, bytes32 root, bytes32 keyHash) internal returns (uint256 readyAt) {
        _install(id, root, keyHash);
        vm.prank(VAULT);
        lock.proposeKeys(_pq(bytes16(0), bytes32(0), keyHash), _noSignatures());
        (,, readyAt) = lock.pendingKeysOf(VAULT);
    }

    /// @notice A key a vault held once is never accepted again, so its HSS leaf indices never start over.
    function check_keyNeverInstalledTwice(bytes16 id, bytes32 root, bytes16 id2, bytes32 root2) public {
        vm.assume(id != bytes16(0) && root != bytes32(0) && id2 != bytes16(0) && root2 != bytes32(0));
        vm.assume(id != id2 || root != root2);
        _install(id, root, bytes32(0));
        vm.prank(VAULT);
        lock.setQuantumKey(id2, root2);
        (MortiseQuantumLockV2.PqKeys memory pq, uint256 next) = lock.pqKeysOf(VAULT);
        assert(pq.lmsId == id2 && pq.lmsRoot == root2 && next == 0);

        vm.prank(VAULT);
        try lock.setQuantumKey(id, root) {
            assert(false);
        } catch {}
        vm.prank(VAULT);
        lock.onUninstall("");
        vm.prank(VAULT);
        try lock.onInstall(_rootData(id, root, 0)) {
            assert(false);
        } catch {}
    }

    /// @notice Only the vault proposes, cancels or rotates its own keys.
    function check_onlyTheVaultChangesKeys(address caller, bytes16 id, bytes32 root, bytes32 keyHash) public {
        vm.assume(caller != VAULT);
        vm.assume(id != bytes16(0) && root != bytes32(0) && keyHash != bytes32(0));
        _install(id, root, keyHash);
        vm.startPrank(caller);
        try lock.proposeKeys(_pq(bytes16(0), bytes32(0), keyHash), _noSignatures()) {
            assert(false);
        } catch {}
        try lock.setQuantumKey(bytes16(uint128(7)), bytes32(uint256(7))) {
            assert(false);
        } catch {}
        vm.stopPrank();
        (,, uint256 readyAt) = lock.pendingKeysOf(VAULT);
        (MortiseQuantumLockV2.PqKeys memory pq,) = lock.pqKeysOf(VAULT);
        assert(readyAt == 0 && pq.lmsId == id && pq.lmsRoot == root && pq.keyHash == keyHash);
    }

    /// @notice A proposal applies only from its ready time to the end of its window, whoever calls.
    function check_keyChangeOnlyWithinItsWindow(
        bytes16 id,
        bytes32 root,
        bytes32 keyHash,
        uint32 start,
        uint32 wait,
        address anyone
    ) public {
        vm.assume(id != bytes16(0) && root != bytes32(0) && keyHash != bytes32(0));
        vm.warp(start);
        uint256 readyAt = _proposeDrop(id, root, keyHash);
        assert(readyAt == uint256(start) + lock.KEY_CHANGE_DELAY());
        uint256 at = uint256(start) + wait;
        vm.warp(at);
        bool inWindow = at >= readyAt && at <= readyAt + lock.KEY_CHANGE_WINDOW();
        vm.prank(anyone);
        try lock.executeKeys(VAULT) {
            assert(inWindow);
            (MortiseQuantumLockV2.PqKeys memory pq,) = lock.pqKeysOf(VAULT);
            assert(pq.lmsRoot == bytes32(0) && pq.keyHash == keyHash);
        } catch {
            assert(!inWindow);
        }
    }

    /// @notice A cancelled proposal never applies, and its proof cannot be reused: the nonce it signed moves on.
    function check_cancelledProposalNeverApplies(bytes16 id, bytes32 root, bytes32 keyHash, uint32 start, uint32 wait)
        public
    {
        vm.assume(id != bytes16(0) && root != bytes32(0) && keyHash != bytes32(0));
        vm.warp(start);
        _proposeDrop(id, root, keyHash);
        uint256 nonce = lock.keyChangeNonce(VAULT);
        vm.prank(VAULT);
        lock.cancelKeys();
        assert(lock.keyChangeNonce(VAULT) == nonce + 1);
        vm.warp(uint256(start) + wait);
        try lock.executeKeys(VAULT) {
            assert(false);
        } catch {}
        (MortiseQuantumLockV2.PqKeys memory pq,) = lock.pqKeysOf(VAULT);
        assert(pq.lmsRoot == root && pq.keyHash == keyHash);
    }

    /// @notice An immediate HSS rotation waits for a pending proposal to go.
    function check_noRotationWhileAChangeIsPending(
        bytes16 id,
        bytes32 root,
        bytes32 keyHash,
        bytes16 id2,
        bytes32 root2
    ) public {
        vm.assume(id != bytes16(0) && root != bytes32(0) && keyHash != bytes32(0));
        _proposeDrop(id, root, keyHash);
        vm.prank(VAULT);
        try lock.setQuantumKey(id2, root2) {
            assert(false);
        } catch {}
    }

    /// @notice Every key set keeps a post-quantum key: no install or proposal leaves only the ECDSA keys.
    function check_postQuantumKeyAlwaysRequired(bytes16 id, bytes32 root, bytes16 goodId, bytes32 goodRoot) public {
        vm.assume(goodId != bytes16(0) && goodRoot != bytes32(0));
        MortiseQuantumLockV2.Member[] memory members = new MortiseQuantumLockV2.Member[](1);
        members[0] = MortiseQuantumLockV2.Member(MortiseQuantumLockV2.KeyType.Ecdsa, SIGNER, bytes32(0), bytes32(0));
        vm.assume(id == bytes16(0) || root == bytes32(0));
        vm.prank(VAULT);
        try lock.onInstall(abi.encode(members, uint256(1), _pq(id, root, 0))) {
            assert(false);
        } catch {}
        _install(goodId, goodRoot, bytes32(0));
        vm.prank(VAULT);
        try lock.proposeKeys(_pq(id, root, 0), _noSignatures()) {
            assert(false);
        } catch {}
    }

    /// @notice An approved digest answers only while the keys that approved it stand: a key change voids it.
    function check_keyChangeVoidsApprovals(
        bytes16 id,
        bytes32 root,
        bytes32 keyHash,
        bytes32 digest,
        bytes calldata sig
    ) public {
        vm.assume(id != bytes16(0) && root != bytes32(0) && keyHash != bytes32(0));
        uint256 readyAt = _proposeDrop(id, root, keyHash);
        vm.prank(VAULT);
        lock.approveDigest(digest, true);
        assert(lock.isRootSignature(VAULT, digest, sig));
        vm.warp(readyAt);
        lock.executeKeys(VAULT);
        assert(!lock.isRootSignature(VAULT, digest, sig));
    }

    /// @notice A root operation whose execute call type is neither single nor batch never validates.
    function check_onlySingleAndBatchCallTypesValidate(
        bytes32 mode,
        bytes calldata args,
        bytes calldata sig,
        bytes32 opHash
    ) public {
        vm.assume(mode[0] != 0x00 && mode[0] != 0x01);
        _install(bytes16(uint128(1)), bytes32(uint256(2)), bytes32(0));
        PackedUserOperation memory op;
        op.sender = VAULT;
        op.callData = abi.encodeWithSelector(IERC7579Account.execute.selector, mode, args);
        op.signature = sig;
        vm.prank(VAULT);
        assert(lock.validateUserOp(op, opHash) == VALIDATION_FAILED);
    }

    /// @notice Removing the lock marks the vault for good and ends any pending proposal.
    function check_taintIsForGood(bytes16 id, bytes32 root, bytes32 keyHash, bytes16 id2, bytes32 root2) public {
        vm.assume(id != bytes16(0) && root != bytes32(0) && keyHash != bytes32(0));
        vm.assume(id2 != bytes16(0) && root2 != bytes32(0) && (id != id2 || root != root2));
        _proposeDrop(id, root, keyHash);
        vm.prank(VAULT);
        lock.onUninstall("");
        (,, uint256 readyAt) = lock.pendingKeysOf(VAULT);
        assert(readyAt == 0);
        _install(id2, root2, bytes32(0));
        vm.startPrank(VAULT);
        lock.setPaymasterOnly(true);
        lock.cancelRecovery();
        vm.stopPrank();
        assert(lock.isTainted(VAULT));
    }
}
