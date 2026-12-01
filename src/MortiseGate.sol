// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    IExecutor,
    MODULE_TYPE_VALIDATOR,
    MODULE_TYPE_EXECUTOR,
    MODULE_TYPE_HOOK,
    MODULE_TYPE_PREVALIDATION_HOOK_ERC1271,
    MODULE_TYPE_PREVALIDATION_HOOK_ERC4337
} from "erc7579/interfaces/IERC7579Module.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {ReentrancyGuardTransient} from "solady/utils/ReentrancyGuardTransient.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {
    Action,
    CallRule,
    Plan,
    IMortiseAdapter,
    IMortiseModule,
    ANY_TOKEN,
    ANY_FAMILY_VAULT
} from "./interfaces/IMortise.sol";
import {SAFE7579, SAFE_GUARD_SLOT, ISafe} from "./interfaces/ISafe.sol";

interface IERC20Allowance {
    function allowance(address owner, address spender) external view returns (uint256);
}

interface IPermit2Allowance {
    // Same ABI as Permit2's (uint160 amount, uint48 expiration, uint48 nonce) return values.
    struct PackedAllowance {
        uint160 amount;
        uint48 expiration;
        uint48 nonce;
    }

    function allowance(address owner, address token, address spender) external view returns (PackedAllowance memory);
}

