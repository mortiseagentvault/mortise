// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPaymaster} from "account-abstraction/interfaces/IPaymaster.sol";
import {IStakeManager} from "account-abstraction/interfaces/IStakeManager.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {SAFE7579} from "./interfaces/ISafe.sol";
import {MortiseGate} from "./MortiseGate.sol";
import {MortiseSubVaults} from "./MortiseSubVaults.sol";
import {MortiseRootValidator} from "./MortiseRootValidator.sol";
import {MortiseTimelock, IERC20Transfer, IERC721Exit} from "./MortiseTimelock.sol";
import {MortisePauseGuard} from "./MortisePauseGuard.sol";
import {MortiseGasTanks, ITimelockView, IActiveHookView} from "./MortiseGasTanks.sol";

/// @title MortiseExitTanks
/// @notice Creates one exit tank per vault and keeps each tank's limits and its copy of the vault's registered
/// destinations. An exit tank pays only for the root's way out: withdrawals to registered destinations, calls that
/// tighten the vault, and the calls that end a pause or a pending recovery once the timelock lets them run. Only the
/// vault sets its limits, and nobody can freeze or empty its tank, so a pause cannot stop it paying the owner's exit.
/// @dev Same ERC-7562 layout as MortiseGasTanks: each tank keeps no storage, and everything it reads or writes while
/// the EntryPoint validates lives here, keyed by the vault. The timelock keys its destinations by (vault, epoch),
/// which a tank cannot read during validation, so syncDestination copies them here; anyone may call it, and it only
/// ever copies what the timelock says.
contract MortiseExitTanks {
    struct Tank {
        address tank;
        // The day (unix time / 1 days) that `spent` counts.
        uint32 day;
        uint128 spent;
        uint128 dailyCap;
        uint128 perOpCap;
    }

    address public immutable GATE;
    address public immutable SUB_VAULTS;
    address public immutable ROOT_VALIDATOR;
    address public immutable QUANTUM_LOCK;
    address public immutable TIMELOCK;
    address public immutable QUANTUM_TIMELOCK;
    address public immutable GAS_TANKS;
    address public immutable PAUSE_GUARD;

    mapping(address vault => Tank) private _tanks;
    // Keyed by destination, then vault, so the slot is associated with the vault (ERC-7562).
    mapping(address destination => mapping(address vault => bool)) private _isDestination;

    event TankCreated(address indexed vault, address tank);
    event LimitsSet(address indexed vault, uint128 perOpCap, uint128 dailyCap);
    event DestinationSynced(address indexed vault, address indexed destination, bool allowed);

    error ZeroAddress();
    error TankExists(address vault);
    error NotTank(address caller);
    error OverOpCap(uint256 cost, uint256 cap);
    error OverDailyCap(uint256 spent, uint256 cap);
    error StaleDay(uint32 day, uint32 current);

    constructor(
        address gate,
        address subVaults,
        address rootValidator,
        address quantumLock,
        address timelock,
        address quantumTimelock,
        address gasTanks,
        address pauseGuard
    ) {
        if (
            gate == address(0) || subVaults == address(0) || rootValidator == address(0) || quantumLock == address(0)
                || timelock == address(0) || quantumTimelock == address(0) || gasTanks == address(0)
                || pauseGuard == address(0)
        ) revert ZeroAddress();
        GATE = gate;
        SUB_VAULTS = subVaults;
        ROOT_VALIDATOR = rootValidator;
        QUANTUM_LOCK = quantumLock;
        TIMELOCK = timelock;
        QUANTUM_TIMELOCK = quantumTimelock;
        GAS_TANKS = gasTanks;
        PAUSE_GUARD = pauseGuard;
    }

    /// @notice Anyone may create a vault's exit tank; it starts with zero limits, so it pays nothing until the vault
    /// sets them.
    function createTank(address vault) external returns (address tank) {
        if (vault == address(0)) revert ZeroAddress();
        if (_tanks[vault].tank != address(0)) revert TankExists(vault);
        tank = tankAddress(vault);
        _tanks[vault].tank = tank;
        emit TankCreated(vault, tank);
        // CREATE2 lands at the address computed above.
        new MortiseExitTank{salt: bytes32(0)}(vault);
    }

    /// @notice Called by the vault. With the timelock installed, this waits for the delay like any root action.
    function setLimits(uint128 perOpCap, uint128 dailyCap) external {
        Tank storage t = _tanks[msg.sender];
        t.perOpCap = perOpCap;
        t.dailyCap = dailyCap;
        emit LimitsSet(msg.sender, perOpCap, dailyCap);
    }

    /// @notice Copies whether `destination` is registered in the vault's timelock. Anyone may call it.
    function syncDestination(address vault, address destination) external {
        address hook = IActiveHookView(vault).getActiveHook();
        bool allowed =
            (hook == TIMELOCK || hook == QUANTUM_TIMELOCK) && ITimelockView(hook).isDestination(vault, destination);
        _isDestination[destination][vault] = allowed;
        emit DestinationSynced(vault, destination, allowed);
    }

    /// @notice Called by a vault's exit tank while the EntryPoint validates a userOp of that vault.
    function charge(address vault, uint32 day, uint256 maxCost) external {
        Tank storage t = _tanks[vault];
        if (msg.sender != t.tank) revert NotTank(msg.sender);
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

    /// @notice The copy syncDestination keeps, which the exit tank reads.
    function isDestination(address vault, address destination) external view returns (bool) {
        return _isDestination[destination][vault];
    }

    function tankOf(address vault) external view returns (Tank memory) {
        return _tanks[vault];
    }

    /// @notice Where createTank puts the vault's exit tank.
    function tankAddress(address vault) public view returns (address) {
        bytes32 initHash = keccak256(bytes.concat(type(MortiseExitTank).creationCode, abi.encode(vault)));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), bytes32(0), initHash)))));
    }
}

