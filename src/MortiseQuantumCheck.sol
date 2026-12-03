// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    MODULE_TYPE_PREVALIDATION_HOOK_ERC1271,
    MODULE_TYPE_PREVALIDATION_HOOK_ERC4337
} from "erc7579/interfaces/IERC7579Module.sol";
import {SAFE7579, SAFE_L2_SINGLETON} from "./interfaces/ISafe.sol";

interface IQuantumVault {
    function masterCopy() external view returns (address);
    function getStorageAt(uint256 offset, uint256 length) external view returns (bytes memory);
    function getOwners() external view returns (address[] memory);
    function getModulesPaginated(address start, uint256 pageSize) external view returns (address[] memory, address);
    function getValidatorsPaginated(address cursor, uint256 size) external view returns (address[] memory, address);
    function getExecutorsPaginated(address cursor, uint256 size) external view returns (address[] memory, address);
    function getPrevalidationHook(uint256 moduleType) external view returns (address);
}

interface IQuantumLockView {
    function GATE() external view returns (address);
    function SUB_VAULTS() external view returns (address);
    function SIGNER() external view returns (address);
    function isInitialized(address account) external view returns (bool);
    function isTainted(address account) external view returns (bool);
    function hasPendingRecovery(address account) external view returns (bool);
    function guardiansOf(address account) external view returns (address[] memory, uint256, uint256);
}

interface ISubVaultsView {
    function parentOf(address child) external view returns (address);
    function isSubVault(address child) external view returns (bool);
}

interface ISubVaultsGate {
    function GATE() external view returns (address);
}

interface IVaultFactoryView {
    function SETUP() external view returns (address);
    function isVault(address vault) external view returns (bool);
}

interface ISetupView {
    function ROOT_VALIDATOR() external view returns (address);
    function GATE() external view returns (address);
}

