// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action, CallRule, IMortiseAdapter} from "../src/interfaces/IMortise.sol";
import {BellwetherGuard, IBellwetherSignal, IPauseGuardWatcher} from "../src/BellwetherGuard.sol";
import {BellwetherLadder} from "../src/BellwetherLadder.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortisePauseGuard} from "../src/MortisePauseGuard.sol";
import {MortiseQuantumCheck} from "../src/MortiseQuantumCheck.sol";
import {MortiseQuantumCheckV2} from "../src/MortiseQuantumCheckV2.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseQuantumLockV2} from "../src/MortiseQuantumLockV2.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseSubVaults} from "../src/MortiseSubVaults.sol";
import {MortiseTimelock} from "../src/MortiseTimelock.sol";
import {ArbSysStandIn} from "./BellwetherLadder.t.sol";
import {QuantumLockBase} from "./QuantumLockBase.sol";
import {QuantumLockV2Base} from "./QuantumLockV2Base.sol";

/// @notice BellwetherGuard on the live Mortise stack (lock v2 vaults, the live Gate and MortisePauseGuard) with a
/// fresh ladder. The ladder's signal is set through its storage here; how rungs and speed tests set it is covered
/// in BellwetherLadderTest.
contract BellwetherGuardTest is QuantumLockV2Base {
    MortiseQuantumCheckV2 internal check;
    MortisePauseGuard internal pauseGuard;
    BellwetherLadder internal ladder;
    BellwetherGuard internal guard;
    address internal agent;
    string internal json;

    function setUp() public override {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        _loadQuantumKeys();
        json = vm.readFile("deployments/4663.json");
        lock = MortiseQuantumLockV2(_live("lockV2"));
        gate = MortiseGate(_live("gate"));
        subVaults = MortiseSubVaults(_live("subVaults"));
        signer = MortiseSigner(lock.SIGNER());
        timelock = MortiseTimelock(lock.TIMELOCK());
        factory = MortiseFactory(_live("lockV2Factory"));
        check = MortiseQuantumCheckV2(_live("lockV2Check"));
        pauseGuard = MortisePauseGuard(_live("pauseGuard"));
        (root, rootPk) = makeAddrAndKey("root");
        bundler = makeAddr("bundler");
        vault = factory.createVault(_v2Root(root, "owner", ""), uint256(keccak256("bellwether guard")));
        vm.deal(vault, 10 ether);
        agent = makeAddr("agent");

        vm.etch(address(0x64), type(ArbSysStandIn).runtimeCode);
        ladder = new BellwetherLadder(Feed(0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9, 26 hours, address(0)));
        guard = new BellwetherGuard(IBellwetherSignal(address(ladder)), IPauseGuardWatcher(address(pauseGuard)));
    }

    function _live(string memory name) internal view returns (address a) {
        a = vm.parseJsonAddress(json, string.concat(".contracts.", name));
        assertGt(a.code.length, 0, name);
    }

    /// @dev Sets the ladder's highest fallen rung (slot 5), which drives its signal.
    function _signal(uint256 bits, uint8 expected) internal {
        vm.store(address(ladder), bytes32(uint256(5)), bytes32(bits));
        assertEq(ladder.signal(), expected);
    }

    function _join(address account, uint8 level, uint256 q1) internal {
        Execution[] memory calls = new Execution[](4);
        calls[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setPauser, (address(pauseGuard))));
        calls[1] =
            Execution(address(pauseGuard), 0, abi.encodeCall(MortisePauseGuard.setWatcher, (address(guard), true)));
        calls[2] = Execution(address(guard), 0, abi.encodeCall(BellwetherGuard.setLevel, (level)));
        calls[3] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        _rootRunsBatch(account, calls, "owner", 0, q1);
    }

    function _agentRuns(address account) internal {
        Action[] memory none = new Action[](0);
        vm.prank(agent);
        gate.execute(account, none);
    }

    function test_JoiningKeepsTheVaultLocked() public {
        assertTrue(check.isLocked(vault), "born locked");
        _join(vault, 2, 0);
        assertEq(guard.levelOf(vault), 2);
        assertTrue(pauseGuard.isWatcher(vault, address(guard)));
        assertFalse(lock.isTainted(vault), "not tainted");
        assertTrue(check.isLocked(vault), "still locked");
        _agentRuns(vault);
    }

    function test_PausesAtTheChosenLevelOncePerSignal() public {
        _join(vault, 2, 0);
        vm.expectRevert(abi.encodeWithSelector(BellwetherGuard.NotTriggered.selector, 0));
        guard.trigger(vault);
        _signal(160, 1);
        assertFalse(guard.canTrigger(vault));
        vm.expectRevert(abi.encodeWithSelector(BellwetherGuard.NotTriggered.selector, 1));
        guard.trigger(vault);

        _signal(176, 2);
        assertTrue(guard.canTrigger(vault));
        vm.prank(makeAddr("anyone"));
        guard.trigger(vault);
        assertTrue(gate.isPaused(vault), "paused");
        assertEq(guard.pausedAtSignal(vault), 2);
        Action[] memory none = new Action[](0);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.VaultPaused.selector, vault));
        gate.execute(vault, none);
        assertTrue(check.isLocked(vault), "locked while paused");

        // The root lifts it with both keys; the same signal does not pause it again.
        _rootRuns(vault, _single(address(gate), abi.encodeCall(MortiseGate.unpause, ())), "owner", 0, 1);
        assertFalse(gate.isPaused(vault));
        vm.expectRevert(abi.encodeWithSelector(BellwetherGuard.NotTriggered.selector, 2));
        guard.trigger(vault);
        _agentRuns(vault);

        // A higher signal pauses it again.
        _signal(192, 3);
        guard.trigger(vault);
        assertTrue(gate.isPaused(vault));
        assertEq(guard.pausedAtSignal(vault), 3);
        assertTrue(check.isLocked(vault));
    }

    function test_StricterVaultPausesAtTheAlert() public {
        _join(vault, 1, 0);
        _signal(160, 1);
        guard.trigger(vault);
        assertTrue(gate.isPaused(vault));
        assertFalse(lock.isTainted(vault));
    }

    function test_RootStillMovesFundsWhilePaused() public {
        _join(vault, 2, 0);
        _signal(176, 2);
        guard.trigger(vault);
        address dest = makeAddr("dest");
        Execution[] memory calls = new Execution[](1);
        calls[0] = Execution(dest, 1 ether, "");
        _rootRunsBatch(vault, calls, "owner", 0, 1);
        assertEq(dest.balance, 1 ether);
    }

    function test_LevelRules() public {
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(BellwetherGuard.BadLevel.selector, 3));
        guard.setLevel(3);
        // Not opted in.
        _signal(256, 3);
        vm.expectRevert(abi.encodeWithSelector(BellwetherGuard.NotJoined.selector, vault));
        guard.trigger(vault);
        // A level without the watcher set in the pause guard cannot pause.
        vm.prank(vault);
        guard.setLevel(2);
        vm.expectRevert(abi.encodeWithSelector(MortisePauseGuard.NotWatcher.selector, address(guard)));
        guard.trigger(vault);
        // Leaving clears the record of the last pause.
        _join(vault, 2, 0);
        guard.trigger(vault);
        assertEq(guard.pausedAtSignal(vault), 3);
        vm.prank(vault);
        guard.setLevel(0);
        assertEq(guard.pausedAtSignal(vault), 0);
        assertFalse(guard.canTrigger(vault));
    }

    function test_SettingsArePerVault() public {
        _join(vault, 2, 0);
        address other = factory.createVault(_v2Root(root, "owner", ""), uint256(keccak256("other vault")));
        vm.prank(other);
        guard.setLevel(1);
        assertEq(guard.levelOf(vault), 2);
        _signal(160, 1);
        vm.expectRevert(abi.encodeWithSelector(BellwetherGuard.NotTriggered.selector, 1));
        guard.trigger(vault);
    }

    /// The guard is not a module, so the Gate does not forbid it as a target. No live adapter has a rule that reaches
    /// the pause guard's settings or this guard, so an agent cannot remove the watcher or change the level.
    function test_NoLiveAdapterCanChangeTheSettings() public view {
        string[] memory names = vm.parseJsonKeys(json, ".contracts");
        uint256 adapters;
        for (uint256 i; i < names.length; ++i) {
            address a = vm.parseJsonAddress(json, string.concat(".contracts.", names[i]));
            // Some live contracts have a fallback, so the call is made raw and only an ABI array answer counts.
            (bool ok, bytes memory ret) = a.staticcall(abi.encodeCall(IMortiseAdapter.rules, ()));
            if (!ok || ret.length < 64 || abi.decode(ret, (uint256)) != 32) continue;
            CallRule[] memory rules = abi.decode(ret, (CallRule[]));
            ++adapters;
            for (uint256 j; j < rules.length; ++j) {
                bytes4 sel = rules[j].selector;
                assertTrue(
                    sel != MortisePauseGuard.setWatcher.selector && sel != MortisePauseGuard.setTrips.selector
                        && sel != BellwetherGuard.setLevel.selector,
                    names[i]
                );
                assertTrue(rules[j].target != address(pauseGuard) && rules[j].target != address(guard), names[i]);
            }
        }
        assertGt(adapters, 20, "adapters found");
    }

    function test_RevertWhen_ConstructedWithZero() public {
        vm.expectRevert(BellwetherGuard.ZeroAddress.selector);
        new BellwetherGuard(IBellwetherSignal(address(0)), IPauseGuardWatcher(address(pauseGuard)));
        vm.expectRevert(BellwetherGuard.ZeroAddress.selector);
        new BellwetherGuard(IBellwetherSignal(address(ladder)), IPauseGuardWatcher(address(0)));
    }
}

