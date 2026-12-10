// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";

interface IGateMarkets {
    function isMarket(address vault, address adapter, bytes32 market) external view returns (bool);
}

/// @notice How one argument word of a listed function is limited.
/// Equal: the word must be `value`. AtMost and AtLeast: the word, read as uint256, must not exceed, or must
/// reach, `value`. SignedAtMost and SignedAtLeast: the same, read as int256. Vault: the word must be the
/// acting vault's address (`value` must be zero). Two rules on one word make a range. A lower bound needs an
/// upper bound of the same kind on the same word: a target that narrows the word without checking it (a
/// uint8 read from raw call data, an unchecked uint96(x)) would otherwise see a small number above the
/// bound. For a narrow type, set the upper bound to the type's maximum.
enum Check {
    Equal,
    AtMost,
    AtLeast,
    SignedAtMost,
    SignedAtLeast,
    Vault
}

/// @notice A limit on argument word `index` (0 is the first word after the selector).
struct ArgRule {
    uint8 index;
    Check check;
    bytes32 value;
}

/// @notice One function an agent may call through the adapter.
/// @param target The contract called.
/// @param selector The function. bytes4(0) means a call with empty call data (a plain ETH send).
/// @param words Number of 32-byte argument words. Call data must be exactly 4 + 32 * words bytes. Words
/// without a rule are free, and that includes the offset, length and content words of a dynamic argument.
/// @param maxValue Most ETH one call may carry. Zero means no ETH.
/// @param minInterval Seconds that must pass between two calls of this function (target and selector) by one
/// vault. Zero means none. When a function is listed more than once, the longest interval among its entries
/// applies to all of them, and they share one clock.
/// @param args Limits on argument words, in increasing index order; several rules on one word must all hold.
struct CallSpec {
    address target;
    bytes4 selector;
    uint8 words;
    uint256 maxValue;
    uint32 minInterval;
    ArgRule[] args;
}

/// @notice One call in an action: which listed function, the ETH it carries, and its argument words.
struct Step {
    uint256 spec;
    uint256 value;
    bytes args;
}

