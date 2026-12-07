// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    MODULE_TYPE_PREVALIDATION_HOOK_ERC1271,
    MODULE_TYPE_PREVALIDATION_HOOK_ERC4337
} from "erc7579/interfaces/IERC7579Module.sol";
import {SAFE7579, SAFE_L2_SINGLETON} from "./interfaces/ISafe.sol";
import {MortiseQuantumLockV2} from "./MortiseQuantumLockV2.sol";

interface IQuantumVaultV2 {
    function masterCopy() external view returns (address);
    function getStorageAt(uint256 offset, uint256 length) external view returns (bytes memory);
    function getOwners() external view returns (address[] memory);
    function getModulesPaginated(address start, uint256 pageSize) external view returns (address[] memory, address);
    function getValidatorsPaginated(address cursor, uint256 size) external view returns (address[] memory, address);
    function getExecutorsPaginated(address cursor, uint256 size) external view returns (address[] memory, address);
    function getPrevalidationHook(uint256 moduleType) external view returns (address);
}

interface IQuantumLockV2View {
    function GATE() external view returns (address);
    function SUB_VAULTS() external view returns (address);
    function SIGNER() external view returns (address);
    function isInitialized(address account) external view returns (bool);
    function isTainted(address account) external view returns (bool);
    function hasPendingRecovery(address account) external view returns (bool);
    function guardiansOf(address account) external view returns (address[] memory, uint256, uint256);
    function pqKeysOf(address account) external view returns (MortiseQuantumLockV2.PqKeys memory, uint256);
    function pendingKeysOf(address account) external view returns (MortiseQuantumLockV2.PqKeys memory, uint256, uint256);
}

interface IFirstQuantumCheck {
    function isLocked(address vault) external view returns (bool);
}

interface ISubVaultsViewV2 {
    function parentOf(address child) external view returns (address);
    function isSubVault(address child) external view returns (bool);
}

interface ISubVaultsGateV2 {
    function GATE() external view returns (address);
}

interface IVaultFactoryViewV2 {
    function SETUP() external view returns (address);
    function isVault(address vault) external view returns (bool);
}

interface ISetupViewV2 {
    function ROOT_VALIDATOR() external view returns (address);
    function GATE() external view returns (address);
}

