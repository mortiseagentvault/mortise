// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPaymaster} from "account-abstraction/interfaces/IPaymaster.sol";
import {IStakeManager} from "account-abstraction/interfaces/IStakeManager.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IERC7579Account} from "erc7579/interfaces/IERC7579Account.sol";
import {MODULE_TYPE_VALIDATOR} from "erc7579/interfaces/IERC7579Module.sol";
import {MortiseGate} from "./MortiseGate.sol";
import {MortiseRootValidator} from "./MortiseRootValidator.sol";
import {MortiseTimelock} from "./MortiseTimelock.sol";

interface IGateTankView {
    function installed(address vault) external view returns (bool);
    function isPaused(address vault) external view returns (bool);
    function pauser(address vault) external view returns (address);
}

interface IRecoveryView {
    function hasPendingRecovery(address account) external view returns (bool);
}

interface IGuardiansView {
    function guardiansOf(address account)
        external
        view
        returns (address[] memory guardians, uint256 threshold, uint256 delay);
}

interface ITimelockView {
    function isDestination(address vault, address destination) external view returns (bool);
}

interface IActiveHookView {
    function getActiveHook() external view returns (address);
}

/// @title MortiseGasTanks
/// @notice Creates one gas tank per vault and keeps each tank's limits. A tank pays its vault's userOps from its
/// own EntryPoint deposit, never more than the vault's per-op cap or daily cap, and not while frozen.
/// @dev Bundlers accept an unstaked paymaster only when, during validation, it touches no storage of its own and
/// only storage of other contracts keyed by the sender (ERC-7562 STO-021/031/033). So each tank holds no storage
/// and its limits live here, keyed by vault. The Gate's pause flag is keyed by (vault, epoch) and cannot be read
/// during validation, which is why a pause reaches a tank through freeze, which anyone may call while the vault
/// is paused.
contract MortiseGasTanks {
    struct Tank {
        address tank;
        // The day (unix time / 1 days) that `spent` counts.
        uint32 day;
        bool frozen;
        uint128 spent;
        uint128 dailyCap;
        uint128 perOpCap;
    }

    address public immutable GATE;
    address public immutable ROOT_VALIDATOR;
    address public immutable QUANTUM_LOCK;
    address public immutable TIMELOCK;
    address public immutable QUANTUM_TIMELOCK;

    mapping(address vault => Tank) private _tanks;

    event TankCreated(address indexed vault, address tank);
    event LimitsSet(address indexed vault, uint128 perOpCap, uint128 dailyCap);
    event Frozen(address indexed vault, address indexed by);
    event Unfrozen(address indexed vault);

    error ZeroAddress();
    error TankExists(address vault);
    error NotTank(address caller);
    error TankFrozen(address vault);
    error OverOpCap(uint256 cost, uint256 cap);
    error OverDailyCap(uint256 spent, uint256 cap);
    error StaleDay(uint32 day, uint32 current);
    error NotAllowed(address caller);
    error StillHalted(address vault);
    error NoTank(address vault);

    constructor(address gate, address rootValidator, address quantumLock, address timelock, address quantumTimelock) {
        if (
            gate == address(0) || rootValidator == address(0) || quantumLock == address(0) || timelock == address(0)
                || quantumTimelock == address(0)
        ) revert ZeroAddress();
        GATE = gate;
        ROOT_VALIDATOR = rootValidator;
        QUANTUM_LOCK = quantumLock;
        TIMELOCK = timelock;
        QUANTUM_TIMELOCK = quantumTimelock;
    }

    /// @notice Anyone may create a vault's tank; it starts with zero limits, so it pays nothing until the vault
    /// sets them.
    function createTank(address vault) external returns (address tank) {
        if (vault == address(0)) revert ZeroAddress();
        if (_tanks[vault].tank != address(0)) revert TankExists(vault);
        tank = tankAddress(vault);
        _tanks[vault].tank = tank;
        emit TankCreated(vault, tank);
        // CREATE2 lands at the address computed above.
        new MortiseGasTank{salt: bytes32(0)}(vault);
    }

    /// @notice Called by the vault. With the timelock installed, this waits for the delay like any root action.
    function setLimits(uint128 perOpCap, uint128 dailyCap) external {
        Tank storage t = _tanks[msg.sender];
        t.perOpCap = perOpCap;
        t.dailyCap = dailyCap;
        emit LimitsSet(msg.sender, perOpCap, dailyCap);
    }

    /// @notice Stops the tank paying for anything but the calls that lead out of a freeze. The vault's Gate pauser
    /// and any guardian of its root may freeze at any time, and so may the vault, through the timelock when it has
    /// one; anyone may while the vault is paused at the Gate or a recovery of its quantum lock is pending.
    function freeze(address vault) external {
        if (msg.sender != vault && !_isPauser(vault, msg.sender) && !_isHalted(vault) && !_isGuardian(vault, msg.sender))
        {
            revert NotAllowed(msg.sender);
        }
        _tanks[vault].frozen = true;
        emit Frozen(vault, msg.sender);
    }

    /// @notice Freezes the tank and sends all of it back to the vault. It needs no gas from the tank, so it ends
    /// what a stolen root key could still spend from it. The vault's Gate pauser and guardians may call it at any
    /// time, and anyone may while the vault is paused at the Gate, which the vault can do at once, or a recovery of
    /// its quantum lock is pending.
    function emptyTank(address vault) external {
        if (
            msg.sender != vault && !_isPauser(vault, msg.sender) && !_isHalted(vault)
                && !_isGuardian(vault, msg.sender)
        ) revert NotAllowed(msg.sender);
        Tank storage t = _tanks[vault];
        address tank = t.tank;
        if (tank == address(0)) revert NoTank(vault);
        t.frozen = true;
        emit Frozen(vault, msg.sender);
        MortiseGasTank(payable(tank)).returnToVault();
    }

    /// @notice Only the vault lifts a freeze, and only once it is not paused and no quantum recovery is pending.
    function unfreeze() external {
        if (_isHalted(msg.sender)) revert StillHalted(msg.sender);
        _tanks[msg.sender].frozen = false;
        emit Unfrozen(msg.sender);
    }

    /// @notice Called by a vault's tank while the EntryPoint validates a userOp of that vault. Reads and writes
    /// only storage keyed by the vault.
    /// @param wayBack Whether the op only helps leave a freeze; such an op is paid while frozen, within the caps.
    function charge(address vault, uint32 day, uint256 maxCost, bool wayBack) external {
        Tank storage t = _tanks[vault];
        if (msg.sender != t.tank) revert NotTank(msg.sender);
        if (!wayBack && (t.frozen || IRecoveryView(QUANTUM_LOCK).hasPendingRecovery(vault))) revert TankFrozen(vault);
        if (maxCost > t.perOpCap) revert OverOpCap(maxCost, t.perOpCap);
        uint32 current = t.day;
        if (day < current) revert StaleDay(day, current);
        uint256 spent = (day == current ? t.spent : 0) + maxCost;
        if (spent > t.dailyCap) revert OverDailyCap(spent, t.dailyCap);
        t.day = day;
        // Bounded by dailyCap, a uint128.
        // forge-lint: disable-next-line(unsafe-typecast)
        t.spent = uint128(spent);
    }

    function tankOf(address vault) external view returns (Tank memory) {
        return _tanks[vault];
    }

    /// @notice Where createTank puts the vault's tank.
    function tankAddress(address vault) public view returns (address) {
        bytes32 initHash = keccak256(bytes.concat(type(MortiseGasTank).creationCode, abi.encode(vault)));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), bytes32(0), initHash)))));
    }

    /// @notice True while the vault is paused at the Gate or a recovery of its quantum lock is pending.
    function isHalted(address vault) external view returns (bool) {
        return _isHalted(vault);
    }

    function _isHalted(address vault) private view returns (bool) {
        return IGateTankView(GATE).isPaused(vault) || IRecoveryView(QUANTUM_LOCK).hasPendingRecovery(vault);
    }

    function _isPauser(address vault, address caller) private view returns (bool) {
        IGateTankView gate = IGateTankView(GATE);
        return gate.installed(vault) && gate.pauser(vault) == caller;
    }

    /// @dev Guardians of whichever root validator the vault has installed.
    function _isGuardian(address vault, address caller) private view returns (bool) {
        return _isGuardianOf(ROOT_VALIDATOR, vault, caller) || _isGuardianOf(QUANTUM_LOCK, vault, caller);
    }

    function _isGuardianOf(address validator, address vault, address caller) private view returns (bool) {
        if (!IERC7579Account(vault).isModuleInstalled(MODULE_TYPE_VALIDATOR, validator, "")) return false;
        // forge-lint: disable-next-line(unused-return)
        (address[] memory guardians,,) = IGuardiansView(validator).guardiansOf(vault);
        for (uint256 i; i < guardians.length; ++i) {
            if (guardians[i] == caller) return true;
        }
        return false;
    }
}