/// @title MortiseCallAdapter
/// @notice Lets an agent of the vault call a fixed list of functions on other contracts, such as a keeper
/// function of a protocol the vault administers. The list, the argument limits and the ETH limits are set when
/// the adapter is created and never change. Each function is turned on per vault with the Gate's setMarket
/// (market = marketOf(index)); open markets do not turn on any function.
/// @dev Action data: abi.encode(Step[]), one or more calls run in order as one batch. The tokens in `watched`,
/// plus any the vault adds with setVaultTokens, are measured around each action, so an outflow counts against
/// the agent's cap for that token; ETH is added when a call carries value.
/// Common functions that move, approve or hand over assets, ownership, roles or upgrades, and common call
/// wrappers (multicall, execute, Safe transactions, timelock schedule) are refused at creation, so those stay
/// on the vault's root path. That list is a safety net, not a proof: whoever lists a function decides that
/// its free arguments cannot hurt the vault or the contract it administers. Being made by the factory says
/// that these creation checks passed, not that the list is safe; read spec(i) for what an instance allows.
/// Targets are fixed by address: a target behind an upgradeable proxy runs whatever code its admin sets.
/// Each listed function adds storage writes at creation, so very large lists may not fit in one block.
contract MortiseCallAdapter is IMortiseAdapter {
    uint256 public constant MAX_SPECS = 64;
    uint256 public constant MAX_WORDS = 32;
    uint256 public constant MAX_WATCHED = 16;

    address public immutable GATE;

    struct Spec {
        address target;
        bytes4 selector;
        uint8 words;
        uint256 maxValue;
        uint32 minInterval;
    }

    Spec[] private _specs;
    mapping(uint256 index => ArgRule[]) private _args;
    CallRule[] private _rules;
    address[] private _watched;
    mapping(address vault => address[]) private _vaultTokens;
    mapping(address vault => mapping(bytes32 fn => uint256)) private _lastCall;

    event VaultTokensSet(address indexed vault, address[] tokens);

    error ZeroAddress();
    error NoSpecs();
    error TooManySpecs();
    error TooManyWatched();
    error ReservedTarget(address target);
    error NoCode(address target);
    error RefusedSelector(bytes4 selector);
    error TooManyWords(uint8 words);
    error EmptyCallWithArgs();
    error BadArgRule(uint256 spec, uint256 rule);
    error DuplicateWatched(address token);
    error NoSteps();
    error UnknownSpec(uint256 spec);
    error NotEnabled(uint256 spec);
    error ValueTooHigh(uint256 spec, uint256 value);
    error BadArgsLength(uint256 spec);
    error ArgNotAllowed(uint256 spec, uint256 index);
    error SelfTarget();
    error TooSoon(uint256 spec, uint256 readyAt);

    constructor(address gate, CallSpec[] memory specs, address[] memory watched) {
        if (gate == address(0)) revert ZeroAddress();
        if (specs.length == 0) revert NoSpecs();
        if (specs.length > MAX_SPECS) revert TooManySpecs();
        if (watched.length > MAX_WATCHED) revert TooManyWatched();
        GATE = gate;
        for (uint256 i; i < specs.length; ++i) {
            CallSpec memory s = specs[i];
            _checkSpec(i, s);
            uint32 interval = s.minInterval;
            for (uint256 j; j < specs.length; ++j) {
                if (specs[j].target == s.target && specs[j].selector == s.selector && specs[j].minInterval > interval) {
                    interval = specs[j].minInterval;
                }
            }
            _specs.push(Spec(s.target, s.selector, s.words, s.maxValue, interval));
            for (uint256 j; j < s.args.length; ++j) {
                _args[i].push(s.args[j]);
            }
            if (!_hasRule(s.target, s.selector)) _rules.push(CallRule(s.target, s.selector));
            if (interval != 0 && !_hasRule(address(this), MortiseCallAdapter.markCalled.selector)) {
                _rules.push(CallRule(address(this), MortiseCallAdapter.markCalled.selector));
            }
        }
        for (uint256 i; i < watched.length; ++i) {
            address t = watched[i];
            if (t == address(0)) revert ZeroAddress();
            if (t.code.length == 0) revert NoCode(t);
            for (uint256 j; j < i; ++j) {
                if (watched[j] == t) revert DuplicateWatched(t);
            }
            _watched.push(t);
        }
    }

    function rules() external view returns (CallRule[] memory) {
        return _rules;
    }

    function plan(address vault, bytes calldata data) external view returns (Plan memory p) {
        Step[] memory steps = abi.decode(data, (Step[]));
        if (steps.length == 0) revert NoSteps();
        uint256 marks = 0;
        for (uint256 i; i < steps.length; ++i) {
            if (steps[i].spec >= _specs.length) revert UnknownSpec(steps[i].spec);
            if (_specs[steps[i].spec].minInterval != 0) ++marks;
        }
        p.calls = new Execution[](steps.length + marks);
        uint256 k = 0;
        bool eth = false;
        for (uint256 i; i < steps.length; ++i) {
            Step memory st = steps[i];
            Spec memory s = _specs[st.spec];
            bytes32 market = _market(st.spec, s);
            if (!IGateMarkets(GATE).isMarket(vault, address(this), market)) revert NotEnabled(st.spec);
            if (i == 0) p.market = market;
            if (st.value > s.maxValue) revert ValueTooHigh(st.spec, st.value);
            if (st.args.length != uint256(s.words) * 32) revert BadArgsLength(st.spec);
            _checkArgs(vault, st.spec, st.args);
            if (s.minInterval != 0) {
                uint256 readyAt = _readyAt(vault, s);
                // forge-lint: disable-next-line(block-timestamp)
                if (block.timestamp < readyAt) revert TooSoon(st.spec, readyAt);
                // The vault itself records the call, so the interval holds whoever plans the action.
                p.calls[k++] = Execution(address(this), 0, abi.encodeCall(this.markCalled, (st.spec)));
            }
            bytes memory callData = s.selector == bytes4(0) ? bytes("") : bytes.concat(s.selector, st.args);
            p.calls[k++] = Execution(s.target, st.value, callData);
            if (st.value != 0) eth = true;
        }
        address[] storage extra = _vaultTokens[vault];
        uint256 n = _watched.length;
        uint256 m = extra.length;
        p.tokens = new address[](eth ? n + m + 1 : n + m);
        for (uint256 i; i < n; ++i) {
            p.tokens[i] = _watched[i];
        }
        for (uint256 i; i < m; ++i) {
            p.tokens[n + i] = extra[i];
        }
        if (eth) p.tokens[n + m] = address(0);
    }

    /// @notice Records that the calling vault runs listed entry `index` now, and refuses if the minimum interval
    /// of its function has not passed since the last call. Plans add this call in front of every
    /// interval-limited entry.
    function markCalled(uint256 index) external {
        if (index >= _specs.length) revert UnknownSpec(index);
        Spec memory s = _specs[index];
        uint256 readyAt = _readyAt(msg.sender, s);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < readyAt) revert TooSoon(index, readyAt);
        _lastCall[msg.sender][_fn(s)] = block.timestamp;
    }

    /// @notice When `vault` last ran the function of listed entry `index` through this adapter; zero if never.
    /// The clock is kept by vault address, so it outlives a reinstall of the Gate on that vault.
    function lastCall(address vault, uint256 index) external view returns (uint256) {
        if (index >= _specs.length) revert UnknownSpec(index);
        return _lastCall[vault][_fn(_specs[index])];
    }

    /// @notice Sets the tokens measured for the calling vault on top of `watched`, replacing its earlier list.
    /// A vault that lets a listed target pull a token, for example through an allowance, lists that token
    /// here so the pull counts against the agent's cap.
    function setVaultTokens(address[] calldata tokens) external {
        if (tokens.length > MAX_WATCHED) revert TooManyWatched();
        for (uint256 i; i < tokens.length; ++i) {
            address t = tokens[i];
            if (t == address(0)) revert ZeroAddress();
            if (t.code.length == 0) revert NoCode(t);
            for (uint256 j; j < i; ++j) {
                if (tokens[j] == t) revert DuplicateWatched(t);
            }
            for (uint256 j; j < _watched.length; ++j) {
                if (_watched[j] == t) revert DuplicateWatched(t);
            }
        }
        _vaultTokens[msg.sender] = tokens;
        emit VaultTokensSet(msg.sender, tokens);
    }

    /// @dev The list is kept by vault address, so it outlives a reinstall of the Gate on that vault.
    function vaultTokens(address vault) external view returns (address[] memory) {
        return _vaultTokens[vault];
    }

    /// @notice The market the vault lists with setMarket to turn on function `index` for this adapter.
    function marketOf(uint256 index) public view returns (bytes32) {
        if (index >= _specs.length) revert UnknownSpec(index);
        return _market(index, _specs[index]);
    }

    function specCount() external view returns (uint256) {
        return _specs.length;
    }

    /// @notice Function `index` as listed at creation, with the effective interval of its function.
    function spec(uint256 index) external view returns (CallSpec memory s) {
        if (index >= _specs.length) revert UnknownSpec(index);
        Spec memory x = _specs[index];
        s = CallSpec(x.target, x.selector, x.words, x.maxValue, x.minInterval, _args[index]);
    }

    function watchedTokens() external view returns (address[] memory) {
        return _watched;
    }

    function _readyAt(address vault, Spec memory s) private view returns (uint256) {
        uint256 last = _lastCall[vault][_fn(s)];
        return last == 0 ? 0 : last + s.minInterval;
    }

    function _fn(Spec memory s) private pure returns (bytes32) {
        return keccak256(abi.encode(s.target, s.selector));
    }

    function _market(uint256 index, Spec memory s) private pure returns (bytes32) {
        return keccak256(abi.encode(index, s.target, s.selector));
    }

    function _checkArgs(address vault, uint256 index, bytes memory args) private view {
        ArgRule[] storage rs = _args[index];
        for (uint256 j; j < rs.length; ++j) {
            ArgRule memory r = rs[j];
            bytes32 word;
            uint256 offset = 32 + uint256(r.index) * 32;
            assembly ("memory-safe") {
                word := mload(add(args, offset))
            }
            bool ok;
            if (r.check == Check.Equal) {
                ok = word == r.value;
            } else if (r.check == Check.AtMost) {
                ok = uint256(word) <= uint256(r.value);
            } else if (r.check == Check.AtLeast) {
                ok = uint256(word) >= uint256(r.value);
            } else if (r.check == Check.SignedAtMost) {
                ok = int256(uint256(word)) <= int256(uint256(r.value));
            } else if (r.check == Check.SignedAtLeast) {
                ok = int256(uint256(word)) >= int256(uint256(r.value));
            } else {
                ok = word == bytes32(uint256(uint160(vault)));
            }
            if (!ok) revert ArgNotAllowed(index, r.index);
        }
    }

    function _checkSpec(uint256 i, CallSpec memory s) private view {
        // address(0) and address(1) are the Gate's ANY_TOKEN and ANY_FAMILY_VAULT rule targets.
        if (uint160(s.target) <= 1) revert ReservedTarget(s.target);
        // An agent must never reach setVaultTokens.
        if (s.target == address(this)) revert SelfTarget();
        if (s.target.code.length == 0) revert NoCode(s.target);
        if (_isRefused(s.selector)) revert RefusedSelector(s.selector);
        if (s.words > MAX_WORDS) revert TooManyWords(s.words);
        if (s.selector == bytes4(0) && s.words != 0) revert EmptyCallWithArgs();
        for (uint256 j; j < s.args.length; ++j) {
            ArgRule memory r = s.args[j];
            if (r.index >= s.words) revert BadArgRule(i, j);
            if (j != 0 && r.index < s.args[j - 1].index) revert BadArgRule(i, j);
            if (r.check == Check.Vault && r.value != bytes32(0)) revert BadArgRule(i, j);
            if (r.check == Check.AtLeast && !_hasBound(s.args, r.index, Check.AtMost)) revert BadArgRule(i, j);
            if (r.check == Check.SignedAtLeast && !_hasBound(s.args, r.index, Check.SignedAtMost)) {
                revert BadArgRule(i, j);
            }
        }
    }

    function _hasBound(ArgRule[] memory args, uint8 index, Check check) private pure returns (bool) {
        for (uint256 j; j < args.length; ++j) {
            if (args[j].index == index && args[j].check == check) return true;
        }
        return false;
    }

    function _hasRule(address target, bytes4 selector) private view returns (bool) {
        for (uint256 i; i < _rules.length; ++i) {
            if (_rules[i].target == target && _rules[i].selector == selector) return true;
        }
        return false;
    }

    /// @dev Calls that move or approve assets, hand over ownership, roles, votes or upgrades, or wrap other calls.
    function _isRefused(bytes4 sel) private pure returns (bool) {
        bytes4[55] memory refused = [
            // Assets and allowances.
            bytes4(0x095ea7b3), // approve(address,uint256)
            0x39509351, // increaseAllowance(address,uint256)
            0xd505accf, // permit(address,address,uint256,uint256,uint8,bytes32,bytes32)
            0x8fcbaf0c, // permit(address,address,uint256,uint256,bool,uint8,bytes32,bytes32), DAI
            0x87517c45, // approve(address,address,uint160,uint48), Permit2
            0xa22cb465, // setApprovalForAll(address,bool)
            0xa9059cbb, // transfer(address,uint256)
            0x23b872dd, // transferFrom(address,address,uint256)
            0x4000aea0, // transferAndCall(address,uint256,bytes)
            0x42842e0e, // safeTransferFrom(address,address,uint256)
            0xb88d4fde, // safeTransferFrom(address,address,uint256,bytes)
            0xf242432a, // safeTransferFrom(address,address,uint256,uint256,bytes)
            0x2eb2c2d6, // safeBatchTransferFrom(address,address,uint256[],uint256[],bytes)
            0x9bd9bbc6, // send(address,uint256,bytes), ERC-777
            0x959b8c3f, // authorizeOperator(address), ERC-777
            0x5c19a95c, // delegate(address)
            0xc3cda520, // delegateBySig(address,uint256,uint256,uint8,bytes32,bytes32)
            // Ownership, roles and admins.
            0xf2fde38b, // transferOwnership(address)
            0x715018a6, // renounceOwnership()
            0x13af4035, // setOwner(address)
            0xa6f9dae1, // changeOwner(address)
            0xc42069ec, // setPendingOwner(address)
            0x2f2ff15d, // grantRole(bytes32,address)
            0xd547741f, // revokeRole(bytes32,address)
            0x36568abe, // renounceRole(bytes32,address)
            0x634e93da, // beginDefaultAdminTransfer(address)
            0x704b6c02, // setAdmin(address)
            0xb71d1a0c, // _setPendingAdmin(address)
            // Upgrades.
            0x3659cfe6, // upgradeTo(address)
            0x4f1ef286, // upgradeToAndCall(address,bytes)
            0x8f283970, // changeAdmin(address)
            0x99a88ec4, // upgrade(address,address), ProxyAdmin
            0x9623609d, // upgradeAndCall(address,address,bytes), ProxyAdmin
            0x7eff275e, // changeProxyAdmin(address,address)
            // Safe administration and transactions.
            0x0d582f13, // addOwnerWithThreshold(address,uint256)
            0xe318b52b, // swapOwner(address,address,address)
            0x610b5925, // enableModule(address)
            0xe19a9dd9, // setGuard(address)
            0xf08a0323, // setFallbackHandler(address)
            0x6a761202, // execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)
            0x468721a7, // execTransactionFromModule(address,uint256,bytes,uint8)
            0x5229073f, // execTransactionFromModuleReturnData(address,uint256,bytes,uint8)
            0xd4d9bdcd, // approveHash(bytes32)
            // Call wrappers.
            0xac9650d8, // multicall(bytes[])
            0x5ae401dc, // multicall(uint256,bytes[])
            0x1f0464d1, // multicall(bytes32,bytes[])
            0xb61d27f6, // execute(address,uint256,bytes)
            0x47e1da2a, // executeBatch(address[],uint256[],bytes[])
            0x252dba42, // aggregate((address,bytes)[])
            0x82ad56cb, // aggregate3((address,bool,bytes)[])
            0xbce38bd7, // tryAggregate(bool,(address,bytes)[])
            0x01d5062a, // schedule(address,uint256,bytes,bytes32,bytes32,uint256)
            0x8f2a0bb0, // scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)
            // Another call adapter's own settings.
            0xda5ae288, // setVaultTokens(address[])
            0x6f8757a8 // markCalled(uint256)
        ];
        for (uint256 i; i < refused.length; ++i) {
            if (refused[i] == sel) return true;
        }
        return false;
    }
}

