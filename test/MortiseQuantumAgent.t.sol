// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {Action, CallRule, Plan, IMortiseAdapter} from "../src/interfaces/IMortise.sol";
import {MortiseQuantumAgent, MortiseQuantumAgentFactory} from "../src/MortiseQuantumAgent.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {QuantumLockBase} from "./QuantumLockBase.sol";

/// @notice Stands for the Gate while the Gate's reentrancy lock is held: it relays a signed agent call it got
/// hold of, the way any contract an agent's batch reaches could.
contract LockedRelay {
    MortiseQuantumAgent internal victim;
    bytes internal payload;
    bool public reverted;

    function load(MortiseQuantumAgent v, bytes calldata p) external {
        victim = v;
        payload = p;
    }

    function go() external {
        (bool ok,) = address(victim).call(payload);
        reverted = !ok;
    }
}

/// @notice An adapter with one call, to the relay above.
contract RelayAdapter is IMortiseAdapter {
    address public immutable RELAY;

    constructor(address relay) {
        RELAY = relay;
    }

    function rules() external view returns (CallRule[] memory r) {
        r = new CallRule[](1);
        r[0] = CallRule(RELAY, LockedRelay.go.selector);
    }

    function plan(address, bytes calldata) external view returns (Plan memory p) {
        p.calls = new Execution[](1);
        p.calls[0] = Execution(RELAY, 0, abi.encodeCall(LockedRelay.go, ()));
    }
}

