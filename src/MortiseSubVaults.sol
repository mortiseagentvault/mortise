// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IExecutor, MODULE_TYPE_EXECUTOR} from "erc7579/interfaces/IERC7579Module.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {
    SAFE7579,
    SAFE_L2_SINGLETON,
    SAFE_PROXY_FACTORY,
    ISafe,
    ISafeProxyFactory,
    ISafe7579Init,
    ModuleInit,
    RegistryInit
} from "./interfaces/ISafe.sol";

interface IGateFamily {
    function proposeParent(address parent) external;
}

interface IERC20Transfer {
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title MortiseSubVaults
/// @notice Creates sub-vaults and lets their parent vault run them. A sub-vault has no root key of its own:
/// its parent is its root, acting through this module. One level only: a sub-vault cannot have sub-vaults.
/// @dev Installed twice per family: on each sub-vault with its parent's address, and on the parent with no
/// data. The parent install is required, because the parent's Gate then refuses any agent call to this
/// module, so a parent's agent can never reach a sub-vault through it.
contract MortiseSubVaults is IExecutor {
    /// @notice Same sealed owner as MortiseFactory: no code, no key, so Safe's own signature check never passes.
    address public constant SEALED_OWNER = address(uint160(uint256(keccak256("Mortise sealed Safe owner"))));

    address public immutable GATE;
    address public immutable CHILD_SETUP;

    mapping(address child => address) public parentOf;
    mapping(address vault => bool) public isParent;
    /// @notice True for sub-vaults this contract created. Any contract can install this module and name a
    /// parent, so an interface should list only these, or check predictSubVault, before a parent accepts one.
    mapping(address child => bool) public isSubVault;

    event SubVaultCreated(address indexed parent, address indexed child, uint256 salt);
    event Swept(address indexed child, address indexed token, uint256 amount);

    error ZeroAddress();
    error InvalidParent(address parent);
    error NotParent(address caller, address child);
    error CallNotAllowed(address target, bytes4 selector);
    error DuplicateToken(address token);
    error TransferFailed(address token);
    error UnexpectedVault(address created, address predicted);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
        CHILD_SETUP = address(new MortiseChildSetup(gate, address(this)));
    }

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    /// @param data Empty on a parent; abi.encode(parent) on a sub-vault.
    function onInstall(bytes calldata data) external {
        if (isParent[msg.sender] || parentOf[msg.sender] != address(0)) revert AlreadyInitialized(msg.sender);
        if (data.length == 0) {
            isParent[msg.sender] = true;
            return;
        }
        address parent = abi.decode(data, (address));
        if (parent == address(0) || parent == msg.sender) revert InvalidParent(parent);
        parentOf[msg.sender] = parent;
    }