/// @notice The same guard on a vault of the first lock, born locked through the live quantum factory.
contract BellwetherGuardFirstLockTest is QuantumLockBase {
    MortiseQuantumCheck internal check;
    MortisePauseGuard internal pauseGuard;
    BellwetherLadder internal ladder;
    BellwetherGuard internal guard;
    address internal agent;

    function setUp() public override {
        super.setUp();
        string memory json = vm.readFile("deployments/4663.json");
        gate = MortiseGate(vm.parseJsonAddress(json, ".contracts.gate"));
        subVaults = MortiseSubVaults(vm.parseJsonAddress(json, ".contracts.subVaults"));
        lock = MortiseQuantumLock(vm.parseJsonAddress(json, ".contracts.quantumLock"));
        signer = MortiseSigner(lock.SIGNER());
        timelock = MortiseTimelock(lock.TIMELOCK());
        factory = MortiseFactory(vm.parseJsonAddress(json, ".contracts.quantumFactory"));
        check = MortiseQuantumCheck(vm.parseJsonAddress(json, ".contracts.quantumCheck"));
        pauseGuard = MortisePauseGuard(vm.parseJsonAddress(json, ".contracts.pauseGuard"));
        vault = factory.createVault(_lockRoot(root, "owner"), uint256(keccak256("bellwether guard first lock")));
        vm.deal(vault, 10 ether);
        agent = makeAddr("agent");
        vm.etch(address(0x64), type(ArbSysStandIn).runtimeCode);
        ladder = new BellwetherLadder(Feed(0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9, 26 hours, address(0)));
        guard = new BellwetherGuard(IBellwetherSignal(address(ladder)), IPauseGuardWatcher(address(pauseGuard)));
    }

    function test_PausesAFirstLockVaultAndKeepsItLocked() public {
        assertTrue(check.isLocked(vault), "born locked");
        Execution[] memory calls = new Execution[](4);
        calls[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setPauser, (address(pauseGuard))));
        calls[1] =
            Execution(address(pauseGuard), 0, abi.encodeCall(MortisePauseGuard.setWatcher, (address(guard), true)));
        calls[2] = Execution(address(guard), 0, abi.encodeCall(BellwetherGuard.setLevel, (2)));
        calls[3] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (agent, type(uint64).max)));
        _rootRunsBatch(vault, calls, "owner", 0, 0);
        assertEq(guard.levelOf(vault), 2);
        assertFalse(lock.isTainted(vault), "not tainted");
        assertTrue(check.isLocked(vault), "still locked");

        // highestFallenBits is slot 5 of the ladder.
        vm.store(address(ladder), bytes32(uint256(5)), bytes32(uint256(176)));
        guard.trigger(vault);
        assertTrue(gate.isPaused(vault));
        Action[] memory none = new Action[](0);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.VaultPaused.selector, vault));
        gate.execute(vault, none);

        // One of the two keys is not enough to lift it; both are.
        bytes memory unpause = _single(address(gate), abi.encodeCall(MortiseGate.unpause, ()));
        _rootFails(vault, unpause, "agent", 0, 1);
        assertTrue(gate.isPaused(vault));
        _rootRuns(vault, unpause, "owner", 0, 1);
        assertFalse(gate.isPaused(vault));
        assertTrue(check.isLocked(vault), "still locked after the pause");
    }
}
