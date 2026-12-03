// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {IExecutor, MODULE_TYPE_VALIDATOR, MODULE_TYPE_EXECUTOR} from "erc7579/interfaces/IERC7579Module.sol";
import {SAFE7579} from "../src/interfaces/ISafe.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseQuantumCheck} from "../src/MortiseQuantumCheck.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {Roots} from "./Roots.sol";
import {QuantumLockBase, IERC1271Vault} from "./QuantumLockBase.sol";

interface ISafeOwners {
    function addOwnerWithThreshold(address owner, uint256 threshold) external;
}

interface ISafeFallback {
    function setFallbackHandler(address handler) external;
}

/// @notice A contract that answers every getter the check reads as a locked vault would, run by one ECDSA key.
contract FakeVault {
    address internal immutable OWNER;
    address internal immutable LOCK;

    constructor(address lock) {
        OWNER = msg.sender;
        LOCK = lock;
    }

    function masterCopy() external pure returns (address) {
        return 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    }

    function getStorageAt(uint256, uint256) external pure returns (bytes memory) {
        return abi.encode(SAFE7579);
    }

    function getOwners() external pure returns (address[] memory owners) {
        owners = new address[](1);
        owners[0] = address(uint160(uint256(keccak256("Mortise sealed Safe owner"))));
    }

    function getModulesPaginated(address, uint256) external pure returns (address[] memory modules, address) {
        modules = new address[](1);
        modules[0] = SAFE7579;
        return (modules, address(1));
    }

    function getValidatorsPaginated(address, uint256) external view returns (address[] memory validators, address) {
        validators = new address[](1);
        validators[0] = LOCK;
        return (validators, address(1));
    }

    function getExecutorsPaginated(address, uint256) external pure returns (address[] memory executors, address) {
        return (executors, address(1));
    }

    function getPrevalidationHook(uint256) external pure returns (address) {
        return address(0);
    }

    function getActiveHook() external pure returns (address) {
        return address(0);
    }

    function isModuleInstalled(uint256, address, bytes calldata) external pure returns (bool) {
        return true;
    }

    function run(address target, bytes calldata data) external {
        require(msg.sender == OWNER, "owner");
        (bool ok,) = target.call(data);
        require(ok, "call");
    }
}

/// @notice A Safe fallback handler that answers the check's Safe7579 getters as a locked vault would, and accepts
/// every ERC-1271 message.
contract FakeHandler {
    address internal immutable LOCK;
    address internal immutable GATE;

    constructor(address lock, address gate) {
        LOCK = lock;
        GATE = gate;
    }

    function getValidatorsPaginated(address, uint256) external view returns (address[] memory validators, address) {
        validators = new address[](1);
        validators[0] = LOCK;
        return (validators, address(1));
    }

    function getExecutorsPaginated(address, uint256) external view returns (address[] memory executors, address) {
        executors = new address[](1);
        executors[0] = GATE;
        return (executors, address(1));
    }

    function getPrevalidationHook(uint256) external pure returns (address) {
        return address(0);
    }

    function isValidSignature(bytes32, bytes calldata) external pure returns (bytes4) {
        return 0x1626ba7e;
    }
}

/// @notice An executor module with no rules, standing for any third-party executor an owner might plug in.
contract LooseExecutor is IExecutor {
    function onInstall(bytes calldata) external {}
    function onUninstall(bytes calldata) external {}

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_EXECUTOR;
    }

    function isInitialized(address) external pure returns (bool) {
        return true;
    }
}

