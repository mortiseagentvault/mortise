// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPqVerifier} from "../src/interfaces/IPqVerifier.sol";
import {SlhDsaVerifier} from "../src/SlhDsaVerifier.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {MortiseQuantumCheck} from "../src/MortiseQuantumCheck.sol";
import {MortiseQuantumCheckV2} from "../src/MortiseQuantumCheckV2.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {QuantumLockV2Base} from "./QuantumLockV2Base.sol";

/// @notice A verifier an attacker could point a vault at: it accepts every signature.
contract AcceptAllVerifier is IPqVerifier {
    function verify(bytes calldata, bytes calldata, bytes calldata, bytes calldata) external pure returns (bool) {
        return true;
    }
}

/// @notice MortiseQuantumCheckV2.isLocked on real Lock v2 vaults: approved verifier code only, now and pending, the
/// first check's rules carried over, and guardians locked by either check.
contract MortiseQuantumCheckV2Test is QuantumLockV2Base {
    MortiseQuantumCheckV2 internal check;
    AcceptAllVerifier internal acceptAll;

    function setUp() public override {
        super.setUp();
        acceptAll = new AcceptAllVerifier();
        check = new MortiseQuantumCheckV2(address(lock), address(factory), address(0), _approved());
    }

    function _approved() internal view returns (bytes32[] memory hashes) {
        hashes = new bytes32[](1);
        hashes[0] = address(slh).codehash;
    }

    function _guard(address account, address guardian) internal {
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        vm.prank(account);
        lock.setGuardians(guardians, 1, 7 days);
    }

    function _openVault(uint256 salt) internal returns (address) {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "");
        pq.verifier = address(acceptAll);
        pq.keyHash = keccak256("any key");
        return factory.createVault(abi.encode(_members(root), uint256(1), pq), salt);
    }

    function test_EachModeIsLocked() public {
        assertTrue(check.isLocked(vault), "HSS only");
        assertTrue(check.isLocked(factory.createVault(_v2Root(root, "", "owner-slh"), 2)), "SLH-DSA only");
        assertTrue(check.isLocked(factory.createVault(_v2Root(root, "rotated", "both-slh"), 3)), "both");
    }

    function test_UnapprovedVerifierIsNotLocked() public {
        address open = _openVault(2);
        assertTrue(lock.isInitialized(open), "the lock takes any verifier with code");
        assertFalse(check.isLocked(open), "the check does not");

        // Another 128s instance has the same code and is trusted; a 128f instance has other code and is not.
        MortiseQuantumLockV2.PqKeys memory pq = _pq("rotated", "");
        pq.verifier = address(new SlhDsaVerifier(63, 7, 12, 14, 4, 30));
        pq.keyHash = keccak256(_slhPublicKey("twin-slh"));
        assertTrue(check.isLocked(factory.createVault(abi.encode(_members(root), uint256(1), pq), 3)), "same code");
        pq = _pq("recovered", "");
        pq.verifier = address(new SlhDsaVerifier(66, 22, 6, 33, 4, 34));
        pq.keyHash = keccak256(_slhPublicKey("twin-slh"));
        assertFalse(check.isLocked(factory.createVault(abi.encode(_members(root), uint256(1), pq), 4)), "128f");
    }

    function test_PendingChangeToUnapprovedVerifierIsNotLocked() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "");
        pq.verifier = address(acceptAll);
        pq.keyHash = keccak256("x");
        vm.prank(vault);
        lock.proposeKeys(pq, abi.encode(bytes(""), bytes("x"), bytes("x")));
        assertFalse(check.isLocked(vault), "a pending change to an unapproved verifier");

        vm.prank(vault);
        lock.cancelKeys();
        assertTrue(check.isLocked(vault), "locked again once cancelled");

        pq = _pq("owner", "owner-slh");
        bytes memory message = abi.encodePacked(lock.possessionMessage(vault, pq));
        (bytes memory publicKey, bytes memory signature) = _slhSign("owner-slh", lock.POSSESSION_CONTEXT(), message);
        vm.prank(vault);
        lock.proposeKeys(pq, abi.encode(bytes(""), publicKey, signature));
        assertTrue(check.isLocked(vault), "a pending change to an approved verifier");
    }

    function test_TaintOrPendingRecoveryIsNotLocked() public {
        address guardian = factory.createVault(_v2Root(root, "", "guardian-slh"), 2);
        _guard(vault, guardian);
        assertTrue(check.isLocked(vault), "a locked guardian");
        vm.prank(guardian);
        lock.approveRecovery(vault, _v2Root(makeAddr("new root"), "recovered", ""));
        assertFalse(check.isLocked(vault), "a pending recovery");
        vm.prank(vault);
        lock.cancelRecovery();
        assertTrue(check.isLocked(vault), "cancelled");

        vm.prank(vault);
        lock.onUninstall("");
        assertFalse(check.isLocked(vault), "tainted");
    }

    function test_GuardiansMustBeLocked() public {
        _guard(vault, _openVault(2));
        assertFalse(check.isLocked(vault), "a guardian on an unapproved verifier");
        _guard(vault, makeAddr("an EOA"));
        assertFalse(check.isLocked(vault), "an EOA guardian");
    }

    function test_FirstLockGuardianCountsThroughTheFirstCheck() public {
        MortiseQuantumLock first = new MortiseQuantumLock(address(gate), address(subVaults));
        MortiseFactory firstFactory = new MortiseFactory(address(new MortiseSetup(address(first), address(gate))));
        MortiseQuantumCheck firstCheck = new MortiseQuantumCheck(address(first), address(firstFactory));
        address guardian = firstFactory.createVault(_lockRoot(root, "agent"), 9);
        assertTrue(firstCheck.isLocked(guardian), "locked by the first check");

        _guard(vault, guardian);
        assertFalse(check.isLocked(vault), "this check alone does not know the first lock");
        MortiseQuantumCheckV2 both =
            new MortiseQuantumCheckV2(address(lock), address(factory), address(firstCheck), _approved());
        assertTrue(both.isLocked(vault), "with the first check");
    }

    function test_RevertWhen_WiringIsWrong() public {
        vm.expectRevert(MortiseQuantumCheckV2.NoVerifiers.selector);
        new MortiseQuantumCheckV2(address(lock), address(factory), address(0), new bytes32[](0));
        MortiseFactory other = new MortiseFactory(address(new MortiseSetup(makeAddr("other lock"), address(gate))));
        vm.expectRevert(MortiseQuantumCheckV2.WrongWiring.selector);
        new MortiseQuantumCheckV2(address(lock), address(other), address(0), _approved());
    }
}
