// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ECDSA} from "solady/utils/ECDSA.sol";
import {
    ModeLib,
    ModeCode,
    CallType,
    ExecType,
    ModeSelector,
    ModePayload,
    CALLTYPE_STATIC
} from "erc7579/lib/ModeLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {
    IExecutor,
    MODULE_TYPE_VALIDATOR,
    MODULE_TYPE_EXECUTOR,
    MODULE_TYPE_FALLBACK,
    MODULE_TYPE_HOOK
} from "erc7579/interfaces/IERC7579Module.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {SponsorPaymaster} from "./SponsorPaymaster.sol";
import {QuantumLockBase, IERC1271Vault} from "./QuantumLockBase.sol";

/// @notice Writes a Safe 1.4.1 owner entry (mapping at slot 2) or module entry (slot 1) without linking it into
/// its list, so no getter shows it.
contract HiddenOwnerPlanter {
    function plant(address owner) external {
        assembly ("memory-safe") {
            mstore(0, owner)
            mstore(32, 2)
            sstore(keccak256(0, 64), 1)
        }
    }

    function plantModule(address module) external {
        assembly ("memory-safe") {
            mstore(0, module)
            mstore(32, 1)
            sstore(keccak256(0, 64), 1)
        }
    }
}

interface ISafeModules {
    function enableModule(address module) external;
    function disableModule(address prevModule, address module) external;
    function isModuleEnabled(address module) external view returns (bool);
    function execTransactionFromModule(address to, uint256 value, bytes calldata data, uint8 operation)
        external
        returns (bool);
}

/// @notice An executor that runs a DELEGATECALL on the vault, installed and removed in the same root operation.
contract DelegatingExecutor is IExecutor {
    function onInstall(bytes calldata) external {}
    function onUninstall(bytes calldata) external {}

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_EXECUTOR;
    }

    function isInitialized(address) external pure returns (bool) {
        return true;
    }

    function run(address vault, address target, bytes calldata data) external {
        ModeCode delegate = ModeLib.encode(
            CallType.wrap(0xFF), ExecType.wrap(0x00), ModeSelector.wrap(bytes4(0)), ModePayload.wrap(bytes22(0))
        );
        IERC7579Account(vault).executeFromExecutor(delegate, abi.encodePacked(target, data));
    }
}

