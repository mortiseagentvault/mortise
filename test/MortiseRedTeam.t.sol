// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {ECDSA} from "solady/utils/ECDSA.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {ModeLib} from "erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "erc7579/lib/ExecutionLib.sol";
import {IERC7579Account, Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {
    MODULE_TYPE_VALIDATOR,
    MODULE_TYPE_PREVALIDATION_HOOK_ERC1271,
    MODULE_TYPE_PREVALIDATION_HOOK_ERC4337
} from "erc7579/interfaces/IERC7579Module.sol";
import {Guard} from "safe-smart-account/base/GuardManager.sol";
import {IEntryPoint} from "account-abstraction/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "account-abstraction/interfaces/PackedUserOperation.sol";
import {SAFE7579, SAFE_GUARD_SLOT, ISafe} from "../src/interfaces/ISafe.sol";
import {Action, CallRule, Plan, IMortiseAdapter, IMortiseModule, ANY_TOKEN} from "../src/interfaces/IMortise.sol";
import {MortiseRootValidator} from "../src/MortiseRootValidator.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseSetup} from "../src/MortiseSetup.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {UniswapV4Adapter, PoolKey, IUniversalRouter} from "../src/adapters/UniswapV4Adapter.sol";

interface ISafe7579Nonce {
    function getNonce(address safe, address validator) external view returns (uint256);
}

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4);
}

/// @notice A hostile adapter: it declares whatever rules and returns whatever calls the test sets. The vault
/// allows it, so only the Gate's own checks stand between it and the vault.
contract HostileAdapter is IMortiseAdapter {
    CallRule[] internal _rules;
    Execution[] internal _calls;
    address[] internal _tokens;
    bool internal _isSwap;
    address internal _swapIn;
    address internal _swapOut;

    function load(CallRule[] memory rules_, Execution[] memory calls_, address[] memory tokens_) external {
        delete _rules;
        delete _calls;
        delete _tokens;
        _isSwap = false;
        for (uint256 i; i < rules_.length; ++i) {
            _rules.push(rules_[i]);
        }
        for (uint256 i; i < calls_.length; ++i) {
            _calls.push(calls_[i]);
        }
        for (uint256 i; i < tokens_.length; ++i) {
            _tokens.push(tokens_[i]);
        }
    }

    /// @dev Marks the loaded plan as a swap; load() clears it.
    function markSwap(address swapIn, address swapOut) external {
        _isSwap = true;
        _swapIn = swapIn;
        _swapOut = swapOut;
    }

    function rules() external view returns (CallRule[] memory) {
        return _rules;
    }

    function plan(address, bytes calldata) external view returns (Plan memory) {
        return
            Plan({
                market: bytes32(0), calls: _calls, tokens: _tokens, isSwap: _isSwap, swapIn: _swapIn, swapOut: _swapOut
            });
    }
}

/// @notice The smallest pre-validation hook of one type that Safe7579 accepts.
contract PreValidationHookStub {
    uint256 internal immutable HOOK_TYPE;

    constructor(uint256 hookType) {
        HOOK_TYPE = hookType;
    }

    function isModuleType(uint256 moduleTypeId) external view returns (bool) {
        return moduleTypeId == HOOK_TYPE;
    }

    function onInstall(bytes calldata) external {}

    function onUninstall(bytes calldata) external {}

    function poke() external {}
}

/// @notice The smallest Safe guard Safe v1.4.1 accepts. Module transactions do not go through it.
contract GuardStub {
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(Guard).interfaceId;
    }

    function poke() external {}
}

/// @notice A target that tries to re-enter the Gate while the vault is calling it.
contract ReentrantTarget {
    MortiseGate internal immutable GATE;

    constructor(MortiseGate gate) {
        GATE = gate;
    }

    function poke(address vault, address module) external {
        bytes[][] memory results = GATE.trigger(vault, module);
        require(results.length == 0, "unreachable");
    }
}

/// @notice A catalog module that proposes one ETH to USDG swap, once.
contract SwapOnceModule is IMortiseModule {
    address internal immutable ADAPTER;
    bytes internal _data;

    constructor(address adapter, bytes memory data) {
        ADAPTER = adapter;
        _data = data;
    }

    function propose(address, bytes calldata state)
        external
        view
        returns (Action[] memory actions, bytes memory nextState)
    {
        if (state.length != 0) return (new Action[](0), state);
        actions = new Action[](1);
        actions[0] = Action(ADAPTER, _data);
        nextState = "done";
    }
}