/// @title MortiseQuantumCheck
/// @notice Answers on chain whether a vault is quantum-locked: its own command surface (validators, modules and
/// Safe layer) needs a hash-based signature now, and has needed one since the vault was created. It says nothing
/// about who holds that key: a guardian recovery can replace it, and the answer is false while one is pending, but
/// not after one ran. It does not see grants an earlier root operation left in place, such as token approvals or
/// Gate agents. Anyone can call it; the app shows its answer.
/// @dev A vault is locked when it is a genuine Safe 1.4.1 proxy on the Safe L2 singleton with Safe7579 as its
/// fallback handler, its Safe layer has only the sealed owner and only Safe7579 as module, its executors are only
/// the Gate and the sub-vault manager, it has no pre-validation hook, and either:
/// - it was born with the lock (created through FACTORY), the lock never marked it tainted, no parent commands it
///   through the sub-vault manager, its validators are the lock (initialized) and at most the lock's signer, and
///   no guardian approval is pending, and every guardian is a locked vault with a root of its own, never a
///   sub-vault (a sub-vault's Gate does not refuse the lock as a target); or
/// - it is a sub-vault the sub-vault manager created, with no validator, and its parent is locked.
/// Both conditions on its past matter: an earlier ECDSA root, or a root operation outside the lock's module set,
/// can leave Safe owners or modules outside the lists Safe returns, which no check can see. A vault moved to the
/// lock later is protected by it for every root operation, but this check cannot vouch for its past.
/// Agents and keepers act only within the limits the vault set in the Gate and are outside this check: they can
/// use MortiseQuantumAgent.
contract MortiseQuantumCheck {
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

    error ZeroAddress();
    error WrongWiring();

    struct Walk {
        address[] seen;
        uint256 count;
    }

    constructor(address lock, address factory) {
        if (lock == address(0) || factory == address(0)) revert ZeroAddress();
        address gate = IQuantumLockView(lock).GATE();
        address setup = IVaultFactoryView(factory).SETUP();
        if (ISetupView(setup).ROOT_VALIDATOR() != lock || ISetupView(setup).GATE() != gate) revert WrongWiring();
        LOCK = lock;
        SIGNER = IQuantumLockView(lock).SIGNER();
        GATE = gate;
        address subVaults = IQuantumLockView(lock).SUB_VAULTS();
        if (ISubVaultsGate(subVaults).GATE() != gate) revert WrongWiring();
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

        (bool ok, address[] memory validators) = _page(vault, IQuantumVault.getValidatorsPaginated.selector);
        if (!ok) return false;
        address parent = ISubVaultsView(SUB_VAULTS).parentOf(vault);
        if (validators.length == 0) {
            // A sub-vault: no root of its own, its parent commands it through the sub-vault manager.
            return ISubVaultsView(SUB_VAULTS).isSubVault(vault) && parent != address(0) && _isLocked(parent, walk);
        }
        // A vault with a root of its own must not also be commanded by a parent. A parent named while the sub-vault
        // manager is not installed commands nothing: exec needs it installed, and it cannot be installed while the
        // name stands.
        if ((subVaultsInstalled && parent != address(0)) || !IVaultFactoryView(FACTORY).isVault(vault)) return false;
        // A pending recovery can still replace the root, whatever the guardians are now.
        if (IQuantumLockView(LOCK).isTainted(vault) || IQuantumLockView(LOCK).hasPendingRecovery(vault)) return false;
        bool hasLock = false;
        for (uint256 i; i < validators.length; ++i) {
            if (validators[i] == LOCK) hasLock = true;
            else if (validators[i] != SIGNER) return false;
        }
        if (!hasLock || !IQuantumLockView(LOCK).isInitialized(vault)) return false;

        // Only who the guardians are matters here, not their threshold or delay. A guardian must be a vault with a
        // root of its own: a sub-vault's Gate does not refuse the lock as a target, so its agents could approve a
        // recovery. The sub-vault test comes first, since a vault seen before is not checked again.
        // forge-lint: disable-next-line(unused-return)
        (address[] memory guardians,,) = IQuantumLockView(LOCK).guardiansOf(vault);
        for (uint256 i; i < guardians.length; ++i) {
            if (ISubVaultsView(SUB_VAULTS).isSubVault(guardians[i]) || !_isLocked(guardians[i], walk)) return false;
        }
        return true;
    }

    /// @dev The proxy answers masterCopy() itself. With the real singleton behind it, every later getter runs
    /// Safe's own code, and Safe7579's through the fallback handler.
    function _isGenuineSafe(address vault) private view returns (bool) {
        if (vault.codehash != SAFE_PROXY_CODEHASH) return false;
        if (IQuantumVault(vault).masterCopy() != SAFE_L2_SINGLETON) return false;
        bytes memory handler = IQuantumVault(vault).getStorageAt(FALLBACK_HANDLER_SLOT, 1);
        return handler.length == 32 && abi.decode(handler, (address)) == SAFE7579;
    }

    function _safeLayerSealed(address vault) private view returns (bool) {
        address[] memory owners = IQuantumVault(vault).getOwners();
        if (owners.length != 1 || owners[0] != SEALED_OWNER) return false;
        (address[] memory mods, address next) = IQuantumVault(vault).getModulesPaginated(SENTINEL, PAGE);
        return mods.length == 1 && mods[0] == SAFE7579 && (next == SENTINEL || next == address(0));
    }

    /// @dev Whether the executors are only the Gate and the sub-vault manager, and whether the latter is one.
    function _onlyExecutors(address vault) private view returns (bool ok, bool subVaults) {
        address[] memory executors;
        (ok, executors) = _page(vault, IQuantumVault.getExecutorsPaginated.selector);
        if (!ok) return (ok, subVaults);
        for (uint256 i; i < executors.length; ++i) {
            if (executors[i] == SUB_VAULTS) subVaults = true;
            else if (executors[i] != GATE) return (!ok, subVaults);
        }
    }

    function _noPreValidationHooks(address vault) private view returns (bool) {
        return IQuantumVault(vault).getPrevalidationHook(MODULE_TYPE_PREVALIDATION_HOOK_ERC4337) == address(0)
            && IQuantumVault(vault).getPrevalidationHook(MODULE_TYPE_PREVALIDATION_HOOK_ERC1271) == address(0);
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