/// @notice MortiseQuantumAgent acting for a vault born locked: Gate calls signed with HSS, the deadline, the signed
/// Gate gas, the named relayer, refused calls spending their index and rotation in the reserve.
contract MortiseQuantumAgentTest is QuantumLockBase {
    uint256 internal constant DEADLINE = 4_102_444_800;
    uint256 internal constant GATE_GAS = 3_000_000;

    MortiseQuantumAgentFactory internal agents;

    function setUp() public override {
        super.setUp();
        agents = new MortiseQuantumAgentFactory(address(gate));
    }

    function test_QuantumAgentActsThroughTheGate() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        address agent = agents.predict(id, qroot);
        _rootRuns(vault, _setAgent(agent), "owner", 0, 0);
        assertEq(agents.create(id, qroot), agent, "predicted address");
        MortiseQuantumAgent a = MortiseQuantumAgent(agent);

        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        bytes memory sig = _agentSign(a, "agent", 0, 0, gateCall);
        a.act(gateCall, DEADLINE, GATE_GAS, address(0), sig);
        assertEq(a.nextIndex(), 1, "index spent");

        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumAgent.IndexUsed.selector, 0, 1));
        a.act(gateCall, DEADLINE, GATE_GAS, address(0), sig);

        bytes memory wrongCall = abi.encodeCall(MortiseGate.setAgent, (agent, 0));
        // Signatures are made before expectRevert: the signer's SHA-256 precompile calls would count as calls.
        bytes memory wrongSig = _agentSign(a, "agent", 0, 1, wrongCall);
        bytes memory notGate =
            abi.encodeWithSelector(MortiseQuantumAgent.NotGateCall.selector, MortiseGate.setAgent.selector);
        vm.expectRevert(notGate);
        a.act(wrongCall, DEADLINE, GATE_GAS, address(0), wrongSig);

        bytes memory strangerSig =
            _agentSign(a, "agent", 0, 1, abi.encodeCall(MortiseGate.execute, (makeAddr("x"), new Action[](0))));
        vm.expectRevert(MortiseQuantumAgent.BadSignature.selector);
        a.act(gateCall, DEADLINE, GATE_GAS, address(0), strangerSig);

        // A call the Gate refuses still spends its index, so its published signature can never run later.
        address otherVault = factory.createVault(_lockRoot(root, "recovered"), 3);
        vm.deal(otherVault, 1 ether);
        bytes memory otherCall = abi.encodeCall(MortiseGate.execute, (otherVault, new Action[](0)));
        bytes memory otherSig = _agentSign(a, "agent", 0, 2, otherCall);
        (bool ok, bytes memory reason) = a.act(otherCall, DEADLINE, GATE_GAS, address(0), otherSig);
        assertFalse(ok, "the Gate refused");
        assertEq(reason, abi.encodeWithSelector(MortiseGate.NotAgent.selector, agent), "the Gate's reason");
        assertEq(a.nextIndex(), 3, "the refused call spent its index");
        _rootRuns(otherVault, _setAgent(agent), "recovered", 0, 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumAgent.IndexUsed.selector, 2, 3));
        a.act(otherCall, DEADLINE, GATE_GAS, address(0), otherSig);
    }

    function test_QuantumAgentRefusesAnExpiredCall() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseQuantumAgent a = MortiseQuantumAgent(agents.create(id, qroot));
        _rootRuns(vault, _setAgent(address(a)), "owner", 0, 0);
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _hssSign(
            "agent",
            0,
            0,
            abi.encodePacked(keccak256(abi.encode(block.chainid, address(a), deadline, GATE_GAS, address(0), gateCall)))
        );
        vm.warp(deadline + 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumAgent.Expired.selector, deadline));
        a.act(gateCall, deadline, GATE_GAS, address(0), sig);
        vm.warp(deadline);
        (bool ok,) = a.act(gateCall, deadline, GATE_GAS, address(0), sig);
        assertTrue(ok, "runs until its deadline");
    }

    function test_QuantumAgentGateGetsTheSignedGas() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseQuantumAgent a = MortiseQuantumAgent(agents.create(id, qroot));
        _rootRuns(vault, _setAgent(address(a)), "owner", 0, 0);
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        bytes memory sig = _agentSign(a, "agent", 0, 0, gateCall);
        // A relayer that sends less gas than the signer set makes the whole act revert: nothing is spent.
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumAgent.NotEnoughGas.selector, GATE_GAS));
        a.act{gas: 2_000_000}(gateCall, DEADLINE, GATE_GAS, address(0), sig);
        assertEq(a.nextIndex(), 0, "nothing spent");
        // A gas amount changed by the relayer is not the one signed.
        vm.expectRevert(MortiseQuantumAgent.BadSignature.selector);
        a.act(gateCall, DEADLINE, GATE_GAS - 1, address(0), sig);
        (bool ok,) = a.act(gateCall, DEADLINE, GATE_GAS, address(0), sig);
        assertTrue(ok, "runs with the signed gas");

        // Too little signed gas for the call is the signer's own choice: the call fails and its index is spent.
        bytes memory starved = _hssSign(
            "agent",
            0,
            1,
            abi.encodePacked(
                keccak256(abi.encode(block.chainid, address(a), DEADLINE, uint256(1000), address(0), gateCall))
            )
        );
        (ok,) = a.act(gateCall, DEADLINE, 1000, address(0), starved);
        assertFalse(ok, "the Gate ran out of the signed gas");
        assertEq(a.nextIndex(), 2, "index spent");
    }

    function test_QuantumAgentLargeCallGetsTheSignedGas() public {
        uint256[3] memory sizes = [uint256(0), 1000, 60_000];
        for (uint256 i; i < sizes.length; ++i) {
            _sweepLeastGas(sizes[i], i);
        }
    }

    /// @dev From the least gas act accepts for a call of `size` bytes up to 64 more, with the Gate cold each time,
    /// the Gate gets exactly the signed gas. The Gate is a probe whose code is GAS PUSH0 SSTORE, so it stores what
    /// it received minus the 2 gas of GAS itself.
    function _sweepLeastGas(uint256 size, uint256 q1) internal {
        address probe = makeAddr(string.concat("probe", vm.toString(size)));
        vm.etch(probe, hex"5a5f5500");
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseQuantumAgent a = new MortiseQuantumAgent(probe, id, qroot);
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(0xBEEF), new bytes(size));
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (address(0xCAFE), actions));
        uint256 gateGas = 1_000_000;
        bytes memory sig = _hssSign(
            "agent",
            0,
            q1,
            abi.encodePacked(keccak256(abi.encode(block.chainid, address(a), DEADLINE, gateGas, address(0), gateCall)))
        );
        bytes memory payload = abi.encodeCall(MortiseQuantumAgent.act, (gateCall, DEADLINE, gateGas, address(0), sig));
        uint256 least = _leastAccepted(a, probe, payload);
        for (uint256 g = least; g <= least + 64; ++g) {
            uint256 snap = vm.snapshotState();
            vm.cool(probe);
            (bool ran,) = address(a).call{gas: g}(payload);
            assertTrue(ran, "accepted from the least gas up");
            assertEq(uint256(vm.load(probe, 0)) + 2, gateGas, "the Gate got exactly the signed gas");
            vm.revertToState(snap);
        }
    }

    function _leastAccepted(MortiseQuantumAgent a, address probe, bytes memory payload) internal returns (uint256) {
        uint256 lo = 1_000_000;
        uint256 hi = 10_000_000;
        while (lo + 1 < hi) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            vm.cool(probe);
            (bool ok,) = address(a).call{gas: mid}(payload);
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    function test_QuantumAgentRecordsALongRefusalShortly() public {
        // A Gate that refuses with 1 MB of revert data.
        address loud = makeAddr("loud gate");
        vm.etch(loud, hex"620f42405ffd");
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseQuantumAgent a = new MortiseQuantumAgent(loud, id, qroot);
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        uint256 gateGas = 3_000_000;
        bytes memory sig = _hssSign(
            "agent",
            0,
            0,
            abi.encodePacked(keccak256(abi.encode(block.chainid, address(a), DEADLINE, gateGas, address(0), gateCall)))
        );
        uint256 before = gasleft();
        (bool ok, bytes memory reason) = a.act(gateCall, DEADLINE, gateGas, address(0), sig);
        uint256 used = before - gasleft();
        assertFalse(ok, "refused");
        assertEq(reason.length, a.MAX_REASON(), "only the first 1 KB kept");
        assertEq(a.nextIndex(), 1, "index spent");
        assertLt(used, gateGas + 1_000_000, "recorded at about the cost of the signature and the Gate");
    }

    function test_QuantumAgentNamedRelayerAloneSubmits() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseQuantumAgent a = MortiseQuantumAgent(agents.create(id, qroot));
        _rootRuns(vault, _setAgent(address(a)), "owner", 0, 0);
        address relayer = makeAddr("relayer");
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        bytes memory sig = _hssSign(
            "agent",
            0,
            0,
            abi.encodePacked(keccak256(abi.encode(block.chainid, address(a), DEADLINE, GATE_GAS, relayer, gateCall)))
        );

        // Someone else relays it while the Gate's lock is held, from inside their own vault's Gate call.
        address stranger = makeAddr("stranger");
        LockedRelay relay = new LockedRelay();
        relay.load(a, abi.encodeCall(MortiseQuantumAgent.act, (gateCall, DEADLINE, GATE_GAS, relayer, sig)));
        RelayAdapter adapter = new RelayAdapter(address(relay));
        address strangerVault = factory.createVault(_lockRoot(root, "recovered"), 3);
        vm.deal(strangerVault, 1 ether);
        Execution[] memory calls = new Execution[](3);
        calls[0] = Execution(address(gate), 0, abi.encodeCall(MortiseGate.setAgent, (stranger, type(uint64).max)));
        calls[1] = Execution(
            address(gate), 0, abi.encodeCall(MortiseGate.setAdapterAccess, (stranger, address(adapter), true))
        );
        calls[2] =
            Execution(address(gate), 0, abi.encodeCall(MortiseGate.setMarket, (address(adapter), bytes32(0), true)));
        _rootRunsBatch(strangerVault, calls, "recovered", 0, 0);
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(adapter), "");
        vm.prank(stranger);
        gate.execute(strangerVault, actions);
        assertTrue(relay.reverted(), "refused: not the named relayer");
        assertEq(a.nextIndex(), 0, "nothing spent");

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumAgent.NotRelayer.selector, relayer));
        a.act(gateCall, DEADLINE, GATE_GAS, relayer, sig);

        vm.prank(relayer);
        (bool ok,) = a.act(gateCall, DEADLINE, GATE_GAS, relayer, sig);
        assertTrue(ok, "the named relayer runs it");
    }

    function test_QuantumAgentRotatesInItsReserve() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseQuantumAgent a = MortiseQuantumAgent(agents.create(id, qroot));
        _rootRuns(vault, _setAgent(address(a)), "owner", 0, 0);

        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        bytes memory lastSig = _agentSign(a, "agent", 1023, 0, gateCall);
        vm.expectRevert(abi.encodeWithSelector(MortiseQuantumAgent.KeyNearlySpent.selector, 1023 << 10));
        a.act(gateCall, DEADLINE, GATE_GAS, address(0), lastSig);

        (bytes16 newId, bytes32 newRoot) = _quantumKey("agent-rotated");
        bytes32 digest =
            keccak256(abi.encode(block.chainid, address(a), MortiseQuantumAgent.rotate.selector, newId, newRoot));
        a.rotate(newId, newRoot, _hssSign("agent", 1023, 0, abi.encodePacked(digest)));
        assertEq(a.quantumId(), newId, "rotated");
        assertEq(a.nextIndex(), 0, "fresh key");

        a.act(gateCall, DEADLINE, GATE_GAS, address(0), _agentSign(a, "agent-rotated", 0, 0, gateCall));

        // Rotating back to a used key is refused, and the signature's index is spent all the same.
        digest = keccak256(abi.encode(block.chainid, address(a), MortiseQuantumAgent.rotate.selector, id, qroot));
        assertFalse(a.rotate(id, qroot, _hssSign("agent-rotated", 0, 1, abi.encodePacked(digest))), "refused");
        assertEq(a.quantumId(), newId, "key unchanged");
        assertEq(a.nextIndex(), 2, "index spent");
    }

    function _agentSign(MortiseQuantumAgent a, string memory key, uint256 q0, uint256 q1, bytes memory gateCall)
        internal
        view
        returns (bytes memory)
    {
        return _hssSign(
            key,
            q0,
            q1,
            abi.encodePacked(keccak256(abi.encode(block.chainid, address(a), DEADLINE, GATE_GAS, address(0), gateCall)))
        );
    }
}