/// @notice The quantum lock's own rules: both signatures, the leaf index, rotation, recovery, approved digests,
/// paymaster-only mode, refused root operations and the taint mark.
contract MortiseQuantumLockTest is QuantumLockBase {
    function test_TestSignerMatchesReference() public view {
        bytes memory message = vm.parseJsonBytes(quantumJson, ".sample.message");
        bytes memory expected = vm.parseJsonBytes(quantumJson, ".sample.signature");
        assertEq(_hssSign("owner", 1, 7, message), expected, "Solidity signer equals tools/lms/lms.py");
    }

    function test_BornLockedVaultRunsHybridOps() public {
        assertFalse(lock.isTainted(vault), "born untainted");
        address agent = makeAddr("agent");
        _rootRuns(vault, _setAgent(agent), "owner", 0, 0);
        assertTrue(gate.isAgent(vault, agent), "agent set");
        (,, uint256 next) = lock.quantumKeyOf(vault);
        assertEq(next, 1, "index spent");
        assertEq(
            lock.hssPublicKey(vault),
            abi.encodePacked(uint32(2), uint32(6), uint32(3), _id("owner"), _root("owner")),
            "RFC 8554 public key"
        );
    }

    function test_RevertWhen_EitherSignatureIsWrong() public {
        bytes memory callData = _setAgent(makeAddr("agent"));
        (, uint256 intruderPk) = makeAddrAndKey("intruder");

        PackedUserOperation memory op = _op(vault, callData);
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        bytes memory keys = _sign(rootPk, ECDSA.toEthSignedMessageHash(h));
        bytes memory hss = _hssSign("owner", 0, 0, abi.encodePacked(h));

        op.signature = keys;
        _handle(op, _aa24());
        op.signature = bytes.concat(hss, _sign(intruderPk, ECDSA.toEthSignedMessageHash(h)));
        _handle(op, _aa24());
        op.signature = bytes.concat(_hssSign("owner", 0, 0, abi.encodePacked(keccak256("other"))), keys);
        _handle(op, _aa24());
        op.signature = bytes.concat(_hssSign("rotated", 0, 0, abi.encodePacked(h)), keys);
        _handle(op, _aa24());
        op.signature = bytes.concat(hss, keys);
        _handle(op, "");
    }

    function test_IndexOnlyGoesUp() public {
        _rootRuns(vault, _setAgent(makeAddr("a")), "owner", 0, 5);
        _rootFails(vault, _setAgent(makeAddr("b")), "owner", 0, 5);
        _rootFails(vault, _setAgent(makeAddr("c")), "owner", 0, 3);
        _rootRuns(vault, _setAgent(makeAddr("d")), "owner", 1, 0);
        (,, uint256 next) = lock.quantumKeyOf(vault);
        assertEq(next, 1025, "next index");
    }

    function test_FailedCallStillSpendsIndex() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("owner");
        // Installing the current key again fails in execution, after validation took the index.
        _rootRuns(
            vault, _single(address(lock), abi.encodeCall(MortiseQuantumLock.setQuantumKey, (id, qroot))), "owner", 0, 9
        );
        (bytes16 nowId,, uint256 next) = lock.quantumKeyOf(vault);
        assertEq(nowId, id, "key unchanged");
        assertEq(next, 10, "index spent by the failed call");
        _rootFails(vault, _setAgent(makeAddr("a")), "owner", 0, 9);
    }

    function test_ReservedIndicesOnlyRotate() public {
        _rootFails(vault, _setAgent(makeAddr("a")), "owner", 1023, 0);
        (bytes16 id, bytes32 qroot) = _quantumKey("rotated");
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setQuantumKey, (id, qroot))),
            "owner",
            1023,
            0
        );
        (bytes16 nowId, bytes32 nowRoot, uint256 next) = lock.quantumKeyOf(vault);
        assertEq(nowId, id, "rotated id");
        assertEq(nowRoot, qroot, "rotated root");
        assertEq(next, 0, "new key starts at zero");
        _rootFails(vault, _setAgent(makeAddr("b")), "owner", 1, 0);
        _rootRuns(vault, _setAgent(makeAddr("c")), "rotated", 0, 0);
        assertTrue(lock.isKeyUsed(vault, _id("owner"), _root("owner")), "old key stays used");
    }

    function test_MigrateEcdsaVaultInOneOperation() public {
        address old = _migrateToLock();
        (MortiseQuantumLock.Member[] memory members,) = lock.rootOf(old);
        assertEq(members[0].signer, root, "the lock holds the root");
        assertFalse(IERC7579Account(old).isModuleInstalled(MODULE_TYPE_VALIDATOR, address(oldValidator), ""), "gone");

        PackedUserOperation memory op = _opWith(old, address(oldValidator), _setAgent(makeAddr("a")));
        op.signature = _sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        _handle(op, _aa24());
        _rootRuns(old, _setAgent(makeAddr("b")), "owner", 0, 0);
    }

    function test_RevertWhen_RootOperationDelegatecalls() public {
        HiddenOwnerPlanter planter = new HiddenOwnerPlanter();
        bytes memory plant = abi.encodeCall(HiddenOwnerPlanter.plant, (makeAddr("hidden")));
        ModeCode delegate = ModeLib.encode(
            CallType.wrap(0xFF), ExecType.wrap(0x00), ModeSelector.wrap(bytes4(0)), ModePayload.wrap(bytes22(0))
        );
        bytes memory direct = abi.encodePacked(address(planter), plant);
        _rootFails(vault, abi.encodeCall(IERC7579Account.execute, (delegate, direct)), "owner", 0, 0);

        // The same through a call back into the vault's execute, alone or inside a batch.
        bytes memory nested = abi.encodeCall(IERC7579Account.execute, (delegate, direct));
        _rootFails(vault, _single(vault, nested), "owner", 0, 0);
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (makeAddr("a"), 1)));
        calls[1] = Execution(vault, 0, nested);
        _rootFails(vault, _batch(calls), "owner", 0, 0);

        // And through Safe7579 called directly, which would trust a sender the vault appends to the calldata.
        calls[1] = Execution(SAFE7579, 0, abi.encodePacked(nested, vault));
        _rootFails(vault, _batch(calls), "owner", 0, 0);

        _rootRuns(vault, _setAgent(makeAddr("b")), "owner", 0, 0);
    }

    function test_SafeSelfCallsTaintTheVault() public {
        HiddenOwnerPlanter planter = new HiddenOwnerPlanter();
        address hidden = makeAddr("hidden module");
        Execution[] memory calls = new Execution[](3);
        calls[0] = Execution(vault, 0, abi.encodeCall(ISafeModules.enableModule, (vault)));
        calls[1] = Execution(
            vault,
            0,
            abi.encodeCall(
                ISafeModules.execTransactionFromModule,
                (address(planter), 0, abi.encodeCall(HiddenOwnerPlanter.plantModule, (hidden)), uint8(1))
            )
        );
        calls[2] = Execution(vault, 0, abi.encodeCall(ISafeModules.disableModule, (SENTINEL, vault)));
        _rootRunsBatch(vault, calls, "owner", 0, 0);
        assertTrue(ISafeModules(vault).isModuleEnabled(hidden), "a module no getter lists");
        assertTrue(lock.isTainted(vault), "the vault is marked");

        // The mark is for good: rotating both keys does not clear it.
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setRootKey, (_lockRoot(root, "rotated")))),
            "owner",
            0,
            1
        );
        assertTrue(lock.isTainted(vault), "still marked");
    }

    function test_ForeignModulesTaintTheVault() public {
        HiddenOwnerPlanter planter = new HiddenOwnerPlanter();
        DelegatingExecutor executor = new DelegatingExecutor();
        Execution[] memory calls = new Execution[](3);
        calls[0] = Execution(
            vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(executor), ""))
        );
        calls[1] = Execution(
            address(executor),
            0,
            abi.encodeCall(
                DelegatingExecutor.run,
                (vault, address(planter), abi.encodeCall(HiddenOwnerPlanter.plantModule, (makeAddr("hidden"))))
            )
        );
        calls[2] = Execution(
            vault,
            0,
            abi.encodeCall(
                IERC7579Account.uninstallModule, (MODULE_TYPE_EXECUTOR, address(executor), abi.encode(SENTINEL, ""))
            )
        );
        _rootRunsBatch(vault, calls, "owner", 0, 0);
        assertFalse(IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(executor), ""), "gone");
        assertTrue(lock.isTainted(vault), "the vault is marked");
    }

    function test_TheLockModuleSetDoesNotTaint() public {
        _rootRunsBatch(vault, _signerInstalls(vault), "owner", 0, 0);
        _rootRuns(
            vault,
            _single(
                vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
            ),
            "owner",
            0,
            1
        );
        _rootRuns(
            vault,
            _single(
                vault,
                abi.encodeCall(
                    IERC7579Account.uninstallModule,
                    (MODULE_TYPE_EXECUTOR, address(subVaults), abi.encode(SENTINEL, ""))
                )
            ),
            "owner",
            0,
            2
        );
        assertFalse(lock.isTainted(vault), "the signer, the sub-vault module and removals are in the set");

        // The signer as fallback for anything but its ERC-5267 domain is outside the set.
        _rootRuns(
            vault,
            _single(
                vault,
                abi.encodeCall(
                    IERC7579Account.installModule,
                    (MODULE_TYPE_FALLBACK, address(signer), abi.encode(bytes4(0x20c13b0b), CALLTYPE_STATIC, bytes("")))
                )
            ),
            "owner",
            0,
            3
        );
        assertTrue(lock.isTainted(vault), "another fallback selector");
    }

    function test_RemovingTheLockTaintsTheVault() public {
        vm.prank(vault);
        lock.onUninstall("");
        assertTrue(lock.isTainted(vault), "marked when the lock goes");
    }

    function test_RealUninstallTaintsTheVault() public {
        // A second validator keeps the vault usable, then the lock removes itself through Safe7579. Validators are
        // listed newest first, so the lock comes right after the signer.
        _rootRuns(
            vault,
            _single(vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(signer), ""))),
            "owner",
            0,
            0
        );
        _rootRuns(
            vault,
            _single(
                vault,
                abi.encodeCall(
                    IERC7579Account.uninstallModule,
                    (MODULE_TYPE_VALIDATOR, address(lock), abi.encode(address(signer), ""))
                )
            ),
            "owner",
            0,
            1
        );
        assertFalse(lock.isInitialized(vault), "the lock is gone");
        assertTrue(lock.isTainted(vault), "and the vault is marked");
    }

    function test_DirectModuleLifecycleCallsTaint() public {
        // The sub-vault manager installed as a parent, then its onInstall called directly to name a parent: the
        // parent could then make the vault call the lock, so the vault is marked even though Safe7579 never saw it.
        address parent = factory.createVault(_lockRoot(root, "recovered"), 4);
        Execution[] memory calls = new Execution[](3);
        calls[0] = Execution(
            vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
        );
        calls[1] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onUninstall, ("")));
        calls[2] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onInstall, (abi.encode(parent))));
        _rootRunsBatch(vault, calls, "owner", 0, 0);
        assertEq(subVaults.parentOf(vault), parent, "a parent named behind Safe7579's back");
        assertTrue(lock.isTainted(vault), "the vault is marked");
    }

    function test_LoneModuleOnInstallTaints() public {
        _rootRuns(
            vault,
            _single(address(subVaults), abi.encodeCall(MortiseSubVaults.onInstall, (abi.encode(makeAddr("p"))))),
            "owner",
            0,
            0
        );
        assertTrue(lock.isTainted(vault), "a lone direct onInstall marks the vault");
    }

    function test_SubVaultModuleAsAChildTaints() public {
        // As a parent the module is in the lock's set; as a child it would let the parent make the vault call the
        // lock, so even installed and removed in one operation it marks the vault.
        address parent = factory.createVault(_lockRoot(root, "recovered"), 4);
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
        assertEq(subVaults.parentOf(vault), address(0), "no parent left");
        assertTrue(lock.isTainted(vault), "the vault is marked");
    }

    function test_KeyChangesVoidApprovals() public {
        bytes32 digest = keccak256("permit");
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.approveDigest, (digest, true))),
            "owner",
            0,
            0
        );
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setRootKey, (_lockRoot(root, "rotated")))),
            "owner",
            0,
            1
        );
        assertFalse(lock.isDigestApproved(vault, digest), "voided by a root change");

        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.approveDigest, (digest, true))),
            "rotated",
            0,
            0
        );
        (bytes16 id, bytes32 qroot) = _quantumKey("recovered");
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setQuantumKey, (id, qroot))),
            "rotated",
            0,
            1
        );
        assertFalse(lock.isDigestApproved(vault, digest), "voided by a quantum key change");
    }

    function test_InstallUnderAHookKeepsPaymasterOnly() public {
        SponsorPaymaster sponsor = _timelockOn();
        sponsor;
        vm.prank(vault);
        lock.onUninstall("");
        vm.prank(vault);
        lock.onInstall(_lockRoot(root, "rotated"));
        assertTrue(lock.isPaymasterOnly(vault), "paymaster-only while the timelock is on");
    }

    function test_ScheduledRotationRunsInTheReserve() public {
        assertEq(bytes4(keccak256("schedule(bytes)")), MortiseTimelock.schedule.selector, "schedule selector");
        SponsorPaymaster sponsor = _timelockOn();
        (bytes16 id, bytes32 qroot) = _quantumKey("rotated");
        bytes memory rotation = _single(address(lock), abi.encodeCall(MortiseQuantumLock.setQuantumKey, (id, qroot)));

        // In the reserve, only a schedule of a rotation is accepted.
        _sponsored(
            _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (_setAgent(makeAddr("a"))))),
            sponsor,
            "owner",
            1023,
            0,
            _aa24()
        );
        _sponsored(
            _single(address(timelock), abi.encodeCall(MortiseTimelock.schedule, (rotation))),
            sponsor,
            "owner",
            1023,
            0,
            ""
        );
        vm.warp(block.timestamp + 7 days);
        _sponsored(rotation, sponsor, "owner", 1023, 1, "");
        (bytes16 nowId,, uint256 next) = lock.quantumKeyOf(vault);
        assertEq(nowId, id, "rotated through the timelock");
        assertEq(next, 0, "fresh key");
    }

    function test_SignerAnswersOnlyApprovedDigests() public {
        _rootRunsBatch(vault, _signerInstalls(vault), "owner", 0, 0);

        bytes32 hash = keccak256("permit");
        bytes memory sig = abi.encodePacked(address(signer));
        (, bytes32 digest) = signer.digestOf(vault, hash, "");
        assertEq(IERC1271Vault(vault).isValidSignature(hash, sig), bytes4(0xffffffff), "not approved yet");

        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.approveDigest, (digest, true))),
            "owner",
            0,
            1
        );
        assertEq(IERC1271Vault(vault).isValidSignature(hash, sig), bytes4(0x1626ba7e), "approved");

        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.approveDigest, (digest, false))),
            "owner",
            0,
            2
        );
        assertEq(IERC1271Vault(vault).isValidSignature(hash, sig), bytes4(0xffffffff), "withdrawn");
    }

    function test_RecoveryReplacesBothKeysAndVoidsApprovals() public {
        address guardian = makeAddr("guardian");
        address[] memory guardians = new address[](1);
        guardians[0] = guardian;
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            0
        );
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.approveDigest, (keccak256("d"), true))),
            "owner",
            0,
            1
        );

        (address newRoot, uint256 newPk) = makeAddrAndKey("new root");
        bytes memory recovered = _lockRoot(newRoot, "recovered");
        vm.prank(guardian);
        lock.approveRecovery(vault, recovered);
        vm.warp(block.timestamp + 7 days);
        lock.executeRecovery(vault, recovered);

        assertFalse(lock.isDigestApproved(vault, keccak256("d")), "approvals void");
        _rootFails(vault, _setAgent(makeAddr("a")), "owner", 0, 2);

        PackedUserOperation memory op = _op(vault, _setAgent(makeAddr("b")));
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature = bytes.concat(
            _hssSign("recovered", 0, 0, abi.encodePacked(h)), _sign(newPk, ECDSA.toEthSignedMessageHash(h))
        );
        _handle(op, "");
        assertTrue(gate.isAgent(vault, makeAddr("b")), "new root works");

        // A recovery back to a key the vault held before is refused when applied.
        bytes memory back = _lockRoot(newRoot, "owner");
        vm.prank(guardian);
        lock.approveRecovery(vault, back);
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                MortiseQuantumLock.KeyUsedBefore.selector, keccak256(abi.encodePacked(_id("owner"), _root("owner")))
            )
        );
        lock.executeRecovery(vault, back);
    }

    function test_TimelockInstallsOnTheLock() public {
        SponsorPaymaster sponsor = new SponsorPaymaster(vault);
        ENTRY_POINT.depositTo{value: 5 ether}(address(sponsor));
        _rootRuns(
            vault, _single(address(lock), abi.encodeCall(MortiseQuantumLock.setPaymasterOnly, (true))), "owner", 0, 0
        );

        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(
            vault,
            0,
            abi.encodeCall(
                IERC7579Account.installModule,
                (MODULE_TYPE_HOOK, address(timelock), abi.encode(uint32(7 days), new address[](0)))
            )
        );
        PackedUserOperation memory op = _op(vault, _batch(calls));
        op.paymasterAndData = abi.encodePacked(address(sponsor), uint128(200_000), uint128(50_000));
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature =
            bytes.concat(_hssSign("owner", 0, 1, abi.encodePacked(h)), _sign(rootPk, ECDSA.toEthSignedMessageHash(h)));
        _handle(op, "");
        assertTrue(IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_HOOK, address(timelock), ""), "timelock on");
    }

    function _subVaultsCleanup(bytes memory installData) internal view returns (Execution[] memory calls) {
        calls = new Execution[](2);
        calls[0] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onUninstall, ("")));
        calls[1] = Execution(
            vault,
            0,
            abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), installData))
        );
    }

    function test_CleanupThenInstallDoesNotTaint() public {
        // What an agent with a loose adapter could make the vault do while the module is not installed. Without
        // the cleanup the module could never be installed, and a lone direct onUninstall marks the vault.
        vm.prank(vault);
        subVaults.onInstall(abi.encode(makeAddr("someone")));
        _rootRunsBatch(vault, _subVaultsCleanup(""), "owner", 0, 0);
        assertTrue(IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(subVaults), ""), "installed");
        assertTrue(subVaults.isParent(vault), "as a parent");
        assertEq(subVaults.parentOf(vault), address(0), "the named parent is gone");
        assertFalse(lock.isTainted(vault), "not marked");
    }

    function test_CleanupOfAnInstalledModuleReverts() public {
        // Safe7579 refuses to install a module twice, so the pair cannot hide a direct onUninstall.
        _rootRuns(
            vault,
            _single(
                vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
            ),
            "owner",
            0,
            0
        );
        _rootRunsBatch(vault, _subVaultsCleanup(""), "owner", 0, 1);
        assertTrue(subVaults.isParent(vault), "the direct onUninstall was undone");
        assertTrue(
            IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(subVaults), ""), "still installed"
        );
        assertFalse(lock.isTainted(vault), "not marked");
    }

    function test_CleanupOutsideTheRuleTaints() public {
        vm.prank(vault);
        subVaults.onInstall(abi.encode(makeAddr("someone")));
        ModeCode tryBatch = ModeLib.encode(
            CallType.wrap(0x01), ExecType.wrap(0x01), ModeSelector.wrap(bytes4(0)), ModePayload.wrap(bytes22(0))
        );
        bytes memory callData =
            abi.encodeCall(IERC7579Account.execute, (tryBatch, ExecutionLib.encodeBatch(_subVaultsCleanup(""))));
        _rootRuns(vault, callData, "owner", 0, 0);
        assertTrue(lock.isTainted(vault), "a batch that does not revert as a whole");

        address other = factory.createVault(_lockRoot(root, "recovered"), 7);
        vm.deal(other, 1 ether);
        vm.prank(other);
        subVaults.onInstall(abi.encode(makeAddr("someone")));
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onUninstall, ("")));
        calls[1] = Execution(
            other,
            0,
            abi.encodeCall(
                IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), abi.encode(makeAddr("p")))
            )
        );
        _rootRunsBatch(other, calls, "recovered", 0, 0);
        assertTrue(lock.isTainted(other), "an install outside the set");

        address third = factory.createVault(_lockRoot(root, "recovered"), 8);
        vm.deal(third, 1 ether);
        calls[1] = Execution(
            third, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(signer), ""))
        );
        _rootRunsBatch(third, calls, "recovered", 0, 0);
        assertTrue(lock.isTainted(third), "an install of another module");
    }

    function test_TimelockCleanupThenInstallDoesNotTaint() public {
        SponsorPaymaster sponsor = new SponsorPaymaster(vault);
        ENTRY_POINT.depositTo{value: 5 ether}(address(sponsor));
        _rootRuns(
            vault, _single(address(lock), abi.encodeCall(MortiseQuantumLock.setPaymasterOnly, (true))), "owner", 0, 0
        );
        bytes memory init = abi.encode(uint32(7 days), new address[](0));
        vm.prank(vault);
        timelock.onInstall(init);

        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(address(timelock), 0, abi.encodeCall(MortiseTimelock.onUninstall, ("")));
        calls[1] = Execution(
            vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_HOOK, address(timelock), init))
        );
        PackedUserOperation memory op = _op(vault, _batch(calls));
        op.paymasterAndData = abi.encodePacked(address(sponsor), uint128(200_000), uint128(50_000));
        bytes32 h = ENTRY_POINT.getUserOpHash(op);
        op.signature =
            bytes.concat(_hssSign("owner", 0, 1, abi.encodePacked(h)), _sign(rootPk, ECDSA.toEthSignedMessageHash(h)));
        _handle(op, "");
        assertTrue(IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_HOOK, address(timelock), ""), "timelock on");
        assertFalse(lock.isTainted(vault), "not marked");
    }

    function test_RevertWhen_LockIsNotInstalled() public {
        // A sub-vault has no validator; its agent could otherwise give it a root through the lock.
        _rootRuns(
            vault,
            _single(
                vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
            ),
            "owner",
            0,
            0
        );
        address child = subVaults.createSubVault(vault, 1);
        vm.prank(child);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumLock.NotInstalled.selector, child));
        lock.onInstall(_lockRoot(root, "agent"));
        assertFalse(lock.isInitialized(child), "no root");
    }
}