/// @notice MortiseQuantumCheck.isLocked on real vaults: what it reports locked and every case it must refuse.
contract MortiseQuantumCheckTest is QuantumLockBase {
    MortiseQuantumCheck internal check;

    function setUp() public override {
        super.setUp();
        check = new MortiseQuantumCheck(address(lock), address(factory));
    }

    function test_CheckReportsAVaultBornLocked() public view {
        assertTrue(check.isLocked(vault), "locked from birth");
    }

    function test_CheckDoesNotVouchForAMigratedVault() public {
        address old = oldFactory.createVault(Roots.ecdsa(makeAddr("other ecdsa root")), 3);
        assertFalse(check.isLocked(old), "an ECDSA vault is not locked");
        old = _migrateToLock();
        // The lock guards every operation from now on, but a vault that had an ECDSA root may hold Safe entries
        // no check can see, so only vaults born locked are reported locked.
        assertFalse(check.isLocked(old), "the past of a migrated vault is not vouched for");
    }

    function test_CheckKeepsTheLockModulesLocked() public {
        _rootRunsBatch(vault, _signerInstalls(vault), "owner", 0, 0);
        assertTrue(check.isLocked(vault), "the signer keeps the lock");
        _rootRuns(
            vault,
            _single(
                vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
            ),
            "owner",
            0,
            1
        );
        assertTrue(check.isLocked(vault), "the sub-vault module as a parent keeps the lock");
    }

    function test_CheckKeepsTheTimelockLocked() public {
        _timelockOn();
        assertTrue(check.isLocked(vault), "the lock's timelock keeps the lock");
    }

    function test_CheckRefusesAVaultThatNamedAParentDirectly() public {
        // A parent named by calling the sub-vault manager directly, then removed again: nothing is left to see,
        // but the parent could have made the vault call the lock meanwhile.
        address parent = factory.createVault(_lockRoot(root, "recovered"), 4);
        Execution[] memory calls = new Execution[](3);
        calls[0] = Execution(
            vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
        );
        calls[1] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onUninstall, ("")));
        calls[2] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onInstall, (abi.encode(parent))));
        _rootRunsBatch(vault, calls, "owner", 0, 0);
        calls = new Execution[](2);
        calls[0] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onUninstall, ("")));
        calls[1] = Execution(address(subVaults), 0, abi.encodeCall(MortiseSubVaults.onInstall, ("")));
        _rootRunsBatch(vault, calls, "owner", 0, 1);
        assertEq(subVaults.parentOf(vault), address(0), "no parent left");
        assertFalse(check.isLocked(vault), "not locked: the vault is marked");
    }

    function test_CheckRefusesASubVaultGuardian() public {
        // A sub-vault's Gate does not refuse the lock as a target, so an agent of the sub-vault could approve a
        // recovery of this vault: a sub-vault is never a guardian of a locked vault.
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
        assertTrue(check.isLocked(child), "the sub-vault itself is locked");
        address[] memory guardians = new address[](1);
        guardians[0] = child;
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            1
        );
        assertFalse(lock.isTainted(vault), "nothing marked");
        assertFalse(check.isLocked(vault), "a sub-vault guardian");
    }

    function test_CheckIgnoresAParentNamedWithoutTheModule() public {
        // What an agent with a loose adapter could make the vault do: name a parent in the sub-vault manager while
        // the module is not installed. That parent commands nothing, and the module cannot be installed after it.
        vm.prank(vault);
        subVaults.onInstall(abi.encode(makeAddr("someone")));
        assertTrue(check.isLocked(vault), "still locked");
        _rootRuns(
            vault,
            _single(
                vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), ""))
            ),
            "owner",
            0,
            0
        );
        assertFalse(
            IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(subVaults), ""),
            "cannot be installed"
        );
        assertTrue(check.isLocked(vault), "and still locked");
    }

    function test_CheckRefusesATaintedVault() public {
        // A third-party executor installed and removed in one operation leaves nothing listed, but may have acted.
        address loose = address(new LooseExecutor());
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(vault, 0, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, loose, "")));
        calls[1] = Execution(
            vault,
            0,
            abi.encodeCall(IERC7579Account.uninstallModule, (MODULE_TYPE_EXECUTOR, loose, abi.encode(SENTINEL, "")))
        );
        _rootRunsBatch(vault, calls, "owner", 0, 0);
        assertFalse(IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_EXECUTOR, loose, ""), "nothing listed");
        assertTrue(lock.isTainted(vault), "marked");
        assertFalse(check.isLocked(vault), "a tainted vault");
    }

    function test_CheckRefusesAnOldValidator() public {
        _rootRuns(
            vault,
            _single(
                vault,
                abi.encodeCall(
                    IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, address(oldValidator), Roots.ecdsa(root))
                )
            ),
            "owner",
            0,
            0
        );
        assertFalse(check.isLocked(vault), "an ECDSA door is open");
    }

    function test_CheckRefusesAnotherExecutor() public {
        address loose = address(new LooseExecutor());
        _rootRuns(
            vault,
            _single(vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, loose, ""))),
            "owner",
            0,
            0
        );
        assertFalse(check.isLocked(vault), "a third-party executor");
    }

    function test_CheckRefusesASafeOwner() public {
        _rootRuns(
            vault,
            _single(vault, abi.encodeCall(ISafeOwners.addOwnerWithThreshold, (makeAddr("owner2"), 1))),
            "owner",
            0,
            0
        );
        assertFalse(check.isLocked(vault), "a Safe owner key");
    }

    function test_CheckFollowsGuardians() public {
        address[] memory guardians = new address[](1);
        guardians[0] = makeAddr("guardian");
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            0
        );
        assertFalse(check.isLocked(vault), "an ECDSA guardian");

        (address other,) = makeAddrAndKey("other root");
        guardians[0] = factory.createVault(_lockRoot(other, "recovered"), 9);
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            1
        );
        assertTrue(check.isLocked(vault), "a locked guardian vault");
    }

    function test_CheckRefusesAFakeGuardian() public {
        (address eoa,) = makeAddrAndKey("fake guardian key");
        vm.prank(eoa);
        FakeVault fake = new FakeVault(address(lock));
        vm.prank(eoa);
        fake.run(address(lock), abi.encodeCall(MortiseQuantumLock.onInstall, (_lockRoot(eoa, "agent"))));
        address[] memory guardians = new address[](1);
        guardians[0] = address(fake);
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            0
        );
        assertFalse(check.isLocked(address(fake)), "a contract that only answers like a vault");
        assertFalse(check.isLocked(vault), "a guardian run by an ECDSA key");
    }

    function test_CheckRefusesAVaultWithAParent() public {
        address parent = factory.createVault(_lockRoot(root, "recovered"), 4);
        _rootRuns(
            vault,
            _single(
                vault,
                abi.encodeCall(
                    IERC7579Account.installModule, (MODULE_TYPE_EXECUTOR, address(subVaults), abi.encode(parent))
                )
            ),
            "owner",
            0,
            0
        );
        assertEq(subVaults.parentOf(vault), parent, "commanded by a parent");
        assertFalse(check.isLocked(vault), "a rooted vault with a parent");
    }

    function test_CheckRefusesAnotherFallbackHandler() public {
        FakeHandler handler = new FakeHandler(address(lock), address(gate));
        _rootRuns(
            vault, _single(vault, abi.encodeCall(ISafeFallback.setFallbackHandler, (address(handler)))), "owner", 0, 0
        );
        assertEq(IERC1271Vault(vault).isValidSignature(keccak256("anything"), ""), bytes4(0x1626ba7e), "a message door");
        assertFalse(check.isLocked(vault), "a fallback handler other than Safe7579");
    }

    function test_CheckFollowsSubVaults() public {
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
        assertTrue(check.isLocked(vault), "a parent stays locked");
        assertTrue(check.isLocked(child), "a sub-vault of a locked vault");
        address ecdsaParent = oldFactory.createVault(Roots.ecdsa(root), 5);
        assertFalse(check.isLocked(subVaults.createSubVault(ecdsaParent, 1)), "a sub-vault of an ECDSA vault");
    }

    function test_CheckAcceptsGuardiansThatNameEachOther() public {
        (address other, uint256 otherPk) = makeAddrAndKey("other root");
        address peer = factory.createVault(_lockRoot(other, "recovered"), 9);
        vm.deal(peer, 1 ether);
        address[] memory guardians = new address[](1);
        guardians[0] = peer;
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            0
        );
        guardians[0] = vault;
        _handle(
            _hybridWith(
                peer,
                _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
                "recovered",
                0,
                0,
                otherPk
            ),
            ""
        );
        assertTrue(check.isLocked(vault), "locked with a guardian that guards it back");
        assertTrue(check.isLocked(peer), "and the other way round");
    }

    function test_CheckRefusesAVaultWithAPendingRecovery() public {
        (address gRoot, uint256 gPk) = makeAddrAndKey("guardian root");
        address g = factory.createVault(_lockRoot(gRoot, "recovered"), 41);
        vm.deal(g, 1 ether);
        address[] memory guardians = new address[](1);
        guardians[0] = g;
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            0
        );
        assertTrue(check.isLocked(vault), "locked");
        bytes memory newRoot = _lockRoot(gRoot, "rotated");
        _handle(
            _hybridWith(
                g,
                _single(address(lock), abi.encodeCall(MortiseQuantumLock.approveRecovery, (vault, newRoot))),
                "recovered",
                0,
                0,
                gPk
            ),
            ""
        );
        assertTrue(lock.hasPendingRecovery(vault), "pending");
        assertFalse(check.isLocked(vault), "a recovery can still replace the root");
        _rootRuns(vault, _single(address(lock), abi.encodeCall(MortiseQuantumLock.cancelRecovery, ())), "owner", 0, 1);
        assertFalse(lock.hasPendingRecovery(vault), "cancelled");
        assertTrue(check.isLocked(vault), "locked again");
    }

    function test_CheckRefusesARecoveryApprovedInAnUnlockedWindow() public {
        // G guards W. G's root names an EOA guardian for a while; the EOA recovers G, approves W's recovery as G
        // and clears G's guardians. G looks locked again, but W must not while that approval stands.
        (address gRoot, uint256 gPk) = makeAddrAndKey("guardian root");
        address g = factory.createVault(_lockRoot(gRoot, "recovered"), 41);
        vm.deal(g, 1 ether);
        address[] memory guardians = new address[](1);
        guardians[0] = g;
        _rootRuns(
            vault,
            _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
            "owner",
            0,
            0
        );
        address eoa = makeAddr("backup eoa");
        guardians[0] = eoa;
        _handle(
            _hybridWith(
                g,
                _single(address(lock), abi.encodeCall(MortiseQuantumLock.setGuardians, (guardians, 1, 7 days))),
                "recovered",
                0,
                0,
                gPk
            ),
            ""
        );
        assertFalse(check.isLocked(vault), "not locked in the window");

        (address thief, uint256 thiefPk) = makeAddrAndKey("thief");
        bytes memory gNew = _lockRoot(thief, "rotated");
        vm.prank(eoa);
        lock.approveRecovery(g, gNew);
        vm.warp(block.timestamp + 7 days);
        lock.executeRecovery(g, gNew);

        bytes memory wNew = _lockRoot(thief, "agent");
        Execution[] memory calls = new Execution[](2);
        calls[0] = Execution(address(lock), 0, abi.encodeCall(MortiseQuantumLock.approveRecovery, (vault, wNew)));
        calls[1] =
            Execution(address(lock), 0, abi.encodeCall(MortiseQuantumLock.setGuardians, (new address[](0), 0, 0)));
        _handle(_hybridWith(g, _batch(calls), "rotated", 0, 0, thiefPk), "");
        assertTrue(check.isLocked(g), "G looks locked again");
        assertFalse(check.isLocked(vault), "W does not while the approval stands");
    }
}