    function onUninstall(bytes calldata) external {
        delete isParent[msg.sender];
        delete parentOf[msg.sender];
    }

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_EXECUTOR;
    }

    function isInitialized(address account) external view returns (bool) {
        return isParent[account] || parentOf[account] != address(0);
    }

    /*//////////////////////////////////////////////////////////////
                              SUB-VAULTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Creates the sub-vault of `parent` for this salt, or returns it if it exists. Anyone may pay for
    /// it: the address commits to the parent. The new sub-vault proposes `parent` in the Gate; the link
    /// exists once the parent accepts it.
    function createSubVault(address parent, uint256 salt) external returns (address child) {
        if (parent == address(0)) revert ZeroAddress();
        child = predictSubVault(parent, salt);
        if (isSubVault[child]) return child;
        // Code at this address can only be this sub-vault: the address commits to the parent and the setup.
        isSubVault[child] = true;
        emit SubVaultCreated(parent, child, salt);
        if (child.code.length != 0) return child;
        address created =
            ISafeProxyFactory(SAFE_PROXY_FACTORY).createProxyWithNonce(SAFE_L2_SINGLETON, _initializer(parent), salt);
        if (created != child) revert UnexpectedVault(created, child);
    }

    function predictSubVault(address parent, uint256 salt) public view returns (address) {
        bytes32 create2Salt = keccak256(abi.encodePacked(keccak256(_initializer(parent)), salt));
        bytes32 codeHash = keccak256(
            abi.encodePacked(
                ISafeProxyFactory(SAFE_PROXY_FACTORY).proxyCreationCode(), uint256(uint160(SAFE_L2_SINGLETON))
            )
        );
        return
            address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), SAFE_PROXY_FACTORY, create2Salt, codeHash))))
            );
    }

    /// @notice Runs calls as the sub-vault. Only its parent may call. The sub-vault never calls itself, Safe7579
    /// or this module, so it cannot change its own modules: it keeps no other root, no other executor and no
    /// hook, and can never drop its parent.
    /// @param executionCalldata abi.encode(Execution[]), passed to the sub-vault unchanged.
    function exec(address child, bytes calldata executionCalldata) external returns (bytes[] memory results) {
        _checkParent(child);
        Execution[] calldata calls = ExecutionLib.decodeBatch(executionCalldata);
        for (uint256 i; i < calls.length; ++i) {
            _checkCall(child, calls[i]);
        }
        results = IERC7579Account(child).executeFromExecutor(ModeLib.encodeSimpleBatch(), executionCalldata);
    }

    /// @notice Moves the sub-vault's whole balance of each token to its parent; address(0) is ETH.
    /// @return amounts What the sub-vault sent, per token; a token that takes a fee delivers less.
    function sweep(address child, address[] calldata tokens) external returns (uint256[] memory amounts) {
        _checkParent(child);
        amounts = new uint256[](tokens.length);
        Execution[] memory calls = new Execution[](tokens.length);
        uint256 n = 0;
        for (uint256 i; i < tokens.length; ++i) {
            address token = tokens[i];
            for (uint256 j; j < i; ++j) {
                if (tokens[j] == token) revert DuplicateToken(token);
            }
            if (token == address(0)) {
                amounts[i] = child.balance;
                if (amounts[i] != 0) calls[n++] = Execution(msg.sender, amounts[i], "");
            } else {
                if (token == child || token == SAFE7579 || token == address(this)) {
                    revert CallNotAllowed(token, IERC20Transfer.transfer.selector);
                }
                amounts[i] = SafeTransferLib.balanceOf(token, child);
                if (amounts[i] != 0) {
                    calls[n++] = Execution(token, 0, abi.encodeCall(IERC20Transfer.transfer, (msg.sender, amounts[i])));
                }
            }
        }
        if (n == 0) return amounts;
        // Drop the unused tail: the batch holds only the n calls built above.
        assembly ("memory-safe") {
            mstore(calls, n)
        }
        for (uint256 i; i < tokens.length; ++i) {
            // Only balanceOf reads, made with STATICCALL, come before this log.
            // forge-lint: disable-next-line(reentrancy-events)
            if (amounts[i] != 0) emit Swept(child, tokens[i], amounts[i]);
        }
        bytes[] memory results =
            IERC7579Account(child).executeFromExecutor(ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(calls));
        for (uint256 i; i < n; ++i) {
            bytes memory ret = results[i];
            // A token that returns data must return true; one that returns nothing must have reverted on failure.
            if (calls[i].callData.length != 0 && ret.length != 0 && !(ret.length == 32 && abi.decode(ret, (bool)))) {
                revert TransferFailed(calls[i].target);
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev The caller must be the child's parent, a parent itself (not a sub-vault), with this module installed,
    /// so its Gate keeps its agents away from this module.
    function _checkParent(address child) private view {
        address parent = parentOf[child];
        if (
            parent == address(0) || msg.sender != parent || !isParent[parent]
                || !IERC7579Account(parent).isModuleInstalled(MODULE_TYPE_EXECUTOR, address(this), "")
        ) revert NotParent(msg.sender, child);
    }

    function _checkCall(address child, Execution calldata c) internal view {
        if (c.target == child || c.target == SAFE7579 || c.target == address(this)) {
            revert CallNotAllowed(c.target, c.callData.length >= 4 ? bytes4(c.callData[:4]) : bytes4(0));
        }
    }

    function _initializer(address parent) private view returns (bytes memory) {
        address[] memory owners = new address[](1);
        owners[0] = SEALED_OWNER;
        bytes memory setupData = abi.encodeCall(MortiseChildSetup.setup, (parent));
        return
            abi.encodeCall(
                ISafe.setup, (owners, 1, CHILD_SETUP, setupData, SAFE7579, address(0), 0, payable(address(0)))
            );
    }
}

/// @title MortiseChildSetup
/// @notice Runs inside Safe.setup of a sub-vault through DELEGATECALL: enables Safe7579, installs the Gate and
/// MortiseSubVaults with the parent's address and no validator, then proposes the parent in the Gate.
contract MortiseChildSetup {
    address public immutable GATE;
    address public immutable SUB_VAULTS;
    address private immutable SELF;

    error OnlyDelegatecall();
    error ZeroAddress();
    error NoSafe7579();

    constructor(address gate, address subVaults) {
        if (gate == address(0) || subVaults == address(0)) revert ZeroAddress();
        GATE = gate;
        SUB_VAULTS = subVaults;
        SELF = address(this);
    }

    function setup(address parent) external {
        if (address(this) == SELF) revert OnlyDelegatecall();
        // Without Safe7579 the calls below would succeed doing nothing and leave a sub-vault no one can run.
        if (SAFE7579.code.length == 0) revert NoSafe7579();
        ISafe(address(this)).enableModule(SAFE7579);

        ModuleInit[] memory modules = new ModuleInit[](2);
        modules[0] = ModuleInit({module: GATE, initData: "", moduleType: MODULE_TYPE_EXECUTOR});
        modules[1] = ModuleInit({module: SUB_VAULTS, initData: abi.encode(parent), moduleType: MODULE_TYPE_EXECUTOR});
        RegistryInit memory noRegistry = RegistryInit({registry: address(0), attesters: new address[](0), threshold: 0});
        ISafe7579Init(address(this)).initializeAccount(modules, noRegistry);
        IGateFamily(GATE).proposeParent(parent);
    }
}
