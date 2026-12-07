// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution, IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_EXECUTOR} from "erc7579/interfaces/IERC7579Module.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {QuantumLockV2Base, IERC1271VaultV2} from "./QuantumLockV2Base.sol";
import {SponsorPaymaster} from "./SponsorPaymaster.sol";

/// @notice Lock v2's own rules: the signature parts each vault must carry, the HSS index, the key change with its
/// delay and proof of possession, its cancellation, recovery, key reuse, the timelock reserve, ERC-1271 and taint.
contract MortiseQuantumLockV2Test is QuantumLockV2Base {
    /// @dev An op signature with explicit parts: an HSS part when hssName is set, an SLH-DSA part signed with
    /// `context` by slhName when it is set.
    function _opParts(
        address account,
        bytes memory callData,
        string memory hssName,
        uint256 q0,
        uint256 q1,
        string memory slhName,
        bytes memory context
    ) internal returns (PackedUserOperation memory op) {
        op = _op(account, callData);
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        bytes memory message = abi.encodePacked(h);
        bytes memory hss = bytes(hssName).length == 0 ? bytes("") : _hssSign(hssName, q0, q1, message);
        bytes memory publicKey;
        bytes memory pqSignature;
        if (bytes(slhName).length != 0) (publicKey, pqSignature) = _slhSign(slhName, context, message);
        op.signature = abi.encode(_sign(rootPk, ECDSA.toEthSignedMessageHash(h)), hss, publicKey, pqSignature);
    }

    /// @dev abi.encode(hss, publicKey, pqSignature) proving `pq` for `account`: the HSS part from hssName at leaf
    /// (q0, q1), the SLH-DSA part from slhName, each left empty when its name is "".
    function _possession(
        address account,
        MortiseQuantumLockV2.PqKeys memory pq,
        string memory hssName,
        uint256 q0,
        uint256 q1,
        string memory slhName
    ) internal returns (bytes memory) {
        bytes memory message = abi.encodePacked(lock.possessionMessage(account, pq));
        bytes memory hss = bytes(hssName).length == 0 ? bytes("") : _hssSign(hssName, q0, q1, message);
        bytes memory publicKey;
        bytes memory pqSignature;
        if (bytes(slhName).length != 0) {
            (publicKey, pqSignature) = _slhSign(slhName, lock.POSSESSION_CONTEXT(), message);
        }
        return abi.encode(hss, publicKey, pqSignature);
    }

    function _propose(MortiseQuantumLockV2.PqKeys memory pq, bytes memory possession)
        internal
        view
        returns (bytes memory)
    {
        return _lockCall(abi.encodeCall(MortiseQuantumLockV2.proposeKeys, (pq, possession)));
    }

    function _newVault(string memory hssName, string memory slhName, uint256 salt) internal returns (address v) {
        v = factory.createVault(_v2Root(root, hssName, slhName), salt);
        vm.deal(v, 10 ether);
    }

    function _guard(address account, address guardian) internal {
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        vm.prank(account);
        lock.setGuardians(guardians, 1, 7 days);
    }

    /*//////////////////////////////////////////////////////////////
                               SIGNING
    //////////////////////////////////////////////////////////////*/

    function test_VerifierEqualsNobleSigner() public {
        (bytes memory publicKey, bytes memory signature) = _slhSign("owner-slh", "ctx", "message");
        assertEq(publicKey.length, 32, "public key");
        assertEq(signature.length, slh.SIGNATURE_BYTES(), "signature");
        assertTrue(slh.verify(publicKey, "ctx", "message", signature), "noble signature verifies");
        assertFalse(slh.verify(publicKey, "ctx2", "message", signature), "other context");
        assertFalse(slh.verify(publicKey, "ctx", "message2", signature), "other message");
    }

    function test_BornLockedInEachMode() public {
        address slhOnly = _newVault("", "owner-slh", 2);
        address both = _newVault("rotated", "both-slh", 3);

        uint256 hssGas = _rootRunsWith(vault, _setAgent(makeAddr("a")), "owner", 0, 0, "", "");
        uint256 slhGas = _rootRunsWith(slhOnly, _setAgent(makeAddr("b")), "", 0, 0, "owner-slh", "");
        uint256 bothGas = _rootRunsWith(both, _setAgent(makeAddr("c")), "rotated", 0, 0, "both-slh", "");
        assertTrue(gate.isAgent(vault, makeAddr("a")) && gate.isAgent(slhOnly, makeAddr("b")), "agents set");
        assertTrue(gate.isAgent(both, makeAddr("c")), "agent set");
        emit log_named_uint("handleOps gas, ECDSA + HSS", hssGas);
        emit log_named_uint("handleOps gas, ECDSA + SLH-DSA-SHA2-128s", slhGas);
        emit log_named_uint("handleOps gas, ECDSA + HSS + SLH-DSA-SHA2-128s", bothGas);

        assertEq(lock.hssPublicKey(slhOnly), "", "no HSS key");
        (MortiseQuantumLockV2.PqKeys memory pq, uint256 next) = lock.pqKeysOf(both);
        assertEq(pq.verifier, address(slh), "verifier");
        assertEq(pq.keyHash, keccak256(_slhPublicKey("both-slh")), "key hash");
        assertEq(next, 1, "index spent");
        assertTrue(lock.isStatelessKeyUsed(both, address(slh), pq.keyHash), "marked used");
        assertFalse(lock.isTainted(slhOnly) || lock.isTainted(both), "born untainted");
    }

    function test_RevertWhen_PartIsMissingExtraOrWrong() public {
        address slhOnly = _newVault("", "owner-slh", 2);
        address both = _newVault("rotated", "both-slh", 3);
        bytes memory callData = _setAgent(makeAddr("a"));
        bytes memory opContext = lock.OP_CONTEXT();

        _handle(_opParts(both, callData, "rotated", 0, 0, "", opContext), _aa24());
        _handle(_opParts(both, callData, "", 0, 0, "both-slh", opContext), _aa24());
        _handle(_opParts(both, callData, "rotated", 0, 0, "owner-slh", opContext), _aa24());
        _handle(_opParts(both, callData, "rotated", 0, 0, "both-slh", lock.POSSESSION_CONTEXT()), _aa24());
        _handle(_opParts(vault, callData, "owner", 0, 0, "owner-slh", opContext), _aa24());
        _handle(_opParts(slhOnly, callData, "owner", 0, 0, "owner-slh", opContext), _aa24());
        _handle(_opParts(slhOnly, callData, "", 0, 0, "both-slh", opContext), _aa24());

        // A valid SLH-DSA signature of another op does not carry over.
        PackedUserOperation memory op = _opParts(slhOnly, callData, "", 0, 0, "owner-slh", opContext);
        PackedUserOperation memory other = _opParts(slhOnly, _setAgent(makeAddr("b")), "", 0, 0, "owner-slh", opContext);
        (bytes memory keys,, bytes memory pk,) = abi.decode(op.signature, (bytes, bytes, bytes, bytes));
        (,,, bytes memory otherSig) = abi.decode(other.signature, (bytes, bytes, bytes, bytes));
        op.signature = abi.encode(keys, bytes(""), pk, otherSig);
        _handle(op, _aa24());

        _handle(_opParts(both, callData, "rotated", 0, 0, "both-slh", opContext), "");
        _handle(_opParts(slhOnly, callData, "", 0, 0, "owner-slh", opContext), "");
    }

    function test_IndexOnlyGoesUp() public {
        _rootRuns(vault, _setAgent(makeAddr("a")), "owner", 0, 5);
        _rootFails(vault, _setAgent(makeAddr("b")), "owner", 0, 5);
        _rootFails(vault, _setAgent(makeAddr("c")), "owner", 0, 3);
        _rootRuns(vault, _setAgent(makeAddr("d")), "owner", 1, 0);
        (, uint256 next) = lock.pqKeysOf(vault);
        assertEq(next, 1025, "next index");
    }

    function test_ReservedIndicesOnlyChangeKeys() public {
        _rootFails(vault, _setAgent(makeAddr("a")), "owner", 1023, 0);
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "owner-slh");
        _rootRuns(vault, _propose(pq, _possession(vault, pq, "", 0, 0, "owner-slh")), "owner", 1023, 0);
        (,, uint256 readyAt) = lock.pendingKeysOf(vault);
        assertEq(readyAt, block.timestamp + 3 days, "proposed in the reserve");

        // An HSS rotation waits for the pending change to go; the reserve may cancel it.
        _rootRuns(vault, _lockCall(abi.encodeCall(MortiseQuantumLockV2.cancelKeys, ())), "owner", 1023, 1);
        (bytes16 id, bytes32 qroot) = _quantumKey("rotated");
        _rootRuns(vault, _lockCall(abi.encodeCall(MortiseQuantumLockV2.setQuantumKey, (id, qroot))), "owner", 1023, 2);
        (MortiseQuantumLockV2.PqKeys memory now_, uint256 next) = lock.pqKeysOf(vault);
        assertEq(now_.lmsRoot, qroot, "rotated at once");
        assertEq(next, 0, "new key starts at zero");
    }

    /*//////////////////////////////////////////////////////////////
                              KEY CHANGE
    //////////////////////////////////////////////////////////////*/

    function test_SwitchFromHssToSlhOnly() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("", "owner-slh");
        _rootRuns(vault, _propose(pq, _possession(vault, pq, "", 0, 0, "owner-slh")), "owner", 0, 0);

        vm.warp(vm.getBlockTimestamp() + 3 days - 1);
        vm.expectRevert(
            abi.encodeWithSelector(MortiseQuantumLockV2.KeyChangeNotReady.selector, vm.getBlockTimestamp() + 1)
        );
        lock.executeKeys(vault);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(makeAddr("anyone"));
        lock.executeKeys(vault);

        (MortiseQuantumLockV2.PqKeys memory now_, uint256 next) = lock.pqKeysOf(vault);
        assertEq(now_.lmsRoot, bytes32(0), "no HSS key");
        assertEq(now_.keyHash, pq.keyHash, "SLH-DSA key");
        assertEq(next, 0, "no index");
        assertTrue(lock.isHssKeyUsed(vault, _id("owner"), _root("owner")), "old key stays used");

        _rootFails(vault, _setAgent(makeAddr("a")), "owner", 0, 1);
        _rootRunsWith(vault, _setAgent(makeAddr("b")), "", 0, 0, "owner-slh", "");
        assertTrue(gate.isAgent(vault, makeAddr("b")), "the new key runs the vault");
    }

    function test_NewHssKeyStartsAfterItsPossessionLeaf() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("rotated", "owner-slh");
        _rootRuns(vault, _propose(pq, _possession(vault, pq, "rotated", 0, 7, "owner-slh")), "owner", 0, 0);
        (, uint256 pendingNext,) = lock.pendingKeysOf(vault);
        assertEq(pendingNext, 8, "shown before it applies");
        vm.warp(vm.getBlockTimestamp() + 3 days);
        lock.executeKeys(vault);
        (, uint256 next) = lock.pqKeysOf(vault);
        assertEq(next, 8, "after the leaf that proved possession");

        _rootRunsWith(vault, _setAgent(makeAddr("a")), "rotated", 0, 7, "owner-slh", _aa24());
        _rootRunsWith(vault, _setAgent(makeAddr("b")), "rotated", 0, 8, "owner-slh", "");
    }

    function test_RevertWhen_PossessionIsMissingOrWrong() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "owner-slh");
        bytes memory good = _possession(vault, pq, "", 0, 0, "owner-slh");
        (, bytes memory publicKey, bytes memory pqSignature) = abi.decode(good, (bytes, bytes, bytes));

        bytes[] memory bad = new bytes[](5);
        bad[0] = abi.encode(bytes(""), bytes(""), bytes(""));
        // A part for the HSS key, which does not change.
        bad[1] = abi.encode(
            _hssSign("owner", 0, 0, abi.encodePacked(lock.possessionMessage(vault, pq))), publicKey, pqSignature
        );
        // Signed by another key.
        bad[2] = _possession(vault, pq, "", 0, 0, "both-slh");
        // The right key on the op context.
        (, bytes memory opSig) =
            _slhSign("owner-slh", lock.OP_CONTEXT(), abi.encodePacked(lock.possessionMessage(vault, pq)));
        bad[3] = abi.encode(bytes(""), publicKey, opSig);
        // The right key on another vault's message.
        bad[4] = _possession(makeAddr("other vault"), pq, "", 0, 0, "owner-slh");
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(vault);
            vm.expectRevert(MortiseQuantumLockV2.InvalidPossession.selector);
            lock.proposeKeys(pq, bad[i]);
        }

        MortiseQuantumLockV2.PqKeys memory hssOnly = _pq("rotated", "");
        vm.prank(vault);
        vm.expectRevert(MortiseQuantumLockV2.InvalidPossession.selector);
        lock.proposeKeys(hssOnly, abi.encode(bytes(""), bytes(""), bytes("")));

        vm.prank(vault);
        lock.proposeKeys(pq, good);
    }

    function test_RevertWhen_PossessionLeafIsReserved() public {
        // A new key proves possession within its first bottom tree; one proved in its reserve would leave no index
        // for ordinary operations.
        MortiseQuantumLockV2.PqKeys memory pq = _pq("agent", "");
        bytes memory reserved = _possession(vault, pq, "agent", 1023, 0, "");
        vm.prank(vault);
        vm.expectRevert(MortiseQuantumLockV2.InvalidPossession.selector);
        lock.proposeKeys(pq, reserved);

        bytes memory first = _possession(vault, pq, "agent", 0, 0, "");
        vm.prank(vault);
        lock.proposeKeys(pq, first);
    }

    function test_RevertWhen_ProposalExpired() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "owner-slh");
        bytes memory possession = _possession(vault, pq, "", 0, 0, "owner-slh");
        vm.prank(vault);
        lock.proposeKeys(pq, possession);
        uint256 expiry = vm.getBlockTimestamp() + 3 days + 14 days;
        vm.warp(expiry + 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLockV2.KeyChangeExpired.selector, expiry));
        lock.executeKeys(vault);
        vm.prank(vault);
        lock.cancelKeys();
    }

    function test_RevertWhen_HssRotatesWhileAChangeIsPending() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("rotated", "");
        bytes memory possession = _possession(vault, pq, "rotated", 0, 7, "");
        vm.prank(vault);
        lock.proposeKeys(pq, possession);
        (bytes16 id, bytes32 qroot) = _quantumKey("rotated");
        vm.prank(vault);
        vm.expectRevert(MortiseQuantumLockV2.KeyChangePending.selector);
        lock.setQuantumKey(id, qroot);

        vm.prank(vault);
        lock.cancelKeys();
        vm.prank(vault);
        lock.setQuantumKey(id, qroot);
    }

    function test_RevertWhen_SignatureHasFewerParts() public {
        PackedUserOperation memory op = _op(vault, _setAgent(makeAddr("a")));
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature =
            abi.encode(_sign(rootPk, ECDSA.toEthSignedMessageHash(h)), _hssSign("owner", 0, 0, abi.encodePacked(h)));
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOpWithRevert.selector, 0, "AA23 reverted", hex"acfdb444"));
    }

    function test_RevertWhen_KeysAreInvalid() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "");
        vm.prank(vault);
        vm.expectRevert(MortiseQuantumLockV2.SameKeys.selector);
        lock.proposeKeys(pq, abi.encode(bytes(""), bytes(""), bytes("")));

        pq = _pq("owner", "owner-slh");
        pq.verifier = makeAddr("no code");
        vm.prank(vault);
        vm.expectRevert(MortiseQuantumLockV2.InvalidKey.selector);
        lock.proposeKeys(pq, abi.encode(bytes(""), bytes(""), bytes("")));

        pq = _pq("", "");
        vm.prank(vault);
        vm.expectRevert(MortiseQuantumLockV2.InvalidKey.selector);
        lock.proposeKeys(pq, abi.encode(bytes(""), bytes(""), bytes("")));
    }

    function test_KeysAreNeverReused() public {
        MortiseQuantumLockV2.PqKeys memory pq = _pq("", "owner-slh");
        vm.startPrank(vault);
        lock.proposeKeys(pq, _possession(vault, pq, "", 0, 0, "owner-slh"));
        vm.warp(vm.getBlockTimestamp() + 3 days);
        lock.executeKeys(vault);

        MortiseQuantumLockV2.PqKeys memory back = _pq("owner", "owner-slh");
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseQuantumLockV2.KeyUsedBefore.selector, keccak256(abi.encodePacked(_id("owner"), _root("owner")))
            )
        );
        lock.proposeKeys(back, abi.encode(bytes(""), bytes(""), bytes("")));

        (bytes16 id, bytes32 qroot) = _quantumKey("rotated");
        vm.expectRevert(MortiseQuantumLockV2.NoHssKey.selector);
        lock.setQuantumKey(id, qroot);

        // Leaving the SLH-DSA key and coming back to it is refused too.
        MortiseQuantumLockV2.PqKeys memory hss = _pq("rotated", "");
        lock.proposeKeys(hss, _possession(vault, hss, "rotated", 0, 0, ""));
        vm.warp(vm.getBlockTimestamp() + 3 days);
        lock.executeKeys(vault);
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseQuantumLockV2.KeyUsedBefore.selector, keccak256(abi.encodePacked(address(slh), pq.keyHash))
            )
        );
        lock.proposeKeys(pq, abi.encode(bytes(""), bytes(""), bytes("")));
        vm.stopPrank();
    }

    function test_CancelByRootAndGuardian() public {
        address guardian = makeAddr("guardian");
        _guard(vault, guardian);
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "owner-slh");
        bytes memory possession = _possession(vault, pq, "", 0, 0, "owner-slh");

        vm.prank(vault);
        lock.proposeKeys(pq, possession);
        vm.prank(vault);
        lock.cancelKeys();
        (,, uint256 readyAt) = lock.pendingKeysOf(vault);
        assertEq(readyAt, 0, "cancelled by the root");

        // The cancelled proof does not come back.
        vm.prank(vault);
        vm.expectRevert(MortiseQuantumLockV2.InvalidPossession.selector);
        lock.proposeKeys(pq, possession);

        possession = _possession(vault, pq, "", 0, 0, "owner-slh");
        vm.prank(vault);
        lock.proposeKeys(pq, possession);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLockV2.NotGuardian.selector, makeAddr("stranger")));
        lock.cancelKeysAsGuardian(vault);
        vm.prank(guardian);
        lock.cancelKeysAsGuardian(vault);

        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLockV2.NoKeyChange.selector, vault));
        lock.executeKeys(vault);
    }

    function test_KeyChangeEndsRecoveryAndApprovals() public {
        address guardian = makeAddr("guardian");
        _guard(vault, guardian);
        bytes memory recovered = _v2Root(makeAddr("new root"), "recovered", "");
        vm.prank(guardian);
        lock.approveRecovery(vault, recovered);
        vm.prank(vault);
        lock.approveDigest(keccak256("d"), true);

        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "owner-slh");
        bytes memory possession = _possession(vault, pq, "", 0, 0, "owner-slh");
        vm.prank(vault);
        lock.proposeKeys(pq, possession);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        lock.executeKeys(vault);

        assertFalse(lock.hasPendingRecovery(vault), "recovery cancelled");
        assertFalse(lock.isDigestApproved(vault, keccak256("d")), "approvals void");
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLockV2.RecoveryNotReady.selector, keccak256(recovered)));
        lock.executeRecovery(vault, recovered);
    }

    function test_RecoveryEndsPendingKeyChange() public {
        address guardian = makeAddr("guardian");
        _guard(vault, guardian);
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "owner-slh");
        bytes memory possession = _possession(vault, pq, "", 0, 0, "owner-slh");
        vm.prank(vault);
        lock.proposeKeys(pq, possession);

        bytes memory recovered = _v2Root(makeAddr("new root"), "", "recovered-slh");
        vm.prank(guardian);
        lock.approveRecovery(vault, recovered);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        lock.executeRecovery(vault, recovered);

        (,, uint256 readyAt) = lock.pendingKeysOf(vault);
        assertEq(readyAt, 0, "pending change ended");
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLockV2.NoKeyChange.selector, vault));
        lock.executeKeys(vault);
        (MortiseQuantumLockV2.PqKeys memory now_,) = lock.pqKeysOf(vault);
        assertEq(now_.keyHash, keccak256(_slhPublicKey("recovered-slh")), "the recovered keys");
        assertEq(now_.lmsRoot, bytes32(0), "no HSS key");
    }

    function test_ScheduledKeyChangeRunsInTheReserve() public {
        SponsorPaymaster sponsor = _timelockOn();
        MortiseQuantumLockV2.PqKeys memory pq = _pq("owner", "owner-slh");
        bytes memory proposal = _propose(pq, _possession(vault, pq, "", 0, 0, "owner-slh"));

        _sponsored(
            _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (_setAgent(makeAddr("a"))))),
            sponsor,
            "owner",
            1023,
            0,
            _aa24()
        );
        _sponsored(
            _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (proposal))),
            sponsor,
            "owner",
            1023,
            0,
            ""
        );
        vm.warp(vm.getBlockTimestamp() + 7 days);
        _sponsored(proposal, sponsor, "owner", 1023, 1, "");
        vm.warp(vm.getBlockTimestamp() + 3 days);
        lock.executeKeys(vault);
        (MortiseQuantumLockV2.PqKeys memory now_,) = lock.pqKeysOf(vault);
        assertEq(now_.keyHash, pq.keyHash, "changed through the timelock");
    }

    /*//////////////////////////////////////////////////////////////
                          SIGNER AND TAINT
    //////////////////////////////////////////////////////////////*/

    function test_SignerAnswersApprovedDigestsOnSlhVault() public {
        address slhOnly = _newVault("", "owner-slh", 2);
        _rootRunsWith(slhOnly, _batch(_signerInstalls(slhOnly)), "", 0, 0, "owner-slh", "");

        bytes32 hash = keccak256("permit");
        bytes memory sig = abi.encodePacked(address(signer));
        (, bytes32 digest) = signer.digestOf(slhOnly, hash, "");
        assertEq(IERC1271VaultV2(slhOnly).isValidSignature(hash, sig), bytes4(0xffffffff), "not approved yet");
        _rootRunsWith(
            slhOnly,
            _lockCall(abi.encodeCall(MortiseQuantumLockV2.approveDigest, (digest, true))),
            "",
            0,
            0,
            "owner-slh",
            ""
        );
        assertEq(IERC1271VaultV2(slhOnly).isValidSignature(hash, sig), bytes4(0x1626ba7e), "approved");
        assertFalse(lock.isTainted(slhOnly), "the signer is in the set");
    }

    function test_RemovingTheLockTaintsTheVault() public {
        vm.prank(vault);
        lock.onUninstall("");
        assertTrue(lock.isTainted(vault), "marked when the lock goes");
        assertFalse(lock.isInitialized(vault), "no root");
    }

    function test_SubVaultModuleAsAChildTaints() public {
        address parent = _newVault("recovered", "", 4);
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(
            vault,
            0,
            abi.encodeCall(
                IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), abi.encode(parent))
            )
        );
        calls[1] = Execution(
            vault,
            0,
            abi.encodeCall(
                IERC7579Account.uninstallModule, (MODULE_TYPE_EXECUTOR, address(subVaults), abi.encode(SENTINEL, ""))
            )
        );
        _rootRunsBatch(vault, calls, "owner", 0, 0);
        assertTrue(lock.isTainted(vault), "the vault is marked");
    }
}