/// @title MortiseGasTank
/// @notice One vault's gas tank: an unstaked paymaster whose EntryPoint deposit is the tank. It pays only that
/// vault's userOps, within the limits MortiseGasTanks keeps, and its ETH leaves only to the vault or to a
/// destination registered in the vault's timelock.
/// @dev paymasterAndData carries the current day (uint32, unix time / 1 days) after the gas limits; the op is
/// valid only during that day, so the EntryPoint, not this contract, reads the clock. No context is returned, so
/// postOp never runs. The withdrawal is named transfer(address,uint256) so that the timelock lets it through at
/// once when the recipient is a registered destination, as it does a token transfer.
contract MortiseGasTank is IPaymaster {
    address public constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    // paymasterAndData: paymaster (20), verification gas (16), postOp gas (16), day (4).
    uint256 private constant DATA_LENGTH = 56;
    // Safe7579's single call with the default exec type: mode is all zero.
    bytes32 private constant MODE_SINGLE = bytes32(0);

    address public immutable TANKS;
    address public immutable VAULT;
    address private immutable GATE;
    address private immutable ROOT_VALIDATOR;
    address private immutable QUANTUM_LOCK;
    address private immutable TIMELOCK;
    address private immutable QUANTUM_TIMELOCK;

    event Withdrawn(address indexed to, uint256 amount);

    error NotEntryPoint();
    error NotVault(address caller);
    error NoDeploy();
    error BadPaymasterData();
    error NoPostOp();
    error NotDestination(address to);
    error NotTanks(address caller);

    constructor(address vault) {
        if (vault == address(0)) revert NotVault(vault);
        MortiseGasTanks tanks = MortiseGasTanks(msg.sender);
        TANKS = msg.sender;
        VAULT = vault;
        GATE = tanks.GATE();
        ROOT_VALIDATOR = tanks.ROOT_VALIDATOR();
        QUANTUM_LOCK = tanks.QUANTUM_LOCK();
        TIMELOCK = tanks.TIMELOCK();
        QUANTUM_TIMELOCK = tanks.QUANTUM_TIMELOCK();
    }

    /// @notice ETH sent here goes into the tank.
    receive() external payable {
        IStakeManager(ENTRY_POINT).depositTo{value: msg.value}(address(this));
    }

    function validatePaymasterUserOp(PackedUserOperation calldata userOp, bytes32, uint256 maxCost)
        external
        returns (bytes memory context, uint256 validationData)
    {
        if (msg.sender != ENTRY_POINT) revert NotEntryPoint();
        if (userOp.sender != VAULT) revert NotVault(userOp.sender);
        // A deploy would need a staked factory or paymaster to touch the vault's storage elsewhere.
        if (userOp.initCode.length != 0) revert NoDeploy();
        if (userOp.paymasterAndData.length != DATA_LENGTH) revert BadPaymasterData();
        uint32 day = uint32(bytes4(userOp.paymasterAndData[52:56]));
        MortiseGasTanks(TANKS).charge(VAULT, day, maxCost, _isWayBack(userOp.callData));
        uint48 validAfter = uint48(day) * 1 days;
        validationData = (uint256(validAfter + 1 days - 1) << 160) | (uint256(validAfter) << 208);
        context = "";
    }

    function postOp(PostOpMode, bytes calldata, uint256, uint256) external pure {
        revert NoPostOp();
    }

    /// @notice Called by the vault: sends `amount` of the tank to the vault or to a registered destination of
    /// its timelock.
    function transfer(address to, uint256 amount) external returns (bool) {
        if (msg.sender != VAULT) revert NotVault(msg.sender);
        if (to != VAULT && !_isDestination(to)) revert NotDestination(to);
        emit Withdrawn(to, amount);
        IStakeManager(ENTRY_POINT).withdrawTo(payable(to), amount);
        return true;
    }

    /// @notice Called by MortiseGasTanks.emptyTank: sends the whole tank to the vault.
    function returnToVault() external {
        if (msg.sender != TANKS) revert NotTanks(msg.sender);
        uint256 amount = IStakeManager(ENTRY_POINT).balanceOf(address(this));
        emit Withdrawn(VAULT, amount);
        IStakeManager(ENTRY_POINT).withdrawTo(payable(VAULT), amount);
    }

    /// @notice The ETH in the tank.
    function balance() external view returns (uint256) {
        return IStakeManager(ENTRY_POINT).balanceOf(address(this));
    }

    function _isDestination(address to) private view returns (bool) {
        address hook = IActiveHookView(VAULT).getActiveHook();
        if (hook != TIMELOCK && hook != QUANTUM_TIMELOCK) return false;
        return ITimelockView(hook).isDestination(VAULT, to);
    }

    /// @dev A single call, without value, that only helps leave a freeze: lifting it or the Gate pause, sending
    /// this tank's ETH to the vault or a registered destination, managing the timelock's schedules, cancelling a recovery or replacing the guardians. execute's arguments are read as Solidity's decoder in
    /// Safe7579 reads them, so this sees the same call that runs.
    function _isWayBack(bytes calldata callData) private view returns (bool) {
        if (callData.length < 68 || bytes4(callData[:4]) != IERC7579Account.execute.selector) return false;
        if (bytes32(callData[4:36]) != MODE_SINGLE) return false;
        uint256 offset = uint256(bytes32(callData[36:68]));
        if (offset > callData.length) return false;
        uint256 start = 4 + offset;
        if (start + 32 > callData.length) return false;
        uint256 length = uint256(bytes32(callData[start:start + 32]));
        if (length < 56 || length > callData.length - start - 32) return false;
        bytes calldata execution = callData[start + 32:start + 32 + length];
        address target = address(bytes20(execution[:20]));
        if (uint256(bytes32(execution[20:52])) != 0) return false;
        bytes calldata data = execution[52:];
        if (data.length < 4) return false;
        bytes4 sel = bytes4(data[:4]);
        if (target == TANKS) return data.length == 4 && sel == MortiseGasTanks.unfreeze.selector;
        if (target == address(this)) return sel == this.transfer.selector;
        if (target == GATE) return data.length == 4 && sel == MortiseGate.unpause.selector;
        if (target == TIMELOCK || target == QUANTUM_TIMELOCK) {
            return sel == MortiseTimelock.schedule.selector || sel == MortiseTimelock.cancel.selector
                || sel == MortiseTimelock.cancelAll.selector;
        }
        if (target == ROOT_VALIDATOR || target == QUANTUM_LOCK) {
            return (data.length == 4 && sel == MortiseRootValidator.cancelRecovery.selector)
                || sel == MortiseRootValidator.setGuardians.selector;
        }
        return false;
    }
}