/// @notice Red team and invariant cases on a Robinhood Chain fork, against the real Safe, Safe7579,
/// EntryPoint, Permit2 and Uniswap v4 contracts.
contract MortiseRedTeamForkTest is Test {
    uint256 internal constant FORK_BLOCK = 125574635;
    address internal constant SINGLETON_FACTORY = 0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7;
    bytes32 internal constant SAFE7579_SALT = 0x0000000000000000000000000000000000000000d21f121ea506a800a7422403;
    IEntryPoint internal constant ENTRY_POINT = IEntryPoint(0x0000000071727De22E5E9d8BAf0edAc6f37da032);
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address internal constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    address internal constant ETH = address(0);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant AAPL = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
    bytes32 internal constant ETH_POOL_ID = 0x387bf619da4d3fb62bb276482693dba1b9b3520f573cabdfe033384a24125982;
    bytes32 internal constant AAPL_POOL_ID = 0xc748f4671a867db48b552f6b7650bf3255e05f80f00e3f7aad1b17ccb7898fdb;

    MortiseRootValidator internal validator;
    MortiseGate internal gate;
    MortiseFactory internal factory;
    UniswapV4Adapter internal uniswap;
    HostileAdapter internal hostile;
    address internal vault;
    address internal root;
    uint256 internal rootPk;
    address internal agent;
    address internal bundler;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), FORK_BLOCK);
        if (SAFE7579.code.length == 0) {
            string memory artifact = vm.readFile("lib/safe7579/artifacts/Safe7579/Safe7579.json");
            bytes memory initCode = vm.parseJsonBytes(artifact, ".bytecode.object");
            (bool ok,) = SINGLETON_FACTORY.call(abi.encodePacked(SAFE7579_SALT, initCode));
            assertTrue(ok, "Safe7579 deploy failed");
        }

        validator = new MortiseRootValidator();
        gate = new MortiseGate();
        factory = new MortiseFactory(address(new MortiseSetup(address(validator), address(gate))));
        uniswap = new UniswapV4Adapter(address(gate));
        hostile = new HostileAdapter();
        (root, rootPk) = makeAddrAndKey("root");
        agent = makeAddr("agent");
        bundler = makeAddr("bundler");
        vault = _createVault(1);
        vm.deal(vault, 2 ether);

        assertEq(keccak256(abi.encode(_ethPool())), ETH_POOL_ID, "ETH pool key");
        assertEq(keccak256(abi.encode(_aaplPool())), AAPL_POOL_ID, "AAPL pool key");

        Execution[] memory settings = new Execution[](11);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (agent, true)));
        settings[1] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(uniswap), true)));
        settings[2] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (agent, address(hostile), true)));
        settings[3] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(uniswap), ETH_POOL_ID, true)));
        settings[4] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(uniswap), AAPL_POOL_ID, true)));
        settings[5] = _gateCall(abi.encodeCall(MortiseGate.setMarket, (address(hostile), bytes32(0), true)));
        settings[6] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, ETH, 1 ether, 1 days)));
        settings[7] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, USDG, 1000e6, 1 days)));
        settings[8] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (ETH, USDG, 1500e6)));
        // About 359 USDG per AAPL at FORK_BLOCK: floors near 10% below in both directions.
        settings[9] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (USDG, AAPL, 2.5e27)));
        settings[10] = _gateCall(abi.encodeCall(MortiseGate.setMinRate, (AAPL, USDG, 3.2e8)));
        _rootBatch(vault, settings);
        assertTrue(gate.canUse(vault, agent, address(hostile)), "settings landed");
    }

    // I1 and I6: the Gate refuses these targets even when the adapter's own rules allow them.

    function test_RevertWhen_TargetIsTheVault() public {
        _expectForbidden(vault, abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, agent, "")));
    }

    function test_RevertWhen_TargetIsTheGate() public {
        _expectForbidden(address(gate), abi.encodeCall(MortiseGate.setAgent, (agent, true)));
    }

    function test_RevertWhen_TargetIsSafe7579() public {
        // A direct call from the vault with the vault appended would pass Safe7579's self check.
        _expectForbidden(
            SAFE7579,
            abi.encodePacked(abi.encodeCall(IERC7579Account.installModule, (MODULE_TYPE_VALIDATOR, agent, "")), vault)
        );
    }

    function test_RevertWhen_TargetIsTheEntryPoint() public {
        _expectForbidden(address(ENTRY_POINT), abi.encodeWithSignature("withdrawTo(address,uint256)", agent, 1));
    }

    function test_RevertWhen_TargetIsTheRootValidator() public {
        _expectForbidden(
            address(validator),
            abi.encodeCall(
                MortiseRootValidator.setRootKey,
                (abi.encode(MortiseRootValidator.KeyType.Ecdsa, agent, bytes32(0), bytes32(0)))
            )
        );
    }

    function test_RevertWhen_TargetIsAPreValidationHook() public {
        _expectForbiddenHook(MODULE_TYPE_PREVALIDATION_HOOK_ERC1271);
    }

    function test_RevertWhen_TargetIsAUserOpPreValidationHook() public {
        _expectForbiddenHook(MODULE_TYPE_PREVALIDATION_HOOK_ERC4337);
    }

    function test_RevertWhen_TargetIsASafeModule() public {
        GuardStub module = new GuardStub();
        _rootBatch(vault, _selfCall(abi.encodeCall(ISafe.enableModule, (address(module)))));
        assertTrue(ISafe(vault).isModuleEnabled(address(module)), "module enabled");
        _expectForbidden(address(module), abi.encodeCall(GuardStub.poke, ()));
    }

    function test_RevertWhen_TargetIsTheSafeGuard() public {
        GuardStub guard = new GuardStub();
        _rootBatch(vault, _selfCall(abi.encodeWithSignature("setGuard(address)", address(guard))));
        assertEq(vm.load(vault, SAFE_GUARD_SLOT), bytes32(uint256(uint160(address(guard)))), "guard set");
        _expectForbidden(address(guard), abi.encodeCall(GuardStub.poke, ()));

        // Code the root runs by delegatecall can leave high bits in the slot; the Safe still reads the low
        // 160 bits as the guard, and so does the Gate, without failing other actions.
        vm.store(vault, SAFE_GUARD_SLOT, bytes32((uint256(1) << 200) | uint160(address(guard))));
        _expectForbidden(address(guard), abi.encodeCall(GuardStub.poke, ()));
        _sendEth(0.1 ether);
        assertEq(gate.cap(vault, agent, ETH).used, 0.1 ether, "other actions still run");
    }

    function test_RevertWhen_CallOutsideTheRules() public {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(USDG, 0, abi.encodeCall(IERC20.transfer, (agent, 1)));
        _load(_rule(ANY_TOKEN, IERC20.approve.selector), calls, _list(USDG));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CallNotAllowed.selector, USDG, IERC20.transfer.selector));
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_TokenWildcardOnUndeclaredToken() public {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(AAPL, 0, abi.encodeCall(IERC20.approve, (agent, 0)));
        _load(_rule(ANY_TOKEN, IERC20.approve.selector), calls, _list(USDG));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CallNotAllowed.selector, AAPL, IERC20.approve.selector));
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_EthNotDeclared() public {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(agent, 0.1 ether, "");
        _load(_rule(agent, bytes4(0)), calls, _list(USDG));
        vm.expectRevert(MortiseGate.UndeclaredEth.selector);
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_EthLeavesAboveTheCap() public {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(agent, 1.5 ether, "");
        _load(_rule(agent, bytes4(0)), calls, _list(ETH));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, 1.5 ether, 1 ether));
        _runExpectingRevert(address(hostile));
    }

    // Call data the Gate cannot read is refused, and a zero selector stands for empty call data only.

    function test_RevertWhen_CallDataTooShort() public {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(agent, 0, hex"0102");
        _load(_rule(agent, bytes4(0)), calls, _list(USDG));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.MalformedCall.selector, agent));
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_ZeroSelectorCarriesData() public {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(agent, 0, abi.encodePacked(bytes4(0), uint256(1)));
        _load(_rule(agent, bytes4(0)), calls, _list(USDG));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.MalformedCall.selector, agent));
        _runExpectingRevert(address(hostile));
    }

    // Plan shape: at least one call, each token declared once, every declared balance readable.

    function test_RevertWhen_PlanHasNoCalls() public {
        _load(_rule(agent, bytes4(0)), new Execution[](0), _list(USDG));
        vm.expectRevert(MortiseGate.EmptyPlan.selector);
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_TokenDeclaredTwice() public {
        address[] memory tokens = new address[](2);
        tokens[0] = USDG;
        tokens[1] = USDG;
        _load(_rule(agent, bytes4(0)), _nothingTo(agent), tokens);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.DuplicateToken.selector, USDG));
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_BalanceUnreadable() public {
        address noCode = makeAddr("no code");
        _load(_rule(agent, bytes4(0)), _nothingTo(agent), _list(noCode));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.BalanceUnreadable.selector, noCode));
        _runExpectingRevert(address(hostile));
    }

    // I5: a swap must spend the input, receive the output and meet the vault's floor for the pair. The plans
    // here come from the real Uniswap adapter, so only the Gate's own swap check can stop them.

    function test_RevertWhen_SwapBelowFloor() public {
        _loadSwapPlan(0.01 ether);
        vm.prank(vault);
        gate.setMinRate(ETH, USDG, 1e40);
        vm.expectPartialRevert(MortiseGate.BelowMinRate.selector);
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_SwapHasNoFloor() public {
        _loadSwapPlan(0.01 ether);
        vm.prank(vault);
        gate.setMinRate(ETH, USDG, 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NoMinRate.selector, ETH, USDG));
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_SwapDoesNotSettle() public {
        address[] memory tokens = new address[](2);
        tokens[0] = ETH;
        tokens[1] = USDG;
        _load(_rule(agent, bytes4(0)), _nothingTo(agent), tokens);
        hostile.markSwap(ETH, USDG);
        vm.expectRevert(MortiseGate.SwapNotSettled.selector);
        _runExpectingRevert(address(hostile));
    }

    function test_SwapPassesAtTheHighestFloorItMeets() public {
        _loadSwapPlan(0.01 ether);
        uint256 state = vm.snapshotState();
        uint256 ethBefore = vault.balance;
        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        _run(address(hostile), "");
        uint256 spent = ethBefore - vault.balance;
        uint256 received = IERC20(USDG).balanceOf(vault) - usdgBefore;
        assertGt(received, 0, "swapped");
        uint256 floor = received * 1e18 / spent;

        // The same swap again: one unit above its rate fails, its rate passes.
        vm.revertToState(state);
        vm.prank(vault);
        gate.setMinRate(ETH, USDG, floor + 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.BelowMinRate.selector, spent, received));
        _runExpectingRevert(address(hostile));

        vm.revertToState(state);
        vm.prank(vault);
        gate.setMinRate(ETH, USDG, floor);
        _run(address(hostile), "");
        assertEq(IERC20(USDG).balanceOf(vault) - usdgBefore, received, "same swap");
        assertEq(gate.cap(vault, agent, ETH).used, spent, "charged");
    }

    // Caps: windows reset after the period, a lower limit keeps what was used, a new period starts afresh.

    function test_CapWindowResetsAfterThePeriod() public {
        _sendEth(0.6 ether);
        uint256 start = gate.cap(vault, agent, ETH).windowStart;
        assertEq(start, block.timestamp, "window opened");

        _load(_rule(agent, bytes4(0)), _ethTo(agent, 0.6 ether), _list(ETH));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, 1.2 ether, 1 ether));
        _runExpectingRevert(address(hostile));

        vm.warp(start + 1 days);
        _sendEth(0.6 ether);
        assertEq(gate.cap(vault, agent, ETH).used, 0.6 ether, "fresh window");
        assertEq(gate.cap(vault, agent, ETH).windowStart, start + 1 days, "window moved");
    }

    function test_SetCapKeepsOrResetsUsage() public {
        _sendEth(0.6 ether);

        // Same period: the used amount stays, so a lower limit bites at once.
        vm.prank(vault);
        gate.setCap(agent, ETH, 0.5 ether, 1 days);
        assertEq(gate.cap(vault, agent, ETH).used, 0.6 ether, "usage kept");
        _load(_rule(agent, bytes4(0)), _ethTo(agent, 0.1 ether), _list(ETH));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, 0.7 ether, 0.5 ether));
        _runExpectingRevert(address(hostile));

        // New period: usage and window start over.
        vm.prank(vault);
        gate.setCap(agent, ETH, 0.5 ether, 2 days);
        MortiseGate.Cap memory c = gate.cap(vault, agent, ETH);
        assertEq(uint256(c.used) + c.windowStart, 0, "fresh start");
        _sendEth(0.1 ether);
        assertEq(gate.cap(vault, agent, ETH).used, 0.1 ether, "counted from zero");
    }

    function test_RevertWhen_CapPeriodIsZero() public {
        vm.prank(vault);
        vm.expectRevert(MortiseGate.InvalidPeriod.selector);
        gate.setCap(agent, USDG, 1e6, 0);
    }

    // I3: an allowance that survives the action is refused, whoever the spender is.

    function test_RevertWhen_AllowanceLeftBehind() public {
        _swapEthToUsdg(0.1 ether);
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(USDG, 0, abi.encodeCall(IERC20.approve, (agent, 1e6)));
        _load(_rule(ANY_TOKEN, IERC20.approve.selector), calls, _list(USDG));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.AllowanceLeft.selector, USDG, agent));
        _runExpectingRevert(address(hostile));
    }

    function test_RevertWhen_Permit2AllowanceLeftBehind() public {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(
            PERMIT2,
            0,
            abi.encodeWithSignature("approve(address,address,uint160,uint48)", USDG, agent, uint160(1e6), uint48(0))
        );
        _load(_rule(PERMIT2, bytes4(0x87517c45)), calls, _list(USDG));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.AllowanceLeft.selector, USDG, agent));
        _runExpectingRevert(address(hostile));
    }

    // Reentrancy: a target cannot run the Gate again while an action is in flight.

    function test_RevertWhen_TargetReentersTheGate() public {
        ReentrantTarget target = new ReentrantTarget(gate);
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(address(target), 0, abi.encodeCall(ReentrantTarget.poke, (vault, address(0))));
        _load(_rule(address(target), ReentrantTarget.poke.selector), calls, _list(USDG));
        vm.expectRevert();
        _runExpectingRevert(address(hostile));

        // The same call made outside the Gate reaches the guard-free path and is refused for another reason.
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotModule.selector, address(0)));
        target.poke(vault, address(0));
    }

    // I6: agents cannot change settings.

    function test_RevertWhen_AgentChangesSettings() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotInstalled.selector, agent));
        gate.setCap(agent, USDG, type(uint128).max, 1 days);
    }

    // I4: the vault signs no ERC-1271 message through any path.

    function test_Erc1271RefusedOnEveryPath() public {
        bytes32 hash = keccak256("mortise");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rootPk, hash);
        bytes memory rootSig = abi.encodePacked(r, s, v);

        // Through the root validator: always the invalid value.
        assertEq(
            IERC1271(vault).isValidSignature(hash, abi.encodePacked(address(validator), rootSig)),
            bytes4(0xffffffff),
            "root validator"
        );
        // No validator or an uninstalled one: Safe's owner check, which the sealed owner never passes.
        vm.expectRevert();
        IERC1271(vault).isValidSignature(hash, abi.encodePacked(address(0), rootSig));
        vm.expectRevert();
        IERC1271(vault).isValidSignature(hash, abi.encodePacked(agent, rootSig));
        // Empty signature: Safe's approved-message list, which only root could ever write.
        vm.expectRevert();
        IERC1271(vault).isValidSignature(hash, "");
    }

    // I5: caps follow the raw balance change of a real stock token.

    function test_StockTokenSwapChargesRawBalanceChange() public {
        _swapEthToUsdg(0.1 ether);
        Execution[] memory settings = new Execution[](1);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setCap, (agent, AAPL, 1e18, 1 days)));
        _rootBatch(vault, settings);

        uint256 aaplBefore = IERC20(AAPL).balanceOf(vault);
        _run(address(uniswap), abi.encode(_aaplPool(), true, uint128(20e6), uint128(0)));
        uint256 aaplOut = IERC20(AAPL).balanceOf(vault) - aaplBefore;
        assertGt(aaplOut, 0, "AAPL received");

        uint128 aaplSpent = SafeCastLib.toUint128(aaplOut / 2);
        uint256 balanceBefore = IERC20(AAPL).balanceOf(vault);
        _run(address(uniswap), abi.encode(_aaplPool(), false, aaplSpent, uint128(0)));
        assertEq(gate.cap(vault, agent, AAPL).used, balanceBefore - IERC20(AAPL).balanceOf(vault), "raw change");
        assertEq(gate.cap(vault, agent, AAPL).used, aaplSpent, "exact input");
    }

    // Catalog modules: anyone can trigger, the module's own cap holds, and its state moves on.

    function test_ModuleTriggerRunsOnceWithinItsCap() public {
        SwapOnceModule module =
            new SwapOnceModule(address(uniswap), abi.encode(_ethPool(), true, uint128(0.01 ether), uint128(0)));
        Execution[] memory settings = new Execution[](3);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setModule, (address(module), true, "")));
        settings[1] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (address(module), address(uniswap), true)));
        settings[2] = _gateCall(abi.encodeCall(MortiseGate.setCap, (address(module), ETH, 0.05 ether, 1 days)));
        _rootBatch(vault, settings);

        uint256 usdgBefore = IERC20(USDG).balanceOf(vault);
        bytes[][] memory first = gate.trigger(vault, address(module));
        assertEq(first.length, 1, "one action");
        assertGt(IERC20(USDG).balanceOf(vault), usdgBefore, "swapped");
        assertEq(gate.cap(vault, address(module), ETH).used, 0.01 ether, "module cap charged");
        assertEq(gate.moduleState(vault, address(module)), bytes("done"), "state moved on");

        bytes[][] memory second = gate.trigger(vault, address(module));
        assertEq(second.length, 0, "nothing left to do");
    }

    function test_RevertWhen_ModuleExceedsItsCap() public {
        SwapOnceModule module =
            new SwapOnceModule(address(uniswap), abi.encode(_ethPool(), true, uint128(0.01 ether), uint128(0)));
        Execution[] memory settings = new Execution[](3);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setModule, (address(module), true, "")));
        settings[1] = _gateCall(abi.encodeCall(MortiseGate.setAdapterAccess, (address(module), address(uniswap), true)));
        settings[2] = _gateCall(abi.encodeCall(MortiseGate.setCap, (address(module), ETH, 0.005 ether, 1 days)));
        _rootBatch(vault, settings);

        vm.expectRevert(abi.encodeWithSelector(MortiseGate.CapExceeded.selector, ETH, 0.01 ether, 0.005 ether));
        gate.trigger(vault, address(module));
    }

    // Replay: a signed userOp belongs to one vault and runs once.

    function test_RevertWhen_UserOpReplayed() public {
        address other = _createVault(2);
        vm.deal(other, 1 ether);
        Execution[] memory settings = new Execution[](1);
        settings[0] = _gateCall(abi.encodeCall(MortiseGate.setAgent, (makeAddr("second"), true)));
        PackedUserOperation memory op = _signedBatch(vault, settings);
        _handle(op, "");

        // Same op again on the same vault: its nonce is spent.
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA25 invalid account nonce"));

        // Same signature on another vault of the same root key: the hash covers the sender.
        op.sender = other;
        op.nonce = ISafe7579Nonce(SAFE7579).getNonce(other, address(validator));
        _handle(op, abi.encodeWithSelector(IEntryPoint.FailedOp.selector, 0, "AA24 signature error"));
    }

    function _expectForbidden(address target, bytes memory data) internal {
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(target, 0, data);
        // The hostile adapter's own rules allow exactly this call.
        hostile.load(_rule(target, _selectorOf(data)), calls, _list(USDG));
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.ForbiddenTarget.selector, target));
        _runExpectingRevert(address(hostile));
    }

    /// @dev Loads the real Uniswap adapter's ETH to USDG plan into the hostile adapter, marked as a swap.
    function _loadSwapPlan(uint128 amountIn) internal {
        Plan memory p = uniswap.plan(vault, abi.encode(_ethPool(), true, amountIn, uint128(0)));
        _load(_rule(UNIVERSAL_ROUTER, IUniversalRouter.execute.selector), p.calls, p.tokens);
        hostile.markSwap(p.swapIn, p.swapOut);
    }

    function _sendEth(uint256 amount) internal {
        _load(_rule(agent, bytes4(0)), _ethTo(agent, amount), _list(ETH));
        _run(address(hostile), "");
    }

    function _expectForbiddenHook(uint256 hookType) internal {
        PreValidationHookStub hook = new PreValidationHookStub(hookType);
        Execution[] memory install = new Execution[](1);
        install[0] = Execution(
            vault,
            0,
            abi.encodeCall(IERC7579Account.installModule, (hookType, address(hook), abi.encode(hookType, bytes(""))))
        );
        _rootBatch(vault, install);
        assertTrue(
            IERC7579Account(vault).isModuleInstalled(hookType, address(hook), abi.encode(hookType)), "hook installed"
        );
        _expectForbidden(address(hook), abi.encodeCall(PreValidationHookStub.poke, ()));
    }

    function _selfCall(bytes memory data) internal view returns (Execution[] memory calls) {
        calls = new Execution[](1);
        calls[0] = Execution(vault, 0, data);
    }

    function _ethTo(address to, uint256 amount) internal pure returns (Execution[] memory calls) {
        calls = new Execution[](1);
        calls[0] = Execution(to, amount, "");
    }

    function _nothingTo(address to) internal pure returns (Execution[] memory calls) {
        calls = new Execution[](1);
        calls[0] = Execution(to, 0, "");
    }

    function _selectorOf(bytes memory data) internal pure returns (bytes4 sel) {
        for (uint256 i; i < 4; ++i) {
            sel |= bytes4(data[i]) >> (8 * i);
        }
    }

    function _load(CallRule[] memory rules, Execution[] memory calls, address[] memory tokens) internal {
        hostile.load(rules, calls, tokens);
    }

    function _rule(address target, bytes4 selector) internal pure returns (CallRule[] memory rules) {
        rules = new CallRule[](1);
        rules[0] = CallRule(target, selector);
    }

    function _list(address token) internal pure returns (address[] memory tokens) {
        tokens = new address[](1);
        tokens[0] = token;
    }

    function _swapEthToUsdg(uint128 amount) internal {
        _run(address(uniswap), abi.encode(_ethPool(), true, amount, uint128(0)));
    }

    function _ethPool() internal pure returns (PoolKey memory) {
        return PoolKey({currency0: ETH, currency1: USDG, fee: 500, tickSpacing: 10, hooks: address(0)});
    }

    function _aaplPool() internal pure returns (PoolKey memory) {
        return PoolKey({currency0: USDG, currency1: AAPL, fee: 3000, tickSpacing: 60, hooks: address(0)});
    }

    function _createVault(uint256 salt) internal returns (address) {
        return factory.createVault(abi.encode(MortiseRootValidator.KeyType.Ecdsa, root, bytes32(0), bytes32(0)), salt);
    }

    function _gateCall(bytes memory data) internal view returns (Execution memory) {
        return Execution(address(gate), 0, data);
    }

    function _run(address adapter, bytes memory data) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, data);
        vm.prank(agent);
        bytes[][] memory results = gate.execute(vault, actions);
        assertEq(results.length, 1, "one action ran");
    }

    function _runExpectingRevert(address adapter) internal {
        Action[] memory actions = new Action[](1);
        actions[0] = Action(adapter, "");
        vm.prank(agent);
        gate.execute(vault, actions);
    }

    function _signedBatch(address account, Execution[] memory executions)
        internal
        view
        returns (PackedUserOperation memory op)
    {
        op = PackedUserOperation({
            sender: account,
            nonce: ISafe7579Nonce(SAFE7579).getNonce(account, address(validator)),
            initCode: "",
            callData: abi.encodeCall(
                IERC7579Account.execute, (ModeLib.encodeSimpleBatch(), ExecutionLib.encodeBatch(executions))
            ),
            accountGasLimits: bytes32((uint256(1_000_000) << 128) | uint256(3_000_000)),
            preVerificationGas: 100_000,
            gasFees: bytes32((uint256(1 gwei) << 128) | uint256(block.basefee + 1 gwei)),
            paymasterAndData: "",
            signature: ""
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rootPk, ECDSA.toEthSignedMessageHash(ENTRY_POINT.getUserOpHash(op)));
        op.signature = abi.encodePacked(r, s, v);
    }

    function _rootBatch(address account, Execution[] memory executions) internal {
        _handle(_signedBatch(account, executions), "");
    }

    function _handle(PackedUserOperation memory op, bytes memory expectedRevert) internal {
        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = op;
        if (expectedRevert.length != 0) vm.expectRevert(expectedRevert);
        vm.prank(bundler, bundler);
        ENTRY_POINT.handleOps(ops, payable(bundler));
    }
}
