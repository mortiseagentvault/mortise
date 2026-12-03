// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {VALIDATION_FAILED} from "erc7579/interfaces/IERC7579Module.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";

/// @notice Stands for the vault's Safe7579 view: no hook installed and the lock listed as a validator.
contract NoHookVault {
    function getActiveHook() external pure returns (address) {
        return address(0);
    }

    function isModuleInstalled(uint256, address, bytes calldata) external pure returns (bool) {
        return true;
    }
}

/// @notice Symbolic proofs with Halmos for the quantum lock's key and approval rules. Each check_ function holds for
/// every value of its fixed-size arguments, and for byte arguments at the lengths Halmos tries (0, 65 and 1024).
/// Signature verification itself is covered by the RFC 8554 vectors and the fork tests; these proofs cover what the
/// lock does with keys, indices and approvals.
/// @custom:halmos --loop 2
contract MortiseHalmosQuantumTest is Test {
    MortiseQuantumLock internal lock;
    address internal constant VAULT = address(0x1001);
    address internal constant GATE = address(0x2002);
    address internal constant SIGNER = address(0x3003);
    address internal constant SUB_VAULTS = address(0x4004);

    function setUp() public {
        lock = new MortiseQuantumLock(GATE, SUB_VAULTS);
        vm.etch(VAULT, address(new NoHookVault()).code);
    }

    function _root(bytes16 id, bytes32 root) internal pure returns (bytes memory) {
        MortiseQuantumLock.Member[] memory members = new MortiseQuantumLock.Member[](1);
        members[0] = MortiseQuantumLock.Member(MortiseQuantumLock.KeyType.Ecdsa, SIGNER, bytes32(0), bytes32(0));
        return abi.encode(members, uint256(1), id, root);
    }

    function _install(bytes16 id, bytes32 root) internal {
        vm.prank(VAULT);
        lock.onInstall(_root(id, root));
    }

    /// @notice A key a vault held once is never accepted again, so its leaf indices never start over.
    function check_keyNeverInstalledTwice(bytes16 id, bytes32 root, bytes16 id2, bytes32 root2) public {
        vm.assume(id != bytes16(0) && root != bytes32(0) && id2 != bytes16(0) && root2 != bytes32(0));
        vm.assume(id != id2 || root != root2);
        _install(id, root);
        vm.prank(VAULT);
        lock.setQuantumKey(id2, root2);
        (bytes16 nowId, bytes32 nowRoot, uint256 next) = lock.quantumKeyOf(VAULT);
        assert(nowId == id2 && nowRoot == root2 && next == 0);

        vm.prank(VAULT);
        try lock.setQuantumKey(id, root) {
            assert(false);
        } catch {}
        vm.prank(VAULT);
        try lock.setQuantumKey(id2, root2) {
            assert(false);
        } catch {}

        // Uninstalling and installing again does not forget the keys either.
        vm.prank(VAULT);
        lock.onUninstall("");
        vm.prank(VAULT);
        try lock.onInstall(_root(id, root)) {
            assert(false);
        } catch {}
    }

    /// @notice Only the vault changes its own keys: any other caller has no root here.
    function check_onlyTheVaultRotates(address caller, bytes16 id, bytes32 root, bytes16 id2, bytes32 root2) public {
        vm.assume(caller != VAULT);
        vm.assume(id != bytes16(0) && root != bytes32(0));
        _install(id, root);
        vm.prank(caller);
        try lock.setQuantumKey(id2, root2) {
            assert(false);
        } catch {}
        (bytes16 nowId, bytes32 nowRoot,) = lock.quantumKeyOf(VAULT);
        assert(nowId == id && nowRoot == root);
    }

    /// @notice An approved digest answers only while the root that approved it stands: an uninstall voids every
    /// approval, and another vault's approvals never count.
    function check_approvalsAreScoped(bytes16 id, bytes32 root, bytes32 digest, address other, bytes calldata sig)
        public
    {
        vm.assume(other != VAULT);
        vm.assume(id != bytes16(0) && root != bytes32(0));
        _install(id, root);
        assert(!lock.isRootSignature(VAULT, digest, sig));
        vm.prank(VAULT);
        lock.approveDigest(digest, true);
        assert(lock.isRootSignature(VAULT, digest, sig));
        assert(!lock.isRootSignature(other, digest, sig));
        vm.prank(VAULT);
        lock.onUninstall("");
        assert(!lock.isRootSignature(VAULT, digest, sig));
        assert(!lock.isDigestApproved(VAULT, digest));
    }

    /// @notice A root operation whose execute call type is neither single nor batch, DELEGATECALL above all, never
    /// validates, whatever its arguments and signature.
    function check_onlySingleAndBatchCallTypesValidate(
        bytes32 mode,
        bytes calldata args,
        bytes calldata sig,
        bytes32 opHash
    ) public {
        vm.assume(mode[0] != 0x00 && mode[0] != 0x01);
        _install(bytes16(uint128(1)), bytes32(uint256(2)));
        PackedUserOperation memory op;
        op.sender = VAULT;
        op.callData = abi.encodeWithSelector(IERC7579Account.execute.selector, mode, args);
        op.signature = sig;
        vm.prank(VAULT);
        assert(lock.validateUserOp(op, opHash) == VALIDATION_FAILED);
    }

    /// @notice Removing the lock marks the vault for good: no later install, key or setting clears the mark.
    function check_taintIsForGood(bytes16 id, bytes32 root, bytes16 id2, bytes32 root2, bytes32 digest) public {
        vm.assume(id != bytes16(0) && root != bytes32(0) && id2 != bytes16(0) && root2 != bytes32(0));
        vm.assume(id != id2 || root != root2);
        _install(id, root);
        assert(!lock.isTainted(VAULT));
        vm.prank(VAULT);
        lock.onUninstall("");
        _install(id2, root2);
        vm.startPrank(VAULT);
        lock.approveDigest(digest, true);
        lock.setPaymasterOnly(true);
        lock.cancelRecovery();
        vm.stopPrank();
        assert(lock.isTainted(VAULT));
    }

    /// @notice A key with a zero identifier or root is refused at install and rotation.
    function check_zeroKeysRefused(bytes16 id, bytes32 root, bytes16 goodId, bytes32 goodRoot) public {
        vm.assume(id == bytes16(0) || root == bytes32(0));
        vm.assume(goodId != bytes16(0) && goodRoot != bytes32(0));
        vm.prank(VAULT);
        try lock.onInstall(_root(id, root)) {
            assert(false);
        } catch {}
        _install(goodId, goodRoot);
        vm.prank(VAULT);
        try lock.setQuantumKey(id, root) {
            assert(false);
        } catch {}
        (bytes16 nowId, bytes32 nowRoot,) = lock.quantumKeyOf(VAULT);
        assert(nowId == goodId && nowRoot == goodRoot);
    }
}