/// @title MortiseQuantumCheckV2
/// @notice Answers on chain whether a vault on MortiseQuantumLockV2 is quantum-locked, by the same rules as
/// MortiseQuantumCheck (see there), plus one: every stateless verifier the vault uses, or would use after its pending
/// key change, must have a runtime code hash this check approves. A new scheme needs a new check, not a new lock.
/// @dev A guardian may be a vault locked by this check or by the first check (FIRST_CHECK), so a first-lock vault can
/// guard a Lock v2 vault. The first check does not know Lock v2, so the other way round does not count as locked.
contract MortiseQuantumCheckV2 {
    /// @notice Only owner of every vault's Safe layer (MortiseFactory.SEALED_OWNER).
    address public constant SEALED_OWNER = address(uint160(uint256(keccak256("Mortise sealed Safe owner"))));
    /// @notice Runtime code hash of a Safe 1.4.1 SafeProxy, the same for every proxy; checked on Robinhood Chain.
    bytes32 public constant SAFE_PROXY_CODEHASH = 0xd7d408ebcd99b2b70be43e20253d6d92a8ea8fab29bd3be7f55b10032331fb4c;
    // keccak256("fallback_manager.handler.address"): where Safe 1.4.1 keeps its fallback handler.
    uint256 private constant FALLBACK_HANDLER_SLOT = 0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;
    address private constant SENTINEL = address(1);
    uint256 private constant PAGE = 32;
    /// @notice Most vaults one answer visits: the vault, its guardians and parents, theirs, and so on.
    uint256 public constant MAX_VAULTS = 32;

    address public immutable LOCK;
    address public immutable SIGNER;
    address public immutable GATE;
    address public immutable SUB_VAULTS;
    address public immutable FACTORY;
    address public immutable FIRST_CHECK;

    /// @notice Runtime code hashes of the stateless verifiers this check trusts.
    mapping(bytes32 codehash => bool) public isApprovedVerifier;

    error ZeroAddress();
    error WrongWiring();
    error NoVerifiers();

    struct Walk {
        address[] seen;
        uint256 count;
    }

    /// @param firstCheck The first lock's check, consulted for guardians only; zero for none.
    // forge-lint: disable-next-line(missing-zero-check)
    constructor(address lock, address factory, address firstCheck, bytes32[] memory verifierCodehashes) {
        if (lock == address(0) || factory == address(0)) revert ZeroAddress();
        if (verifierCodehashes.length == 0) revert NoVerifiers();
        for (uint256 i; i < verifierCodehashes.length; ++i) {
            isApprovedVerifier[verifierCodehashes[i]] = true;
        }
        FIRST_CHECK = firstCheck;
        address gate = IQuantumLockV2View(lock).GATE();
        address setup = IVaultFactoryViewV2(factory).SETUP();
        if (ISetupViewV2(setup).ROOT_VALIDATOR() != lock || ISetupViewV2(setup).GATE() != gate) revert WrongWiring();
        LOCK = lock;
        SIGNER = IQuantumLockV2View(lock).SIGNER();
        GATE = gate;
        address subVaults = IQuantumLockV2View(lock).SUB_VAULTS();
        if (ISubVaultsGateV2(subVaults).GATE() != gate) revert WrongWiring();
        SUB_VAULTS = subVaults;
        FACTORY = factory;
    }

    /// @notice True when the vault's own command surface needs a hash-based signature (see the contract notes).
    function isLocked(address vault) external view returns (bool) {
        return _isLocked(vault, Walk(new address[](MAX_VAULTS), 0));
    }

    function _isLocked(address vault, Walk memory walk) private view returns (bool) {
        for (uint256 i; i < walk.count; ++i) {
            // Reached again through guardians that name each other: every other condition of this vault is checked
            // where it was first reached.
            if (walk.seen[i] == vault) return true;
        }
        if (walk.count == MAX_VAULTS) return false;
        walk.seen[walk.count++] = vault;

        if (!_isGenuineSafe(vault) || !_safeLayerSealed(vault)) return false;
        (bool executorsOk, bool subVaultsInstalled) = _onlyExecutors(vault);
        if (!executorsOk || !_noPreValidationHooks(vault)) return false;

        (bool ok, address[] memory validators) = _page(vault, IQuantumVaultV2.getValidatorsPaginated.selector);
        if (!ok) return false;
        address parent = ISubVaultsViewV2(SUB_VAULTS).parentOf(vault);
        if (validators.length == 0) {
            // A sub-vault: no root of its own, its parent commands it through the sub-vault manager.
            return ISubVaultsViewV2(SUB_VAULTS).isSubVault(vault) && parent != address(0) && _isLocked(parent, walk);
        }
        // A vault with a root of its own must not also be commanded by a parent. A parent named while the sub-vault
        // manager is not installed commands nothing: exec needs it installed, and it cannot be installed while the
        // name stands.
        if ((subVaultsInstalled && parent != address(0)) || !IVaultFactoryViewV2(FACTORY).isVault(vault)) return false;
        // A pending recovery can still replace the root, whatever the guardians are now.
        if (IQuantumLockV2View(LOCK).isTainted(vault) || IQuantumLockV2View(LOCK).hasPendingRecovery(vault)) {
            return false;
        }
        bool hasLock = false;
        for (uint256 i; i < validators.length; ++i) {
            if (validators[i] == LOCK) hasLock = true;
            else if (validators[i] != SIGNER) return false;
        }
        if (!hasLock || !IQuantumLockV2View(LOCK).isInitialized(vault)) return false;
        if (!_verifiersApproved(vault)) return false;

        // Only who the guardians are matters here, not their threshold or delay. A guardian must be a vault with a
        // root of its own: a sub-vault's Gate does not refuse the lock as a target, so its agents could approve a
        // recovery. The sub-vault test comes first, since a vault seen before is not checked again.
        // forge-lint: disable-next-line(unused-return)
        (address[] memory guardians,,) = IQuantumLockV2View(LOCK).guardiansOf(vault);
        for (uint256 i; i < guardians.length; ++i) {
            if (ISubVaultsViewV2(SUB_VAULTS).isSubVault(guardians[i]) || !_isLockedGuardian(guardians[i], walk)) {
                return false;
            }
        }
        return true;
    }

    /// @dev A vault of the first lock is never one of this lock, so trying this check first costs nothing.
    function _isLockedGuardian(address guardian, Walk memory walk) private view returns (bool) {
        if (_isLocked(guardian, walk)) return true;
        return FIRST_CHECK != address(0) && IFirstQuantumCheck(FIRST_CHECK).isLocked(guardian);
    }

    /// @dev The current stateless verifier and the one a pending key change names, when set, are approved.
    function _verifiersApproved(address vault) private view returns (bool) {
        // forge-lint: disable-next-line(unused-return)
        (MortiseQuantumLockV2.PqKeys memory pq,) = IQuantumLockV2View(LOCK).pqKeysOf(vault);
        if (pq.verifier != address(0) && !isApprovedVerifier[pq.verifier.codehash]) return false;
        // forge-lint: disable-next-line(unused-return)
        (MortiseQuantumLockV2.PqKeys memory next,, uint256 readyAt) = IQuantumLockV2View(LOCK).pendingKeysOf(vault);
        return readyAt == 0 || next.verifier == address(0) || isApprovedVerifier[next.verifier.codehash];
    }

    /// @dev The proxy answers masterCopy() itself. With the real singleton behind it, every later getter runs
    /// Safe's own code, and Safe7579's through the fallback handler.
    function _isGenuineSafe(address vault) private view returns (bool) {
        if (vault.codehash != SAFE_PROXY_CODEHASH) return false;
        if (IQuantumVaultV2(vault).masterCopy() != SAFE_L2_SINGLETON) return false;
        bytes memory handler = IQuantumVaultV2(vault).getStorageAt(FALLBACK_HANDLER_SLOT, 1);
        return handler.length == 32 && abi.decode(handler, (address)) == SAFE7579;
    }

    function _safeLayerSealed(address vault) private view returns (bool) {
        address[] memory owners = IQuantumVaultV2(vault).getOwners();
        if (owners.length != 1 || owners[0] != SEALED_OWNER) return false;
        (address[] memory mods, address next) = IQuantumVaultV2(vault).getModulesPaginated(SENTINEL, PAGE);
        return mods.length == 1 && mods[0] == SAFE7579 && (next == SENTINEL || next == address(0));
    }

    /// @dev Whether the executors are only the Gate and the sub-vault manager, and whether the latter is one.
    function _onlyExecutors(address vault) private view returns (bool ok, bool subVaults) {
        address[] memory executors;
        (ok, executors) = _page(vault, IQuantumVaultV2.getExecutorsPaginated.selector);
        if (!ok) return (ok, subVaults);
        for (uint256 i; i < executors.length; ++i) {
            if (executors[i] == SUB_VAULTS) subVaults = true;
            else if (executors[i] != GATE) return (!ok, subVaults);
        }
    }

    function _noPreValidationHooks(address vault) private view returns (bool) {
        return IQuantumVaultV2(vault).getPrevalidationHook(MODULE_TYPE_PREVALIDATION_HOOK_ERC4337) == address(0)
            && IQuantumVaultV2(vault).getPrevalidationHook(MODULE_TYPE_PREVALIDATION_HOOK_ERC1271) == address(0);
    }

    /// @dev A whole Safe7579 module list; false when it does not fit in one page.
    function _page(address vault, bytes4 selector) private view returns (bool ok, address[] memory list) {
        (bool success, bytes memory ret) = vault.staticcall(abi.encodeWithSelector(selector, SENTINEL, PAGE));
        if (!success) return (ok, list);
        address next;
        (list, next) = abi.decode(ret, (address[], address));
        ok = next == SENTINEL || next == address(0);
    }
}