/// @title MortiseGate
/// @notice The only executor of a Mortise vault. Agents and catalog modules propose actions; the Gate
/// checks each one against the vault's own settings and runs it through an allowed adapter.
/// @dev Settings change only when the vault itself calls, i.e. when the root signs. The one exception is the
/// vault's pauser, which can only pause.
contract MortiseGate is IExecutor, ReentrancyGuardTransient {
    address public constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address public constant ENTRY_POINT = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    address private constant ETH = address(0);
    // Robinhood Chain WETH, treated as the twin of ETH when deciding whether the owner priced a pair.
    address private constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    bytes4 private constant ERC20_APPROVE = 0x095ea7b3; // approve(address,uint256)
    bytes4 private constant PERMIT2_APPROVE = 0x87517c45; // approve(address,address,uint160,uint48)

    struct Cap {
        uint128 limit;
        uint128 used;
        uint64 period;
        uint64 windowStart;
    }

    mapping(address vault => bool) public installed;
    mapping(address vault => uint256) public epoch;
    mapping(address vault => address) public parentVault;
    mapping(address vault => address) public proposedParent;
    mapping(address vault => uint256) public childCount;
    // The parent's epoch when it accepted the child; the link lapses once the parent removes the Gate.
    mapping(address vault => uint256) public parentEpoch;

    // Settings are keyed by keccak256(vault, epoch) so a reinstall starts from empty settings.
    // An agent acts while block.timestamp < its time; 0 means not an agent.
    mapping(bytes32 key => mapping(address agent => uint64)) private _agentUntil;
    mapping(bytes32 key => mapping(address module => bool)) private _isModule;
    mapping(bytes32 key => mapping(address module => bytes)) private _moduleState;
    mapping(bytes32 key => mapping(address actor => mapping(address adapter => bool))) private _canUse;
    mapping(bytes32 key => mapping(address adapter => mapping(bytes32 market => bool))) private _isMarket;
    mapping(bytes32 key => mapping(address actor => mapping(address token => Cap))) private _caps;
    mapping(bytes32 key => mapping(address tokenIn => mapping(address tokenOut => uint256))) private _minRate;
    mapping(bytes32 key => bool) private _paused;
    mapping(bytes32 key => address) private _pauser;
    // Open trading. An actor with open markets on an adapter may use any market the adapter accepts; an actor
    // with an open floor may swap pairs that have no floor. Caps always apply, and a set floor always holds.
    mapping(bytes32 key => mapping(address actor => mapping(address adapter => bool))) private _openMarkets;
    mapping(bytes32 key => mapping(address actor => bool)) private _openFloor;

    event Installed(address indexed vault, uint256 epoch);
    event Uninstalled(address indexed vault);
    event AgentSet(address indexed vault, address indexed agent, uint64 until);
    event ModuleSet(address indexed vault, address indexed module, bool enabled);
    event AdapterAccessSet(address indexed vault, address indexed actor, address indexed adapter, bool allowed);
    event MarketSet(address indexed vault, address indexed adapter, bytes32 indexed market, bool allowed);
    event CapSet(address indexed vault, address indexed actor, address indexed token, uint128 limit, uint64 period);
    event MinRateSet(address indexed vault, address indexed tokenIn, address indexed tokenOut, uint256 rate);
    event OpenMarketsSet(address indexed vault, address indexed actor, address indexed adapter, bool open);
    event OpenFloorSet(address indexed vault, address indexed actor, bool open);
    event ProposedParentSet(address indexed child, address indexed proposedParent);
    event FamilyLinked(address indexed child, address indexed parentVault, uint256 childCount);
    event FamilyUnlinked(address indexed child, address indexed parentVault, uint256 childCount);
    event ActionExecuted(address indexed vault, address indexed actor, address indexed adapter, bytes32 market);
    event PauserSet(address indexed vault, address indexed pauser);
    event Paused(address indexed vault, address indexed by);
    event Unpaused(address indexed vault);

    error NotInstalled(address vault);
    error NotAgent(address agent);
    error NotModule(address module);
    error AdapterNotAllowed(address adapter);
    error MarketNotAllowed(address adapter, bytes32 market);
    error EmptyPlan();
    error ForbiddenTarget(address target);
    error UndeclaredEth();
    error UndeclaredToken(address token);
    error BalanceUnreadable(address token);
    error CapExceeded(address token, uint256 used, uint256 limit);
    error InvalidPeriod();
    error SwapNotSettled();
    error NoMinRate(address tokenIn, address tokenOut);
    error BelowMinRate(uint256 spent, uint256 received);
    error AllowanceLeft(address token, address spender);
    error NotProposedParent(address child);
    error NotLinked(address child);
    error DuplicateToken(address token);
    error CallNotAllowed(address target, bytes4 selector);
    error MalformedCall(address target);
    error VaultPaused(address vault);
    error NotPauser(address caller);

    /*//////////////////////////////////////////////////////////////
                               MODULE
    //////////////////////////////////////////////////////////////*/

    function onInstall(bytes calldata) external {
        if (installed[msg.sender]) revert AlreadyInitialized(msg.sender);
        installed[msg.sender] = true;
        epoch[msg.sender] += 1;
        emit Installed(msg.sender, epoch[msg.sender]);
    }

    /// @dev Safe7579 ignores a failed onUninstall, so a root that removes the Gate with too little gas leaves
    /// installed set and the vault's family links live. Only the vault's own root can cause this.
    function onUninstall(bytes calldata) external {
        installed[msg.sender] = false;
        emit Uninstalled(msg.sender);
        address parent = parentVault[msg.sender];
        if (parent != address(0)) {
            delete parentVault[msg.sender];
            delete parentEpoch[msg.sender];
            childCount[parent] -= 1;
            emit FamilyUnlinked(msg.sender, parent, childCount[parent]);
        }
        if (proposedParent[msg.sender] != address(0)) {
            delete proposedParent[msg.sender];
            emit ProposedParentSet(msg.sender, address(0));
        }
    }

    function isModuleType(uint256 moduleTypeId) external pure returns (bool) {
        return moduleTypeId == MODULE_TYPE_EXECUTOR;
    }

    function isInitialized(address vault) external view returns (bool) {
        return installed[vault];
    }

    /*//////////////////////////////////////////////////////////////
                              EXECUTION
    //////////////////////////////////////////////////////////////*/

    /// @notice Runs actions proposed by an agent of the vault. The agent pays its own gas.
    /// @return results The return data of every call, per action.
    function execute(address vault, Action[] calldata actions)
        external
        nonReentrant
        returns (bytes[][] memory results)
    {
        bytes32 key = _activeKey(vault);
        if (_paused[key]) revert VaultPaused(vault);
        if (!_isLiveAgent(key, msg.sender)) revert NotAgent(msg.sender);
        results = new bytes[][](actions.length);
        for (uint256 i; i < actions.length; ++i) {
            results[i] = _runAction(vault, key, msg.sender, actions[i].adapter, actions[i].data);
        }
    }

    /// @notice Runs whatever an enabled catalog module proposes now. The module is told who called, so it can
    /// limit who may run it; otherwise anyone may trigger it.
    /// @return results The return data of every call, per action.
    function trigger(address vault, address module) external nonReentrant returns (bytes[][] memory results) {
        bytes32 key = _activeKey(vault);
        if (_paused[key]) revert VaultPaused(vault);
        if (!_isModule[key][module]) revert NotModule(module);
        (Action[] memory actions, bytes memory nextState) =
            IMortiseModule(module).propose(vault, msg.sender, _moduleState[key][module]);
        _moduleState[key][module] = nextState;
        results = new bytes[][](actions.length);
        for (uint256 i; i < actions.length; ++i) {
            results[i] = _runAction(vault, key, module, actions[i].adapter, actions[i].data);
        }
    }

    function _runAction(address vault, bytes32 key, address actor, address adapter, bytes memory data)
        private
        returns (bytes[] memory results)
    {
        if (!_canUse[key][actor][adapter]) revert AdapterNotAllowed(adapter);
        Plan memory p = IMortiseAdapter(adapter).plan(vault, data);
        if (!_isMarket[key][adapter][p.market] && !_openMarkets[key][actor][adapter]) {
            revert MarketNotAllowed(adapter, p.market);
        }
        if (p.calls.length == 0) revert EmptyPlan();

        _requireUnique(p.tokens);
        _checkCalls(vault, adapter, p);

        uint256[] memory before = _balances(vault, p.tokens);
        // Logged before the calls; nonReentrant and the target check keep the log order intact.
        // forge-lint: disable-next-line(reentrancy-events)
        emit ActionExecuted(vault, actor, adapter, p.market);
        results =
            IERC7579Account(vault).executeFromExecutor(ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(p.calls));
        uint256[] memory afterward = _balances(vault, p.tokens);

        for (uint256 i; i < p.tokens.length; ++i) {
            if (afterward[i] < before[i]) _charge(key, actor, p.tokens[i], before[i] - afterward[i]);
        }
        if (p.isSwap) _checkSwap(key, actor, p, before, afterward);
        _checkApprovals(vault, p.calls);
    }

    /// @dev Every call must match one of the adapter's rules, carry ETH only when ETH is declared, and never
    /// target the vault, the Gate, Safe7579, the EntryPoint, a validator, executor, hook or pre-validation
    /// hook of the vault, or a Safe module or the guard of the vault. Fallback handlers are not checked:
    /// Safe7579 looks them up by selector, so the Gate cannot list them. The Gate supports vaults on Safe
    /// v1.4.1 with Safe7579, as the factory creates them; on other accounts these checks revert.
    function _checkCalls(address vault, address adapter, Plan memory p) internal view {
        CallRule[] memory rules = IMortiseAdapter(adapter).rules();
        bool ethDeclared = _contains(p.tokens, ETH);
        for (uint256 i; i < p.calls.length; ++i) {
            Execution memory c = p.calls[i];
            if (_isForbidden(vault, c.target)) revert ForbiddenTarget(c.target);
            if (c.value != 0 && !ethDeclared) revert UndeclaredEth();
            bytes4 sel = _selector(c);
            if (!_matches(vault, rules, p.tokens, c.target, sel)) revert CallNotAllowed(c.target, sel);
        }
    }

    function _isForbidden(address vault, address target) private view returns (bool) {
        if (
            target == vault || target == address(this) || target == address(0) || target == SAFE7579
                || target == ENTRY_POINT
        ) return true;
        IERC7579Account account = IERC7579Account(vault);
        if (
            account.isModuleInstalled(MODULE_TYPE_VALIDATOR, target, "")
                || account.isModuleInstalled(MODULE_TYPE_EXECUTOR, target, "")
                || account.isModuleInstalled(MODULE_TYPE_HOOK, target, "")
        ) return true;
        // Safe7579 reads the pre-validation hook type from the context.
        uint256 erc1271 = MODULE_TYPE_PREVALIDATION_HOOK_ERC1271;
        uint256 erc4337 = MODULE_TYPE_PREVALIDATION_HOOK_ERC4337;
        if (
            account.isModuleInstalled(erc1271, target, abi.encode(erc1271))
                || account.isModuleInstalled(erc4337, target, abi.encode(erc4337))
        ) return true;
        ISafe safe = ISafe(vault);
        if (safe.isModuleEnabled(target)) return true;
        uint256 guard = abi.decode(safe.getStorageAt(uint256(SAFE_GUARD_SLOT), 1), (uint256));
        // Truncating is the point: the Safe uses the low 160 bits of the slot as the guard.
        // forge-lint: disable-next-line(unsafe-typecast)
        return address(uint160(guard)) == target;
    }

    function _matches(address vault, CallRule[] memory rules, address[] memory tokens, address target, bytes4 sel)
        private
        view
        returns (bool)
    {
        for (uint256 i; i < rules.length; ++i) {
            CallRule memory r = rules[i];
            if (r.selector != sel) continue;
            if (r.target == ANY_TOKEN) {
                if (_contains(tokens, target)) return true;
            } else if (r.target == ANY_FAMILY_VAULT) {
                if (_isFamily(vault, target)) return true;
            } else if (r.target == target) {
                return true;
            }
        }
        return false;
    }

    function _checkSwap(bytes32 key, address actor, Plan memory p, uint256[] memory before, uint256[] memory afterward)
        internal
        view
    {
        uint256 i = _indexOf(p.tokens, p.swapIn);
        uint256 o = _indexOf(p.tokens, p.swapOut);
        if (i == o || afterward[i] >= before[i] || afterward[o] <= before[o]) revert SwapNotSettled();
        uint256 spent = before[i] - afterward[i];
        uint256 received = afterward[o] - before[o];
        uint256 rate = _minRate[key][p.swapIn][p.swapOut];
        if (rate == 0) {
            // With an open floor, a pair the owner never priced, in either direction or through the ETH and
            // WETH twins, trades at the price the agent accepts. A pair priced only one way needs its own rate.
            if (_openFloor[key][actor] && !_isPriced(key, p.swapIn, p.swapOut)) return;
            revert NoMinRate(p.swapIn, p.swapOut);
        }
        // rate is the minimum amount of swapOut per 1e36 raw units of swapIn: fine enough for a token worth a
        // trillionth of a cent sold into a 6-decimal stablecoin. Amounts whose products overflow are refused.
        if (received * 1e36 < spent * rate) revert BelowMinRate(spent, received);
    }

    /// @dev True when the owner set a rate for the pair in either direction, counting ETH and WETH as one token.
    function _isPriced(bytes32 key, address a, address b) internal view returns (bool) {
        address a2 = _twin(a);
        address b2 = _twin(b);
        return _minRate[key][a][b] != 0 || _minRate[key][b][a] != 0 || _minRate[key][a2][b] != 0
            || _minRate[key][b][a2] != 0 || _minRate[key][a][b2] != 0 || _minRate[key][b2][a] != 0
            || _minRate[key][a2][b2] != 0 || _minRate[key][b2][a2] != 0;
    }

    function _twin(address token) private pure returns (address) {
        if (token == ETH) return WETH;
        if (token == WETH) return ETH;
        return token;
    }

    /// @dev Every ERC-20 approve and every Permit2 approve in the plan must be fully spent by its end.
    function _checkApprovals(address vault, Execution[] memory calls) internal view {
        for (uint256 i; i < calls.length; ++i) {
            Execution memory c = calls[i];
            bytes4 sel = _selector(c);
            if (sel == ERC20_APPROVE) {
                address spender = _addressArg(c, 0);
                if (IERC20Allowance(c.target).allowance(vault, spender) != 0) revert AllowanceLeft(c.target, spender);
            } else if (c.target == PERMIT2 && sel == PERMIT2_APPROVE) {
                address token = _addressArg(c, 0);
                address spender = _addressArg(c, 1);
                if (IPermit2Allowance(PERMIT2).allowance(vault, token, spender).amount != 0) {
                    revert AllowanceLeft(token, spender);
                }
            }
        }
    }

    function _charge(bytes32 key, address actor, address token, uint256 amount) internal {
        Cap storage c = _caps[key][actor][token];
        // Caps are time windows by design; a few seconds of sequencer drift do not matter here.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= uint256(c.windowStart) + c.period) {
            c.windowStart = SafeCastLib.toUint64(block.timestamp);
            c.used = 0;
        }
        uint256 used = uint256(c.used) + amount;
        if (used > c.limit) revert CapExceeded(token, used, c.limit);
        c.used = SafeCastLib.toUint128(used);
    }

    function _balances(address vault, address[] memory tokens) private view returns (uint256[] memory b) {
        b = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            if (tokens[i] == ETH) {
                b[i] = vault.balance;
            } else {
                (bool ok, uint256 amount) = SafeTransferLib.checkBalanceOf(tokens[i], vault);
                if (!ok) revert BalanceUnreadable(tokens[i]);
                b[i] = amount;
            }
        }
    }

    /*//////////////////////////////////////////////////////////////
                    SETTINGS (CALLED BY THE VAULT ITSELF)
    //////////////////////////////////////////////////////////////*/

    /// @notice Lets `agent` act until `until` (a unix time). 0 removes the agent; type(uint64).max never expires.
    function setAgent(address agent, uint64 until) external {
        _agentUntil[_activeKey(msg.sender)][agent] = until;
        emit AgentSet(msg.sender, agent, until);
    }

    function setModule(address module, bool enabled, bytes calldata initState) external {
        bytes32 key = _activeKey(msg.sender);
        _isModule[key][module] = enabled;
        _moduleState[key][module] = enabled ? initState : bytes("");
        emit ModuleSet(msg.sender, module, enabled);
    }

    function setAdapterAccess(address actor, address adapter, bool allowed) external {
        _canUse[_activeKey(msg.sender)][actor][adapter] = allowed;
        emit AdapterAccessSet(msg.sender, actor, adapter, allowed);
    }

    function setMarket(address adapter, bytes32 market, bool allowed) external {
        _isMarket[_activeKey(msg.sender)][adapter][market] = allowed;
        emit MarketSet(msg.sender, adapter, market, allowed);
    }

    function setCap(address actor, address token, uint128 limit, uint64 period) external {
        if (period == 0) revert InvalidPeriod();
        Cap storage c = _caps[_activeKey(msg.sender)][actor][token];
        // A new period starts a fresh window at the next spend.
        if (c.period != period) {
            c.period = period;
            c.windowStart = 0;
            c.used = 0;
        }
        c.limit = limit;
        emit CapSet(msg.sender, actor, token, limit, period);
    }

    /// @notice The least `tokenOut` a swap of `tokenIn` must return, in raw units per 1e36 raw units of tokenIn;
    /// 0 removes the floor.
    function setMinRate(address tokenIn, address tokenOut, uint256 rate) external {
        _minRate[_activeKey(msg.sender)][tokenIn][tokenOut] = rate;
        emit MinRateSet(msg.sender, tokenIn, tokenOut, rate);
    }

    /// @notice Lets `actor` use any market `adapter` accepts, not only the markets set with setMarket. What that
    /// covers depends on the adapter: pools of the official Uniswap v3 factory, any Pons V2 curve or Flap pair,
    /// but any Uniswap v4 pool with any hook and any Morpho Blue market with any oracle, which the actor may
    /// have made itself. The actor's caps bound what it can lose each period. With open markets, a rate the
    /// owner set becomes the price the actor can trade at, so rates should sit close to the market. Meant for a
    /// sub-vault funded for open trading. For a module, the flag applies to whoever the module lets trigger it.
    function setOpenMarkets(address actor, address adapter, bool open) external {
        _openMarkets[_activeKey(msg.sender)][actor][adapter] = open;
        emit OpenMarketsSet(msg.sender, actor, adapter, open);
    }

    /// @notice Lets `actor` swap pairs the owner never priced, at the price it accepts: a pair with a rate in
    /// either direction, or through the ETH and WETH twins, still needs a rate for each direction traded. The
    /// actor's caps still bound what it can spend, and a route through an unpriced token is open too. To stop an
    /// actor at once, turn this off: adding a first rate to a pair waits for the timelock.
    function setOpenFloor(address actor, bool open) external {
        _openFloor[_activeKey(msg.sender)][actor] = open;
        emit OpenFloorSet(msg.sender, actor, open);
    }

    /// @notice Names the one address, besides the vault, that may pause it. address(0) removes it.
    function setPauser(address newPauser) external {
        _pauser[_activeKey(msg.sender)] = newPauser;
        emit PauserSet(msg.sender, newPauser);
    }

    /// @notice Freezes every agent and module of the vault. The root can still move funds directly.
    function pause(address vault) external {
        bytes32 key = _activeKey(vault);
        address p = _pauser[key];
        // Without the zero check, an unset pauser would match a caller of address(0).
        if (msg.sender != vault && (msg.sender != p || p == address(0))) revert NotPauser(msg.sender);
        _paused[key] = true;
        emit Paused(vault, msg.sender);
    }

    /// @notice Only the vault itself, i.e. its root, lifts a pause.
    function unpause() external {
        _paused[_activeKey(msg.sender)] = false;
        emit Unpaused(msg.sender);
    }

    /// @notice A sub-vault names its parent; the link exists once the parent accepts.
    function proposeParent(address parent) external {
        _activeKey(msg.sender);
        proposedParent[msg.sender] = parent;
        emit ProposedParentSet(msg.sender, parent);
    }

    function acceptChild(address child) external {
        _activeKey(msg.sender);
        // One level only: the parent has no parent, the child has no parent and no children, and a vault
        // is never its own parent.
        if (
            child == msg.sender || proposedParent[child] != msg.sender || parentVault[msg.sender] != address(0)
                || parentVault[child] != address(0) || childCount[child] != 0
        ) revert NotProposedParent(child);
        delete proposedParent[child];
        parentVault[child] = msg.sender;
        parentEpoch[child] = epoch[msg.sender];
        childCount[msg.sender] += 1;
        emit ProposedParentSet(child, address(0));
        emit FamilyLinked(child, msg.sender, childCount[msg.sender]);
    }

    /// @notice Either side can end the link.
    function unlink(address child) external {
        address parent = parentVault[child];
        if (parent == address(0) || (msg.sender != child && msg.sender != parent)) revert NotLinked(child);
        delete parentVault[child];
        delete parentEpoch[child];
        childCount[parent] -= 1;
        emit FamilyUnlinked(child, parent, childCount[parent]);
    }

    /*//////////////////////////////////////////////////////////////
                                VIEWS
    //////////////////////////////////////////////////////////////*/

    function isFamily(address a, address b) external view returns (bool) {
        if (a == address(0) || b == address(0)) return false;
        return a == b || _isFamily(a, b);
    }

    /// @notice The child's parent while the link counts, or address(0). parentVault keeps a link that lapsed
    /// because the parent removed the Gate, until either side unlinks.
    function liveParent(address child) external view returns (address) {
        return _liveParent(child);
    }

    function isAgent(address vault, address agent) external view returns (bool) {
        return installed[vault] && _isLiveAgent(_key(vault), agent);
    }

    function agentUntil(address vault, address agent) external view returns (uint64) {
        return _agentUntil[_key(vault)][agent];
    }

    function isPaused(address vault) external view returns (bool) {
        return installed[vault] && _paused[_key(vault)];
    }

    function pauser(address vault) external view returns (address) {
        return _pauser[_key(vault)];
    }

    function isModule(address vault, address module) external view returns (bool) {
        return installed[vault] && _isModule[_key(vault)][module];
    }

    function moduleState(address vault, address module) external view returns (bytes memory) {
        return _moduleState[_key(vault)][module];
    }

    function canUse(address vault, address actor, address adapter) external view returns (bool) {
        return installed[vault] && _canUse[_key(vault)][actor][adapter];
    }

    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool) {
        return installed[vault] && _isMarket[_key(vault)][adapter][market];
    }

    function cap(address vault, address actor, address token) external view returns (Cap memory) {
        return _caps[_key(vault)][actor][token];
    }

    function minRate(address vault, address tokenIn, address tokenOut) external view returns (uint256) {
        return _minRate[_key(vault)][tokenIn][tokenOut];
    }

    function hasOpenMarkets(address vault, address actor, address adapter) external view returns (bool) {
        return installed[vault] && _openMarkets[_key(vault)][actor][adapter];
    }

    function hasOpenFloor(address vault, address actor) external view returns (bool) {
        return installed[vault] && _openFloor[_key(vault)][actor];
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _activeKey(address vault) private view returns (bytes32) {
        if (!installed[vault]) revert NotInstalled(vault);
        return _key(vault);
    }

    function _key(address vault) internal view returns (bytes32) {
        return keccak256(abi.encode(vault, epoch[vault]));
    }

    function _isLiveAgent(bytes32 key, address agent) private view returns (bool) {
        // Agent access is granted for hours or days; seconds of sequencer drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        return block.timestamp < _agentUntil[key][agent];
    }

    /// @dev True when a and b are different vaults of the same family.
    function _isFamily(address a, address b) private view returns (bool) {
        // Without this, a vault with no live parent would match address(0) through pa == b.
        if (a == b || a == address(0) || b == address(0)) return false;
        address pa = _liveParent(a);
        address pb = _liveParent(b);
        return pa == b || pb == a || (pa != address(0) && pa == pb);
    }

    /// @dev The child's parent, or address(0) once the parent has removed the Gate since it accepted the child.
    function _liveParent(address child) private view returns (address p) {
        p = parentVault[child];
        if (p != address(0) && (!installed[p] || parentEpoch[child] != epoch[p])) p = address(0);
    }

    /// @dev The first four bytes of the call data, or bytes4(0) for empty call data. A selector of zero is
    /// kept for empty call data, so call data that starts with four zero bytes is refused.
    function _selector(Execution memory c) private pure returns (bytes4 sel) {
        bytes memory data = c.callData;
        if (data.length == 0) return bytes4(0);
        if (data.length < 4) revert MalformedCall(c.target);
        assembly ("memory-safe") {
            sel := and(mload(add(data, 32)), shl(224, 0xffffffff))
        }
        if (sel == bytes4(0)) revert MalformedCall(c.target);
    }

    /// @dev The address in argument slot `index` of the call data.
    function _addressArg(Execution memory c, uint256 index) private pure returns (address arg) {
        bytes memory data = c.callData;
        if (data.length < 36 + 32 * index) revert MalformedCall(c.target);
        assembly ("memory-safe") {
            arg := and(mload(add(add(data, 36), mul(index, 32))), 0xffffffffffffffffffffffffffffffffffffffff)
        }
    }

    function _contains(address[] memory list, address item) private pure returns (bool) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == item) return true;
        }
        return false;
    }

    function _requireUnique(address[] memory list) private pure {
        for (uint256 i; i < list.length; ++i) {
            for (uint256 j = i + 1; j < list.length; ++j) {
                if (list[i] == list[j]) revert DuplicateToken(list[i]);
            }
        }
    }

    function _indexOf(address[] memory list, address item) private pure returns (uint256) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == item) return i;
        }
        revert UndeclaredToken(item);
    }

    /// @dev Robinhood Chain supports TSTORE (checked 29 Nov 2026), so the guard uses transient storage.
    function _useTransientReentrancyGuardOnlyOnMainnet() internal pure override returns (bool) {
        return false;
    }
}
