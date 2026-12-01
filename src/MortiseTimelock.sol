// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IHook,
    MODULE_TYPE_HOOK,
    MODULE_TYPE_EXECUTOR,
    MODULE_TYPE_VALIDATOR,
    MODULE_TYPE_FALLBACK
} from "erc7579/interfaces/IERC7579Module.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {SAFE7579} from "./interfaces/ISafe.sol";
import {MortiseGate} from "./MortiseGate.sol";
import {MortiseRootValidator} from "./MortiseRootValidator.sol";
import {MortiseSubVaults} from "./MortiseSubVaults.sol";

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @notice ERC-721 transfers without data. transferFrom has the ERC-20 selector too, which is fine: with `from`
/// the vault itself, either kind only moves the vault's own asset.
interface IERC721Exit {
    function transferFrom(address from, address to, uint256 tokenId) external;
    function safeTransferFrom(address from, address to, uint256 tokenId) external;
}

/// @title MortiseTimelock
/// @notice Optional hook that makes the root wait before it widens anything. Tightening the vault and
/// withdrawing ETH, tokens and ERC-721 positions to the vault's registered destinations run at once; every other
/// root action must be scheduled and can run, once, after the delay.
/// @dev Only calls that come from the EntryPoint, i.e. root userOps, are checked. Calls from the Gate, other
/// executors and plain incoming calls pass through. Gas is paid before this hook runs, so installing it
/// requires the root validator's paymaster-only mode, which cannot be dropped while the hook is installed.
/// Against a stolen root, guardian recovery wins if the owner clears the thief's schedules (cancelAll)
/// before the guardians' last approval and then at least once per delay until it runs; the owner's gas
/// sponsor must therefore accept only operations the root key alone cannot authorize. Against guardians
/// who turn hostile, the owner's own scheduled cancelRecovery must mature first, so the recovery delay
/// should exceed this delay. A schedule is used up when its userOp runs, even if a try-mode call fails.
/// The root runs its sub-vaults through MortiseSubVaults, so those calls are classified here too: a sweep
/// back to the vault and a call that only tightens a sub-vault or returns its funds or positions run at once.
contract MortiseTimelock is IHook {
    address public constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    uint32 public constant MIN_DELAY = 1 days;
    uint32 public constant MAX_DELAY = 30 days;
    // A matured operation must run within this window, or be scheduled again.
    uint256 public constant GRACE = 14 days;

    // Safe7579 v2.0.0 reads the call type from the first byte of the execution mode.
    bytes1 private constant CALLTYPE_SINGLE = 0x00;
    bytes1 private constant CALLTYPE_BATCH = 0x01;

    address public immutable GATE;
    address public immutable ROOT_VALIDATOR;
    address public immutable SUB_VAULTS;
    address public immutable SIGNER;

    mapping(address vault => bool) public installed;
    mapping(address vault => uint256) public epoch;

    // Settings are keyed by keccak256(vault, epoch) so a reinstall starts from empty settings.
    mapping(bytes32 key => uint32) private _delay;
    mapping(bytes32 key => mapping(address destination => bool)) private _isDestination;
    // Schedules are keyed by keccak256(settings key, schedule nonce); cancelAll moves to a fresh nonce.
    mapping(bytes32 scheduleKey => mapping(bytes32 op => uint256)) private _readyAt;
    mapping(bytes32 key => uint256) private _scheduleNonce;

    event Installed(address indexed vault, uint256 epoch);
    event Uninstalled(address indexed vault);
    event DelaySet(address indexed vault, uint32 delay);
    event DestinationSet(address indexed vault, address indexed destination, bool allowed);
    event Scheduled(address indexed vault, bytes32 indexed op, uint256 readyAt, bytes callData);
    event Cancelled(address indexed vault, bytes32 indexed op);
    event CancelledAll(address indexed vault, uint256 scheduleNonce);
    event Executed(address indexed vault, bytes32 indexed op);

    error ZeroAddress();
    error NotInstalled(address vault);
    error InvalidDelay(uint32 delay);
    error InvalidDestination(address destination);
    error AlreadyScheduled(bytes32 op);
    error NotScheduled(bytes32 op);
    error NotReady(bytes32 op, uint256 readyAt);
    error Expired(bytes32 op);
    error PaymasterRequired(address vault);

    constructor(address gate, address rootValidator, address subVaults, address signer) {
        if (gate == address(0) || rootValidator == address(0) || subVaults == address(0) || signer == address(0)) {
            revert ZeroAddress();
        }
        GATE = gate;
        ROOT_VALIDATOR = rootValidator;
        SUB_VAULTS = subVaults;
        SIGNER = signer;
    }

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    /// @param data abi.encode(uint32 delay, address[] destinations).
    /// @dev The root validator must already require a paymaster: gas is paid before this hook runs, so
    /// without it a stolen root could spend the vault's ETH as fees.
    function onInstall(bytes calldata data) external {
        if (installed[msg.sender]) revert AlreadyInitialized(msg.sender);
        if (!MortiseRootValidator(ROOT_VALIDATOR).isPaymasterOnly(msg.sender)) revert PaymasterRequired(msg.sender);
        installed[msg.sender] = true;
        epoch[msg.sender] += 1;
        emit Installed(msg.sender, epoch[msg.sender]);
        bytes32 key = _key(msg.sender);
        (uint32 delay, address[] memory destinations) = abi.decode(data, (uint32, address[]));
        _setDelay(key, delay);
        for (uint256 i; i < destinations.length; ++i) {
            _setDestination(key, destinations[i], true);
        }
    }

    function onUninstall(bytes calldata) external {
        installed[msg.sender] = false;
        emit Uninstalled(msg.sender);
    }

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_HOOK;
    }

    function isInitialized(address vault) external view returns (bool) {
        return installed[vault];
    }

    /*//////////////////////////////////////////////////////////////
                                 HOOK
    //////////////////////////////////////////////////////////////*/

    /// @dev msgData is Safe7579's calldata: the userOp's callData followed by the 20-byte sender.
    function preCheck(address msgSender, uint256, bytes calldata msgData) external returns (bytes memory) {
        // A vault whose root called onUninstall directly, through a schedule, is treated as uninstalled, so
        // uninstallModule can still remove the hook.
        if (msgSender != ENTRY_POINT || !installed[msg.sender]) return "";
        bytes32 key = _key(msg.sender);
        bytes32 scheduleKey = _scheduleKey(key);

        // A matured schedule runs first, so reading the call to classify it can never block it.
        bytes32 op = keccak256(msgData[:msgData.length - 20]);
        uint256 ready = _readyAt[scheduleKey][op];
        // Delays are days long; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        bool matured = ready != 0 && block.timestamp >= ready && block.timestamp < ready + GRACE;
        if (matured) {
            delete _readyAt[scheduleKey][op];
            emit Executed(msg.sender, op);
            return "";
        }
        if (_isImmediate(msg.sender, key, msgData)) return "";
        if (ready == 0) revert NotScheduled(op);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < ready) revert NotReady(op, ready);
        revert Expired(op);
    }

    /// @dev Every decision is made in preCheck.
    // forge-lint: disable-next-line(empty-block)
    function postCheck(bytes calldata) external pure {}

    /*//////////////////////////////////////////////////////////////
                    SETTINGS (CALLED BY THE VAULT ITSELF)
    //////////////////////////////////////////////////////////////*/

    /// @notice Schedules a root userOp, given as its exact callData. It can run once, after the delay.
    function schedule(bytes calldata callData) external {
        bytes32 key = _activeKey(msg.sender);
        bytes32 scheduleKey = _scheduleKey(key);
        bytes32 op = keccak256(callData);
        uint256 current = _readyAt[scheduleKey][op];
        // forge-lint: disable-next-line(block-timestamp)
        if (current != 0 && block.timestamp < current + GRACE) revert AlreadyScheduled(op);
        uint256 ready = block.timestamp + _delay[key];
        _readyAt[scheduleKey][op] = ready;
        emit Scheduled(msg.sender, op, ready, callData);
    }

    function cancel(bytes32 op) external {
        bytes32 scheduleKey = _scheduleKey(_activeKey(msg.sender));
        if (_readyAt[scheduleKey][op] == 0) revert NotScheduled(op);
        delete _readyAt[scheduleKey][op];
        emit Cancelled(msg.sender, op);
    }

    /// @notice Voids every pending schedule of the vault at once.
    function cancelAll() external {
        bytes32 key = _activeKey(msg.sender);
        uint256 nonce = _scheduleNonce[key] + 1;
        _scheduleNonce[key] = nonce;
        emit CancelledAll(msg.sender, nonce);
    }

    /// @notice Changing the delay, in either direction, has to be scheduled.
    function setDelay(uint32 delay) external {
        _setDelay(_activeKey(msg.sender), delay);
    }

    /// @notice Adding and removing destinations both have to be scheduled.
    function setDestination(address destination, bool allowed) external {
        _setDestination(_activeKey(msg.sender), destination, allowed);
    }

    /*//////////////////////////////////////////////////////////////
                                VIEWS
    //////////////////////////////////////////////////////////////*/

    function delayOf(address vault) external view returns (uint32) {
        return installed[vault] ? _delay[_key(vault)] : 0;
    }

    function isDestination(address vault, address destination) external view returns (bool) {
        return installed[vault] && _isDestination[_key(vault)][destination];
    }

    /// @notice When the operation with this callData hash can run; 0 if it is not scheduled.
    function readyAtOf(address vault, bytes32 op) external view returns (uint256) {
        return installed[vault] ? _readyAt[_scheduleKey(_key(vault))][op] : 0;
    }

    /*//////////////////////////////////////////////////////////////
                            CLASSIFICATION
    //////////////////////////////////////////////////////////////*/

    /// @dev True when the root userOp only tightens the vault or withdraws to registered destinations.
    function _isImmediate(address vault, bytes32 key, bytes calldata msgData) private view returns (bool) {
        bytes4 sel = _selector(msgData);
        if (sel == IERC7579Account.execute.selector) {
            (bytes32 mode, bytes calldata executionCalldata) = _executeArgs(msgData);
            bytes1 callType = mode[0];
            if (callType == CALLTYPE_SINGLE) {
                (address target, uint256 value, bytes calldata callData) = ExecutionLib.decodeSingle(executionCalldata);
                return _isImmediateCall(vault, key, target, value, callData);
            }
            if (callType == CALLTYPE_BATCH) {
                Execution[] calldata calls = ExecutionLib.decodeBatch(executionCalldata);
                if (calls.length == 0) return false;
                for (uint256 i; i < calls.length; ++i) {
                    if (!_isImmediateCall(vault, key, calls[i].target, calls[i].value, calls[i].callData)) {
                        return false;
                    }
                }
                return true;
            }
            return false;
        }
        if (sel == IERC7579Account.uninstallModule.selector) {
            // Removing the Gate drops every agent and module at once; removing the signer stops message signing.
            (uint256 moduleType, address module) = abi.decode(msgData[4:68], (uint256, address));
            return (moduleType == MODULE_TYPE_EXECUTOR && module == GATE)
                || ((moduleType == MODULE_TYPE_VALIDATOR || moduleType == MODULE_TYPE_FALLBACK) && module == SIGNER);
        }
        return false;
    }

    /// @dev Reads execute(bytes32,bytes) arguments from calldata exactly as Solidity's decoder in Safe7579
    /// does: the same offset and length give the same bytes, and anything out of bounds reverts. The same
    /// layout serves MortiseSubVaults.exec(address,bytes).
    function _executeArgs(bytes calldata msgData) private pure returns (bytes32 mode, bytes calldata args) {
        mode = bytes32(msgData[4:36]);
        uint256 start = 4 + uint256(bytes32(msgData[36:68]));
        uint256 length = uint256(bytes32(msgData[start:start + 32]));
        args = msgData[start + 32:start + 32 + length];
    }

    function _isImmediateCall(address vault, bytes32 key, address target, uint256 value, bytes calldata data)
        private
        view
        returns (bool)
    {
        if (target == GATE) return value == 0 && _isGateTightening(vault, data);
        if (target == address(this)) return value == 0 && _isSelfImmediate(data);
        if (target == SUB_VAULTS) return value == 0 && _isSubVaultsImmediate(vault, data);
        // ETH to a registered destination.
        if (data.length == 0) return _isDestination[key][target];
        if (value != 0 || target == vault || target == SAFE7579) return false;
        // A token transfer to a registered destination.
        if (data.length == 68 && _selector(data) == IERC20Transfer.transfer.selector) {
            (address to,) = abi.decode(data[4:], (address, uint256));
            return _isDestination[key][to];
        }
        // One of the vault's positions (an ERC-721) to a registered destination.
        address recipient = _ownTransferRecipient(vault, data);
        return recipient != address(0) && _isDestination[key][recipient];
    }

    function _isGateTightening(address vault, bytes calldata data) private view returns (bool) {
        if (data.length < 4) return false;
        bytes4 sel = _selector(data);
        MortiseGate gate = MortiseGate(GATE);
        if (sel == MortiseGate.setAgent.selector) {
            (address agent, uint64 until) = abi.decode(data[4:], (address, uint64));
            uint64 current = gate.agentUntil(vault, agent);
            return until == 0 || (current != 0 && until <= current);
        }
        if (sel == MortiseGate.setModule.selector) {
            (, bool enabled,) = abi.decode(data[4:], (address, bool, bytes));
            return !enabled;
        }
        if (sel == MortiseGate.setAdapterAccess.selector) {
            (,, bool allowed) = abi.decode(data[4:], (address, address, bool));
            return !allowed;
        }
        if (sel == MortiseGate.setMarket.selector) {
            (,, bool allowed) = abi.decode(data[4:], (address, bytes32, bool));
            return !allowed;
        }
        if (sel == MortiseGate.setCap.selector) {
            (address actor, address token, uint128 limit, uint64 period) =
                abi.decode(data[4:], (address, address, uint128, uint64));
            MortiseGate.Cap memory current = gate.cap(vault, actor, token);
            return period == current.period && limit <= current.limit;
        }
        if (sel == MortiseGate.setOpenMarkets.selector) {
            (,, bool open) = abi.decode(data[4:], (address, address, bool));
            return !open;
        }
        if (sel == MortiseGate.setOpenFloor.selector) {
            (, bool open) = abi.decode(data[4:], (address, bool));
            return !open;
        }
        if (sel == MortiseGate.setMinRate.selector) {
            (address tokenIn, address tokenOut, uint256 rate) = abi.decode(data[4:], (address, address, uint256));
            uint256 current = gate.minRate(vault, tokenIn, tokenOut);
            return current != 0 && rate >= current;
        }
        return sel == MortiseGate.pause.selector || sel == MortiseGate.unlink.selector;
    }

    /// @dev A sweep sends everything to the vault; creating a sub-vault moves nothing. exec runs at once only
    /// when every call tightens the sub-vault's Gate settings or sends funds back to the vault. The batch is
    /// read with the same decoder Safe7579 uses to run it.
    function _isSubVaultsImmediate(address vault, bytes calldata data) private view returns (bool) {
        if (data.length < 4) return false;
        bytes4 sel = _selector(data);
        if (sel == MortiseSubVaults.sweep.selector || sel == MortiseSubVaults.createSubVault.selector) return true;
        if (sel != MortiseSubVaults.exec.selector) return false;
        (bytes32 first, bytes calldata executionCalldata) = _executeArgs(data);
        if (uint256(first) >> 160 != 0) return false;
        address child = address(uint160(uint256(first)));
        Execution[] calldata calls = ExecutionLib.decodeBatch(executionCalldata);
        if (calls.length == 0) return false;
        for (uint256 i; i < calls.length; ++i) {
            if (!_isChildImmediateCall(vault, child, calls[i].target, calls[i].value, calls[i].callData)) {
                return false;
            }
        }
        return true;
    }

    function _isChildImmediateCall(address vault, address child, address target, uint256 value, bytes calldata data)
        private
        view
        returns (bool)
    {
        if (target == GATE) return value == 0 && _isGateTightening(child, data);
        // ETH back to the vault.
        if (data.length == 0) return target == vault;
        if (value != 0 || target == child || target == vault || target == SAFE7579) return false;
        // A token back to the vault.
        if (data.length == 68 && _selector(data) == IERC20Transfer.transfer.selector) {
            (address to,) = abi.decode(data[4:], (address, uint256));
            return to == vault;
        }
        // One of the sub-vault's positions (an ERC-721) back to the vault.
        address recipient = _ownTransferRecipient(child, data);
        return recipient != address(0) && recipient == vault;
    }

    /// @dev The recipient of transferFrom(owner, to, id) or safeTransferFrom(owner, to, id) whose `from` is
    /// `owner`; address(0) for any other call.
    function _ownTransferRecipient(address owner, bytes calldata data) private pure returns (address) {
        if (data.length != 100) return address(0);
        bytes4 sel = _selector(data);
        if (sel != IERC721Exit.transferFrom.selector && sel != IERC721Exit.safeTransferFrom.selector) {
            return address(0);
        }
        (address from, address to,) = abi.decode(data[4:], (address, address, uint256));
        return from == owner ? to : address(0);
    }

    function _isSelfImmediate(bytes calldata data) private pure returns (bool) {
        if (data.length < 4) return false;
        bytes4 sel = _selector(data);
        return sel == this.schedule.selector || sel == this.cancel.selector || sel == this.cancelAll.selector;
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _setDelay(bytes32 key, uint32 delay) private {
        if (delay < MIN_DELAY || delay > MAX_DELAY) revert InvalidDelay(delay);
        _delay[key] = delay;
        emit DelaySet(msg.sender, delay);
    }

    function _setDestination(bytes32 key, address destination, bool allowed) private {
        if (
            destination == address(0) || destination == msg.sender || destination == address(this)
                || destination == GATE || destination == ROOT_VALIDATOR || destination == SAFE7579
                || destination == ENTRY_POINT || destination == SUB_VAULTS || destination == SIGNER
        ) revert InvalidDestination(destination);
        _isDestination[key][destination] = allowed;
        emit DestinationSet(msg.sender, destination, allowed);
    }

    /// @dev The first four bytes; callers check the length first.
    function _selector(bytes calldata data) private pure returns (bytes4 sel) {
        assembly ("memory-safe") {
            sel := and(calldataload(data.offset), shl(224, 0xffffffff))
        }
    }

    function _scheduleKey(bytes32 key) private view returns (bytes32) {
        return keccak256(abi.encode(key, _scheduleNonce[key]));
    }

    function _activeKey(address vault) private view returns (bytes32) {
        if (!installed[vault]) revert NotInstalled(vault);
        return _key(vault);
    }

    function _key(address vault) private view returns (bytes32) {
        return keccak256(abi.encode(vault, epoch[vault]));
    }
}
