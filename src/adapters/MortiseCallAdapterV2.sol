// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan, IMortiseAdapter} from "../interfaces/IMortise.sol";
import {IGateMarkets, Check, ArgRule, CallSpec, Step} from "./MortiseCallAdapter.sol";

interface IReservedTargets {
    function isReserved(address target) external view returns (bool);
}

/// @title MortiseCallAdapterV2
/// @notice Lets an agent of the vault call a fixed list of functions on other contracts, such as a keeper
/// function of a protocol the vault administers. The list, the argument limits and the ETH limits are set when
/// the adapter is created and never change. Each function is turned on per vault with the Gate's setMarket
/// (market = marketOf(index)); open markets do not turn on any function.
/// @dev Action data: abi.encode(Step[]), one or more calls run in order as one batch. The tokens in `watched`, plus any
/// the vault adds with setVaultTokens, are measured around each action, so an outflow counts against the agent's cap
/// for that token; ETH is added when a call carries value. Argument rules check words at fixed positions. For a dynamic
/// argument (bytes, string, an array), the head word is an offset the target follows, so a rule on the content binds
/// only when the offset and length words are pinned with Equal to the standard encoding; left free, the agent can point
/// the target at other words. Signed rules come as ranges: SignedAtMost needs SignedAtLeast on the same word and the
/// other way round, as AtLeast needs AtMost, so a target that narrows the word reads what the rule meant. Common
/// functions that move, approve or hand over assets, ownership, roles or upgrades, and common call wrappers (multicall,
/// batch, execute, Safe transactions, timelock schedule) are refused at creation, and so are every Mortise contract the
/// factory lists, every contract that names this adapter's Gate as its GATE (adapters, modules, leases, agents) and
/// every tank whose TANKS the factory lists, so those stay on the vault's root path. That list is a safety net, not a
/// proof: whoever lists a function decides that its free arguments cannot hurt the vault or the contract it
/// administers. Being made by the factory says that these creation checks passed, not that the list is safe; read
/// spec(i) for what an instance allows. Targets are fixed by address: a target behind an upgradeable proxy runs
/// whatever code its admin sets. Each listed function adds storage writes at creation, so very large lists may not fit
/// in one block. The constructor reads the reserved targets from its deployer, so these checks hold for an instance
/// that MortiseCallAdapterFactoryV2 made: check the factory's isAdapter before turning one on.
contract MortiseCallAdapterV2 is IMortiseAdapter {
    uint256 public constant MAX_SPECS = 64;
    uint256 public constant MAX_WORDS = 32;
    uint256 public constant MAX_WATCHED = 16;

    address public immutable GATE;

    bytes4 private constant GATE_SELECTOR = 0x17a90943; // GATE()
    bytes4 private constant TANKS_SELECTOR = 0x30a02777; // TANKS()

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
            if (interval != 0 && !_hasRule(address(this), MortiseCallAdapterV2.markCalled.selector)) {
                _rules.push(CallRule(address(this), MortiseCallAdapterV2.markCalled.selector));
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
        // The deployer is the factory; a Mortise contract is configured from the root path only.
        if (IReservedTargets(msg.sender).isReserved(s.target)) revert ReservedTarget(s.target);
        // Instances that Mortise factories make for one vault are not on the list: they name their Gate or factory.
        if (_reads(s.target, GATE_SELECTOR) == GATE) revert ReservedTarget(s.target);
        address tanks = _reads(s.target, TANKS_SELECTOR);
        if (tanks != address(0) && IReservedTargets(msg.sender).isReserved(tanks)) revert ReservedTarget(s.target);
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
            if (r.check == Check.SignedAtMost && !_hasBound(s.args, r.index, Check.SignedAtLeast)) {
                revert BadArgRule(i, j);
            }
        }
    }

    /// @dev The address a view with no arguments returns, or zero when the call fails or returns anything else.
    function _reads(address target, bytes4 selector) private view returns (address) {
        (bool ok, bytes memory ret) = target.staticcall(abi.encodePacked(selector));
        if (!ok || ret.length != 32) return address(0);
        uint256 word = abi.decode(ret, (uint256));
        if (word >> 160 != 0) return address(0);
        // The check above leaves only the low 160 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        return address(uint160(word));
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
        bytes4[96] memory refused = [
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
            0xd73dd623, // increaseApproval(address,uint256)
            0xcae9ca51, // approveAndCall(address,uint256,bytes)
            0x36c78516, // transferFrom(address,address,uint160,address), Permit2
            0x2b67b570, // permit(address,((address,uint160,uint48,uint48),address,uint256),bytes), Permit2
            0x2a2d80d1, // permit(address,((address,uint160,uint48,uint48)[],address,uint256),bytes), Permit2
            0xe3ee160e, // transferWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)
            0xcf092995, // transferWithAuthorization(address,address,uint256,uint256,uint256,bytes32,bytes)
            0xef55bec6, // receiveWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)
            0x88b7ab63, // receiveWithAuthorization(address,address,uint256,uint256,uint256,bytes32,bytes)
            0x558a7297, // setOperator(address,bool), ERC-6909
            0x426a8493, // approve(address,uint256,uint256), ERC-6909
            0x095bcdb6, // transfer(address,uint256,uint256), ERC-6909
            0xfe99049a, // transferFrom(address,address,uint256,uint256), ERC-6909
            0x79cc6790, // burnFrom(address,uint256)
            // Standing grants on lending markets.
            0xeecea000, // setAuthorization(address,bool), Morpho
            0x8069218f, // setAuthorizationWithSig((address,address,bool,uint256,uint256),(uint8,bytes32,bytes32)), Morpho
            0xc04a8a10, // approveDelegation(address,uint256), Aave debt token
            0x0b52d558, // delegationWithSig(address,address,uint256,uint256,uint8,bytes32,bytes32), Aave debt token
            0x110496e5, // allow(address,bool), Compound III
            0xbb24d994, // allowBySig(address,address,bool,uint256,uint256,uint8,bytes32,bytes32), Compound III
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
            0x4dd18bf5, // setPendingAdmin(address)
            0x7a9e5e4b, // setAuthority(address)
            0xf04e283e, // completeOwnershipHandover(address)
            0x1c10893f, // grantRoles(address,uint256)
            0x4a4ee7b1, // revokeRoles(address,uint256)
            0x183a4f6e, // renounceRoles(uint256)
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
            0xf8dc5dd9, // removeOwner(address,address,uint256)
            0x694e80c3, // changeThreshold(uint256)
            0xe009cfde, // disableModule(address,address)
            0xe068df37, // setModuleGuard(address)
            // Smart account modules and executions, ERC-7579 and others.
            0x9517e29f, // installModule(uint256,address,bytes)
            0xa71763a8, // uninstallModule(uint256,address,bytes)
            0xe9ae5c53, // execute(bytes32,bytes)
            0xd691c964, // executeFromExecutor(bytes32,bytes)
            0x34fcd5be, // executeBatch((address,uint256,bytes)[])
            // Call wrappers.
            0xac9650d8, // multicall(bytes[])
            0x5ae401dc, // multicall(uint256,bytes[])
            0x1f0464d1, // multicall(bytes32,bytes[])
            0xd2423b51, // batch(bytes[],bool)
            0xdd46508f, // modifyLiquidities(bytes,uint256)
            0xb61d27f6, // execute(address,uint256,bytes)
            0x47e1da2a, // executeBatch(address[],uint256[],bytes[])
            0x252dba42, // aggregate((address,bytes)[])
            0x82ad56cb, // aggregate3((address,bool,bytes)[])
            0xbce38bd7, // tryAggregate(bool,(address,bytes)[])
            0x01d5062a, // schedule(address,uint256,bytes,bytes32,bytes32,uint256)
            0x8f2a0bb0, // scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)
            0x8d80ff0a, // multiSend(bytes)
            0x3593564c, // execute(bytes,bytes[],uint256), Universal Router
            0x24856bc3, // execute(bytes,bytes[]), Universal Router
            0x1f931c1c, // diamondCut((address,uint8,bytes4[])[],address,bytes)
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

/// @title MortiseCallAdapterFactoryV2
/// @notice Creates MortiseCallAdapterV2 instances at addresses that follow from their whole configuration.
/// One factory serves every protocol: a new list of functions is a new instance, never a new contract version.
/// The reserved targets, the Mortise contracts the deployment lists, are fixed at deployment; an adapter never lists
/// one of them. The buyback burner and the fee splitter are left out, so the vault that owns them can run their
/// keeper calls.
contract MortiseCallAdapterFactoryV2 is IReservedTargets {
    address public immutable GATE;

    mapping(address adapter => bool) public isAdapter;
    mapping(address target => bool) public isReserved;
    address[] private _reserved;

    event AdapterCreated(address indexed adapter, bytes32 indexed salt);

    error ZeroAddress();
    error DuplicateReserved(address target);

    constructor(address gate, address[] memory reserved) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
        for (uint256 i; i < reserved.length; ++i) {
            address t = reserved[i];
            if (t == address(0)) revert ZeroAddress();
            if (isReserved[t]) revert DuplicateReserved(t);
            isReserved[t] = true;
            _reserved.push(t);
        }
    }

    /// @notice The targets no adapter of this factory may list.
    function reservedTargets() external view returns (address[] memory) {
        return _reserved;
    }

    /// @notice Deploys the adapter with this configuration, or returns it if it exists.
    function create(CallSpec[] calldata specs, address[] calldata watched, bytes32 salt)
        external
        returns (address adapter)
    {
        adapter = predict(specs, watched, salt);
        if (adapter.code.length != 0) return adapter;
        adapter = address(new MortiseCallAdapterV2{salt: salt}(GATE, specs, watched));
        isAdapter[adapter] = true;
        // The adapter's constructor only reads code sizes and, by a view call, this factory's reserved list.
        // forge-lint: disable-next-line(reentrancy-events)
        emit AdapterCreated(adapter, salt);
    }

    function predict(CallSpec[] calldata specs, address[] calldata watched, bytes32 salt)
        public
        view
        returns (address)
    {
        bytes32 initHash = keccak256(
            bytes.concat(type(MortiseCallAdapterV2).creationCode, abi.encode(GATE, specs, watched))
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initHash)))));
    }
}