/// @title MortiseCallAdapterFactory
/// @notice Creates MortiseCallAdapter instances at addresses that follow from their whole configuration.
/// One factory serves every protocol: a new list of functions is a new instance, never a new contract version.
contract MortiseCallAdapterFactory {
    address public immutable GATE;

    mapping(address adapter => bool) public isAdapter;

    event AdapterCreated(address indexed adapter, bytes32 indexed salt);

    error ZeroAddress();

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    /// @notice Deploys the adapter with this configuration, or returns it if it exists.
    function create(CallSpec[] calldata specs, address[] calldata watched, bytes32 salt)
        external
        returns (address adapter)
    {
        adapter = predict(specs, watched, salt);
        if (adapter.code.length != 0) return adapter;
        adapter = address(new MortiseCallAdapter{salt: salt}(GATE, specs, watched));
        isAdapter[adapter] = true;
        // The adapter's constructor only reads code sizes; it makes no call that could reach back here.
        // forge-lint: disable-next-line(reentrancy-events)
        emit AdapterCreated(adapter, salt);
    }

    function predict(CallSpec[] calldata specs, address[] calldata watched, bytes32 salt)
        public
        view
        returns (address)
    {
        bytes32 initHash = keccak256(
            bytes.concat(type(MortiseCallAdapter).creationCode, abi.encode(GATE, specs, watched))
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initHash)))));
    }
}