/// @title MortiseExitTank
/// @notice One vault's exit tank: an unstaked paymaster whose EntryPoint deposit is the tank. It pays only that
/// vault's userOps whose every call is a way out (see _isExitCall), within the limits MortiseExitTanks keeps. Its
/// ETH leaves only to the vault.
/// @dev paymasterAndData carries the current day (uint32, unix time / 1 days) after the gas limits; the op is valid
/// only during that day, so the EntryPoint, not this contract, reads the clock. No context is returned, so postOp
/// never runs. execute's arguments are read as Solidity's decoder in Safe7579 reads them, and a batch with the
/// decoder Safe7579 uses, so this sees the calls that run.
contract MortiseExitTank is IPaymaster {
    address public constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    // paymasterAndData: paymaster (20), verification gas (16), postOp gas (16), day (4).
    uint256 private constant DATA_LENGTH = 56;
    // Safe7579's single and batch calls with the default exec type and nothing else in the mode.
    bytes32 private constant MODE_SINGLE = bytes32(0);
    bytes32 private constant MODE_BATCH = bytes32(uint256(1) << 248);

    address public immutable TANKS;
    address public immutable VAULT;
    address private immutable GATE;
    address private immutable SUB_VAULTS;
    address private immutable ROOT_VALIDATOR;
    address private immutable QUANTUM_LOCK;
    address private immutable TIMELOCK;
    address private immutable QUANTUM_TIMELOCK;
    address private immutable GAS_TANKS;
    address private immutable PAUSE_GUARD;

    event Withdrawn(uint256 amount);

    error NotEntryPoint();
    error NotVault(address caller);
    error NoDeploy();
    error BadPaymasterData();
    error NotAnExit();
    error NoPostOp();

    constructor(address vault) {
        if (vault == address(0)) revert NotVault(vault);
        MortiseExitTanks tanks = MortiseExitTanks(msg.sender);
        TANKS = msg.sender;
        VAULT = vault;
        GATE = tanks.GATE();
        SUB_VAULTS = tanks.SUB_VAULTS();
        ROOT_VALIDATOR = tanks.ROOT_VALIDATOR();
        QUANTUM_LOCK = tanks.QUANTUM_LOCK();
        TIMELOCK = tanks.TIMELOCK();
        QUANTUM_TIMELOCK = tanks.QUANTUM_TIMELOCK();
        GAS_TANKS = tanks.GAS_TANKS();
        PAUSE_GUARD = tanks.PAUSE_GUARD();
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
        if (!_isExit(userOp.callData, false)) revert NotAnExit();
        uint32 day = uint32(bytes4(userOp.paymasterAndData[52:56]));
        MortiseExitTanks(TANKS).charge(VAULT, day, maxCost);
        uint48 validAfter = uint48(day) * 1 days;
        validationData = (uint256(validAfter + 1 days - 1) << 160) | (uint256(validAfter) << 208);
        context = "";
    }

    function postOp(PostOpMode, bytes calldata, uint256, uint256) external pure {
        revert NoPostOp();
    }

    /// @notice Called by the vault: sends `amount` of the tank to the vault.
    function withdraw(uint256 amount) external {
        if (msg.sender != VAULT) revert NotVault(msg.sender);
        emit Withdrawn(amount);
        IStakeManager(ENTRY_POINT).withdrawTo(payable(VAULT), amount);
    }

    /// @notice The ETH in the tank.
    function balance() external view returns (uint256) {
        return IStakeManager(ENTRY_POINT).balanceOf(address(this));
    }

    /// @notice Whether the tank pays a userOp with this callData, apart from its limits.
    function isExit(bytes calldata callData) external view returns (bool) {
        return _isExit(callData, false);
    }

    /// @dev An execute whose every call is a way out; with `resumeOnly`, every call must end a pause or a pending
    /// recovery. Out-of-bounds arguments revert, as they do in Safe7579.
    function _isExit(bytes calldata callData, bool resumeOnly) private view returns (bool) {
        if (callData.length < 68 || bytes4(callData[:4]) != IERC7579Account.execute.selector) return false;
        bytes32 mode = bytes32(callData[4:36]);
        bytes calldata args = _bytesArg(callData, 36);
        if (mode == MODE_SINGLE) {
            (address target, uint256 value, bytes calldata data) = ExecutionLib.decodeSingle(args);
            return _isExitCall(target, value, data, resumeOnly);
        }
        if (mode != MODE_BATCH) return false;
        Execution[] calldata calls = ExecutionLib.decodeBatch(args);
        if (calls.length == 0) return false;
        for (uint256 i; i < calls.length; ++i) {
            if (!_isExitCall(calls[i].target, calls[i].value, calls[i].callData, resumeOnly)) return false;
        }
        return true;
    }

    /// @dev A way out is a withdrawal of ETH, a token or one of the vault's ERC-721s to a registered destination, a
    /// call that tightens the vault, a call that ends a pause or a pending recovery, cancelling schedules, or scheduling
    /// an operation made only of calls that end a pause or a recovery; with `resumeOnly`, only those calls count.
    /// Under the timelock, cancelRecovery and removing the guardians have to be scheduled too.
    function _isExitCall(address target, uint256 value, bytes calldata data, bool resumeOnly)
        private
        view
        returns (bool)
    {
        if (!resumeOnly && data.length == 0) return _isDestination(target);
        if (value != 0 || data.length < 4) return false;
        bytes4 sel = bytes4(data[:4]);
        if (target == GATE) {
            if (data.length == 4 && sel == MortiseGate.unpause.selector) return true;
            if (data.length == 36 && sel == MortiseGate.setPauser.selector) return _word(data, 0) == 0;
            return !resumeOnly && _isGateTightening(sel, data);
        }
        if (target == GAS_TANKS) return data.length == 4 && sel == MortiseGasTanks.unfreeze.selector;
        if (target == PAUSE_GUARD) {
            if (data.length == 68 && sel == MortisePauseGuard.setWatcher.selector) {
                return _isAddress(_word(data, 0)) && _word(data, 1) == 0;
            }
            // setTrips with an empty list, encoded the one canonical way.
            return data.length == 68 && sel == MortisePauseGuard.setTrips.selector && _word(data, 0) == 0x20
                && _word(data, 1) == 0;
        }
        if (target == ROOT_VALIDATOR || target == QUANTUM_LOCK) {
            if (data.length == 4 && sel == MortiseRootValidator.cancelRecovery.selector) return true;
            // setGuardians([], 0, 0), encoded the one canonical way: removing every guardian ends a recovery that
            // a guardian keeps approving again.
            return data.length == 132 && sel == MortiseRootValidator.setGuardians.selector && _word(data, 0) == 0x60
                && _word(data, 1) == 0 && _word(data, 2) == 0 && _word(data, 3) == 0;
        }
        if (resumeOnly) return false;
        if (target == SUB_VAULTS) return sel == MortiseSubVaults.sweep.selector;
        if (target == TIMELOCK || target == QUANTUM_TIMELOCK) return _isTimelockExit(sel, data);
        if (target == VAULT || target == SAFE7579) return false;
        if (data.length == 68 && sel == IERC20Transfer.transfer.selector) return _isDestinationWord(_word(data, 0));
        if (
            data.length == 100
                && (sel == IERC721Exit.transferFrom.selector || sel == IERC721Exit.safeTransferFrom.selector)
        ) return _word(data, 0) == uint256(uint160(VAULT)) && _isDestinationWord(_word(data, 1));
        return false;
    }

    /// @dev The Gate calls the timelock runs at once that only take something away. A bool or uint64 argument must be
    /// zero, which the Gate's decoder reads as false or 0.
    function _isGateTightening(bytes4 sel, bytes calldata data) private view returns (bool) {
        if (sel == MortiseGate.pause.selector) return data.length == 36 && _word(data, 0) == uint256(uint160(VAULT));
        if (sel == MortiseGate.unlink.selector) return data.length == 36;
        if (sel == MortiseGate.setAgent.selector || sel == MortiseGate.setOpenFloor.selector) {
            return data.length == 68 && _word(data, 1) == 0;
        }
        if (
            sel == MortiseGate.setAdapterAccess.selector || sel == MortiseGate.setMarket.selector
                || sel == MortiseGate.setOpenMarkets.selector
        ) return data.length == 100 && _word(data, 2) == 0;
        if (sel == MortiseGate.setModule.selector) return data.length >= 100 && _word(data, 1) == 0;
        return false;
    }

    /// @dev Cancelling one schedule or all of them, or scheduling an operation that only ends a pause or a recovery.
    /// A scheduled operation is read where the timelock's decoder finds it, with the canonical offset only.
    function _isTimelockExit(bytes4 sel, bytes calldata data) private view returns (bool) {
        if (sel == MortiseTimelock.cancel.selector) return data.length == 36;
        if (sel == MortiseTimelock.cancelAll.selector) return data.length == 4;
        if (sel != MortiseTimelock.schedule.selector || data.length < 68 || _word(data, 0) != 0x20) return false;
        uint256 length = _word(data, 1);
        if (length > data.length - 68) return false;
        return _isExit(data[68:68 + length], true);
    }

    function _isDestination(address to) private view returns (bool) {
        return MortiseExitTanks(TANKS).isDestination(VAULT, to);
    }

    function _isDestinationWord(uint256 word) private view returns (bool) {
        // Checked to fit in 160 bits first.
        // forge-lint: disable-next-line(unsafe-typecast)
        return _isAddress(word) && _isDestination(address(uint160(word)));
    }

    /// @dev The `index`th 32-byte argument after the selector.
    function _word(bytes calldata data, uint256 index) private pure returns (uint256) {
        return uint256(bytes32(data[4 + 32 * index:36 + 32 * index]));
    }

    function _isAddress(uint256 word) private pure returns (bool) {
        return word >> 160 == 0;
    }

    /// @dev A `bytes` argument whose offset word is at `at`, read as Solidity's decoder reads it; out of bounds
    /// reverts.
    function _bytesArg(bytes calldata data, uint256 at) private pure returns (bytes calldata) {
        uint256 start = 4 + uint256(bytes32(data[at:at + 32]));
        uint256 length = uint256(bytes32(data[start:start + 32]));
        return data[start + 32:start + 32 + length];
    }
}
