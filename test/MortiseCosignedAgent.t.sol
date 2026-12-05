// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseFactory} from "../src/MortiseFactory.sol";
import {MortiseQuantumLock} from "../src/MortiseQuantumLock.sol";
import {MortiseSigner} from "../src/MortiseSigner.sol";
import {MortiseCosignedAgent, MortiseCosignedAgentFactory} from "../src/MortiseCosignedAgent.sol";
import {QuantumLockBase} from "./QuantumLockBase.sol";

/// @notice Quantum Agent v1.1 on a Robinhood Chain fork, acting through the live Gate for a vault born locked from the
/// live quantum factory: every act, rotation and co-signer change needs the HSS signature and the co-signer as sender.
contract MortiseCosignedAgentForkTest is QuantumLockBase {
    address internal constant LIVE_GATE = 0x5713DF62cFa2dACe935fc207543817dd6348b567;
    address internal constant LIVE_LOCK = 0x5fB0b325d51849ddDA549f4FE893581a30ce1664;
    address internal constant LIVE_QUANTUM_FACTORY = 0xCca31967ae0cDe16543B7C7312EeD2BB5F56415A;
    uint256 internal constant DEADLINE = 4_102_444_800;
    uint256 internal constant GATE_GAS = 3_000_000;

    MortiseCosignedAgentFactory internal agents;
    address internal cosigner;
    address internal thief;

    function setUp() public override {
        vm.createSelectFork(vm.rpcUrl("robinhood"), vm.envUint("FORK_BLOCK"));
        _loadQuantumKeys();
        assertGt(LIVE_GATE.code.length, 0, "live Gate");
        assertGt(LIVE_LOCK.code.length, 0, "live quantum lock");
        assertGt(LIVE_QUANTUM_FACTORY.code.length, 0, "live quantum factory");
        gate = MortiseGate(LIVE_GATE);
        lock = MortiseQuantumLock(LIVE_LOCK);
        assertEq(lock.GATE(), LIVE_GATE, "lock wired to the live Gate");
        signer = MortiseSigner(lock.SIGNER());
        factory = MortiseFactory(LIVE_QUANTUM_FACTORY);
        agents = new MortiseCosignedAgentFactory(LIVE_GATE);
        (root, rootPk) = makeAddrAndKey("root");
        bundler = makeAddr("bundler");
        cosigner = makeAddr("cosigner");
        // Holds the agent's phrase, not the co-signer's key.
        thief = makeAddr("thief");
        vault = factory.createVault(_lockRoot(root, "owner"), uint256(keccak256("mortise cosigned agent test")));
        vm.deal(vault, 10 ether);
    }

    function test_ActsOnlyWithBothKeys() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        address predicted = agents.predict(cosigner, id, qroot);
        _rootRuns(vault, _setAgent(predicted), "owner", 0, 0);
        MortiseCosignedAgent a = MortiseCosignedAgent(agents.create(cosigner, id, qroot));
        assertEq(address(a), predicted, "predicted address");
        assertEq(a.cosigner(), cosigner);
        assertEq(a.GATE(), LIVE_GATE);

        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        // Signatures are made before the cheatcodes: the signer's SHA-256 precompile calls would count as calls.
        bytes memory sig = _sign(a, "agent", 0, 0, gateCall);
        // The phrase alone: whoever sends a valid signature without the co-signer's key is refused, nothing spent.
        vm.prank(thief);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.NotCosigner.selector, cosigner));
        a.act(gateCall, DEADLINE, GATE_GAS, sig);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.NotCosigner.selector, cosigner));
        a.act(gateCall, DEADLINE, GATE_GAS, sig);
        assertEq(a.nextIndex(), 0, "nothing spent");
        // The co-signer's key alone: no signature, or a signature on another call.
        bytes memory otherSig = _sign(a, "agent", 0, 0, abi.encodeCall(MortiseGate.execute, (thief, new Action[](0))));
        vm.startPrank(cosigner);
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.act(gateCall, DEADLINE, GATE_GAS, "");
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.act(gateCall, DEADLINE, GATE_GAS, otherSig);
        assertEq(a.nextIndex(), 0, "nothing spent");

        // Both keys.
        uint256 g = gasleft();
        (bool ok,) = a.act(gateCall, DEADLINE, GATE_GAS, sig);
        emit log_named_uint("gas: cosigned agent act with an empty execute", g - gasleft());
        assertTrue(ok, "runs with both keys");
        assertEq(a.nextIndex(), 1, "index spent");
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.IndexUsed.selector, 0, 1));
        a.act(gateCall, DEADLINE, GATE_GAS, sig);
        vm.stopPrank();

        // A call the Gate refuses still spends its index.
        address otherVault =
            factory.createVault(_lockRoot(root, "recovered"), uint256(keccak256("mortise cosigned agent other")));
        bytes memory otherCall = abi.encodeCall(MortiseGate.execute, (otherVault, new Action[](0)));
        bytes memory refusedSig = _sign(a, "agent", 0, 1, otherCall);
        vm.prank(cosigner);
        bytes memory reason;
        (ok, reason) = a.act(otherCall, DEADLINE, GATE_GAS, refusedSig);
        assertFalse(ok, "the Gate refused");
        assertEq(reason, abi.encodeWithSelector(MortiseGate.NotAgent.selector, address(a)), "the Gate's reason");
        assertEq(a.nextIndex(), 2, "the refused call spent its index");
    }

    function test_PhraseAloneCannotRotateOrReplaceTheCosigner() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseCosignedAgent a = MortiseCosignedAgent(agents.create(cosigner, id, qroot));
        (bytes16 newId, bytes32 newRoot) = _quantumKey("agent-rotated");
        bytes memory rotateSig = _hssSign("agent", 0, 0, abi.encodePacked(_rotateDigest(a, newId, newRoot)));
        bytes memory takeSig = _hssSign("agent", 0, 0, abi.encodePacked(_cosignerDigest(a, thief)));
        bytes memory actSig =
            _sign(a, "agent", 0, 0, abi.encodeCall(MortiseGate.execute, (address(this), new Action[](0))));

        vm.startPrank(thief);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.NotCosigner.selector, cosigner));
        a.rotate(newId, newRoot, rotateSig);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.NotCosigner.selector, cosigner));
        a.setCosigner(thief, takeSig);
        vm.stopPrank();
        assertEq(a.quantumId(), id, "key unchanged");
        assertEq(a.cosigner(), cosigner, "co-signer unchanged");
        assertEq(a.nextIndex(), 0, "nothing spent");

        // The co-signer cannot use a signature the key gave for another co-signer, or none.
        vm.startPrank(cosigner);
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.setCosigner(makeAddr("someone else"), takeSig);
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.rotate(newId, newRoot, "");
        // A signature from one function never passes in another.
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.rotate(newId, newRoot, takeSig);
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.setCosigner(thief, rotateSig);
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.rotate(newId, newRoot, actSig);
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.setCosigner(thief, actSig);
        vm.stopPrank();
        assertEq(a.nextIndex(), 0, "nothing spent");
        assertEq(a.cosigner(), cosigner, "co-signer unchanged");
    }

    function test_CosignerReplacedWithBothKeys() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseCosignedAgent a = MortiseCosignedAgent(agents.create(cosigner, id, qroot));
        _rootRuns(vault, _setAgent(address(a)), "owner", 0, 0);
        address next = makeAddr("next cosigner");
        bytes memory moveSig = _hssSign("agent", 0, 0, abi.encodePacked(_cosignerDigest(a, next)));

        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        // Signed while the old co-signer was in place.
        bytes memory oldSig = _sign(a, "agent", 0, 2, gateCall);
        vm.startPrank(cosigner);
        vm.expectRevert(MortiseCosignedAgent.ZeroAddress.selector);
        a.setCosigner(address(0), moveSig);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.InvalidCosigner.selector, LIVE_GATE));
        a.setCosigner(LIVE_GATE, moveSig);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.InvalidCosigner.selector, address(a)));
        a.setCosigner(address(a), moveSig);
        vm.expectEmit(address(a));
        emit MortiseCosignedAgent.CosignerSet(next);
        a.setCosigner(next, moveSig);
        vm.stopPrank();
        assertEq(a.cosigner(), next);
        assertEq(a.nextIndex(), 1, "index spent");

        // Signed for the new co-signer, which alone submits now.
        bytes memory sig = _sign(a, "agent", 0, 1, gateCall);
        vm.prank(cosigner);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.NotCosigner.selector, next));
        a.act(gateCall, DEADLINE, GATE_GAS, sig);
        vm.prank(next);
        (bool ok,) = a.act(gateCall, DEADLINE, GATE_GAS, sig);
        assertTrue(ok, "the new co-signer acts");
        // A call signed for the old co-signer does not run for the new one.
        vm.prank(next);
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.act(gateCall, DEADLINE, GATE_GAS, oldSig);
        // The change cannot run again.
        vm.prank(next);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.IndexUsed.selector, 0, 2));
        a.setCosigner(next, moveSig);
    }

    function test_RotatesInItsReserve() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseCosignedAgent a = MortiseCosignedAgent(agents.create(cosigner, id, qroot));
        _rootRuns(vault, _setAgent(address(a)), "owner", 0, 0);
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        bytes memory lastSig = _sign(a, "agent", 1023, 0, gateCall);
        address next = makeAddr("next cosigner");
        bytes memory reserveMove = _hssSign("agent", 1023, 0, abi.encodePacked(_cosignerDigest(a, next)));

        vm.startPrank(cosigner);
        // The reserve only rotates: no act and no co-signer change.
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.KeyNearlySpent.selector, 1023 << 10));
        a.act(gateCall, DEADLINE, GATE_GAS, lastSig);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.KeyNearlySpent.selector, 1023 << 10));
        a.setCosigner(next, reserveMove);
        vm.stopPrank();
        _rotateAndBack(a, id, qroot, gateCall);
    }

    /// @dev Rotates in the reserve, acts with the new key, and is refused rotating back to the first key.
    function _rotateAndBack(MortiseCosignedAgent a, bytes16 id, bytes32 qroot, bytes memory gateCall) internal {
        (bytes16 newId, bytes32 newRoot) = _quantumKey("agent-rotated");
        bytes memory rotateSig = _hssSign("agent", 1023, 0, abi.encodePacked(_rotateDigest(a, newId, newRoot)));
        vm.prank(cosigner);
        assertTrue(a.rotate(newId, newRoot, rotateSig), "rotated");
        assertEq(a.quantumId(), newId);
        assertEq(a.nextIndex(), 0, "fresh key");

        bytes memory sig = _sign(a, "agent-rotated", 0, 0, gateCall);
        bytes memory back = _hssSign("agent-rotated", 0, 1, abi.encodePacked(_rotateDigest(a, id, qroot)));
        vm.startPrank(cosigner);
        (bool ok,) = a.act(gateCall, DEADLINE, GATE_GAS, sig);
        assertTrue(ok, "acts with the new key");
        // Rotating back to a used key is refused, and the signature's index is spent all the same.
        assertFalse(a.rotate(id, qroot, back), "refused");
        vm.stopPrank();
        assertEq(a.quantumId(), newId, "key unchanged");
        assertEq(a.nextIndex(), 2, "index spent");
        // So is a rotation to an empty key.
        bytes memory empty = _hssSign("agent-rotated", 0, 2, abi.encodePacked(_rotateDigest(a, bytes16(0), newRoot)));
        vm.prank(cosigner);
        assertFalse(a.rotate(bytes16(0), newRoot, empty), "empty key refused");
        assertEq(a.nextIndex(), 3, "index spent");
    }

    function test_DeadlineAndSignedGas() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseCosignedAgent a = MortiseCosignedAgent(agents.create(cosigner, id, qroot));
        _rootRuns(vault, _setAgent(address(a)), "owner", 0, 0);
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _hssSign(
            "agent",
            0,
            0,
            abi.encodePacked(keccak256(abi.encode(block.chainid, address(a), deadline, GATE_GAS, cosigner, gateCall)))
        );
        vm.startPrank(cosigner);
        vm.warp(deadline + 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.Expired.selector, deadline));
        a.act(gateCall, deadline, GATE_GAS, sig);
        vm.warp(deadline);
        // Less gas than the signer set reverts the whole act: nothing is spent.
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.NotEnoughGas.selector, GATE_GAS));
        a.act{gas: 2_000_000}(gateCall, deadline, GATE_GAS, sig);
        // A gas amount the co-signer changed is not the one signed.
        vm.expectRevert(MortiseCosignedAgent.BadSignature.selector);
        a.act(gateCall, deadline, GATE_GAS - 1, sig);
        assertEq(a.nextIndex(), 0, "nothing spent");
        (bool ok,) = a.act(gateCall, deadline, GATE_GAS, sig);
        vm.stopPrank();
        assertTrue(ok, "runs until its deadline with the signed gas");
    }

    function test_FactoryAndConstructor() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        address other = makeAddr("other cosigner");
        assertTrue(agents.predict(cosigner, id, qroot) != agents.predict(other, id, qroot), "address commits to it");
        address a = agents.create(cosigner, id, qroot);
        assertEq(agents.create(cosigner, id, qroot), a, "returns the agent that exists");
        vm.expectRevert(MortiseCosignedAgent.ZeroAddress.selector);
        agents.create(address(0), id, qroot);
        vm.expectRevert(MortiseCosignedAgent.InvalidKey.selector);
        agents.create(cosigner, bytes16(0), qroot);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.InvalidCosigner.selector, LIVE_GATE));
        agents.create(LIVE_GATE, id, qroot);
        vm.expectRevert(MortiseCosignedAgentFactory.ZeroAddress.selector);
        new MortiseCosignedAgentFactory(address(0));
        vm.expectRevert(MortiseCosignedAgent.ZeroAddress.selector);
        new MortiseCosignedAgent(address(0), cosigner, id, qroot);
        address self = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.InvalidCosigner.selector, self));
        new MortiseCosignedAgent(LIVE_GATE, self, id, qroot);
    }

    function test_OnlyGateCalls() public {
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseCosignedAgent a = MortiseCosignedAgent(agents.create(cosigner, id, qroot));
        bytes memory wrongCall = abi.encodeCall(MortiseGate.setAgent, (address(a), 0));
        bytes memory sig = _sign(a, "agent", 0, 0, wrongCall);
        bytes memory shortCall = abi.encodePacked(MortiseGate.execute.selector, bytes31(0));
        bytes memory shortSig = _sign(a, "agent", 0, 0, shortCall);
        address module = makeAddr("module");
        bytes memory triggerCall = abi.encodeCall(MortiseGate.trigger, (vault, module));
        bytes memory triggerSig = _sign(a, "agent", 0, 0, triggerCall);
        vm.startPrank(cosigner);
        vm.expectRevert(
            abi.encodeWithSelector(MortiseCosignedAgent.NotGateCall.selector, MortiseGate.setAgent.selector)
        );
        a.act(wrongCall, DEADLINE, GATE_GAS, sig);
        vm.expectRevert(abi.encodeWithSelector(MortiseCosignedAgent.NotGateCall.selector, bytes4(0)));
        a.act(shortCall, DEADLINE, GATE_GAS, shortSig);
        assertEq(a.nextIndex(), 0, "nothing spent");
        // trigger reaches the Gate too, which refuses a module the vault never enabled.
        (bool ok, bytes memory reason) = a.act(triggerCall, DEADLINE, GATE_GAS, triggerSig);
        vm.stopPrank();
        assertFalse(ok, "the Gate refused");
        assertEq(reason, abi.encodeWithSelector(MortiseGate.NotModule.selector, module), "the Gate's reason");
        assertEq(a.nextIndex(), 1, "index spent");
    }

    /// @dev From the least gas act accepts for a call of each size up to 64 more, with the Gate cold each time, the
    /// Gate gets exactly the signed gas. The Gate is a probe whose code is GAS PUSH0 SSTORE, so it stores what it
    /// received minus the 2 gas of GAS itself. Each call runs as its own transaction (forge's isolate, on by default),
    /// so the probe is cold, as in MortiseQuantumAgent's sweep.
    function test_GateGetsExactlyTheSignedGas() public {
        uint256[2] memory sizes = [uint256(0), 60_000];
        for (uint256 i; i < sizes.length; ++i) {
            _sweepLeastGas(sizes[i], i);
        }
    }

    function _sweepLeastGas(uint256 size, uint256 q1) internal {
        address probe = makeAddr(string.concat("probe", vm.toString(size)));
        vm.etch(probe, hex"5a5f5500");
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseCosignedAgent a = new MortiseCosignedAgent(probe, cosigner, id, qroot);
        Action[] memory actions = new Action[](1);
        actions[0] = Action(address(0xBEEF), new bytes(size));
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (address(0xCAFE), actions));
        uint256 gateGas = 1_000_000;
        bytes memory sig = _hssSign(
            "agent",
            0,
            q1,
            abi.encodePacked(keccak256(abi.encode(block.chainid, address(a), DEADLINE, gateGas, cosigner, gateCall)))
        );
        bytes memory payload = abi.encodeCall(MortiseCosignedAgent.act, (gateCall, DEADLINE, gateGas, sig));
        uint256 least = _leastAccepted(address(a), probe, payload);
        for (uint256 g = least; g <= least + 64; ++g) {
            uint256 snap = vm.snapshotState();
            vm.cool(probe);
            vm.prank(cosigner);
            (bool ran,) = address(a).call{gas: g}(payload);
            assertTrue(ran, "accepted from the least gas up");
            assertEq(uint256(vm.load(probe, 0)) + 2, gateGas, "the Gate got exactly the signed gas");
            vm.revertToState(snap);
        }
    }

    function _leastAccepted(address a, address probe, bytes memory payload) internal returns (uint256) {
        uint256 lo = 1_000_000;
        uint256 hi = 10_000_000;
        while (lo + 1 < hi) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            vm.cool(probe);
            vm.prank(cosigner);
            (bool ok,) = a.call{gas: mid}(payload);
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    function test_RecordsALongRefusalShortly() public {
        // A Gate that refuses with 1 MB of revert data.
        address loud = makeAddr("loud gate");
        vm.etch(loud, hex"620f42405ffd");
        (bytes16 id, bytes32 qroot) = _quantumKey("agent");
        MortiseCosignedAgent a = new MortiseCosignedAgent(loud, cosigner, id, qroot);
        bytes memory gateCall = abi.encodeCall(MortiseGate.execute, (vault, new Action[](0)));
        bytes memory sig = _sign(a, "agent", 0, 0, gateCall);
        vm.prank(cosigner);
        uint256 before = gasleft();
        (bool ok, bytes memory reason) = a.act(gateCall, DEADLINE, GATE_GAS, sig);
        uint256 used = before - gasleft();
        assertFalse(ok, "refused");
        assertEq(reason.length, a.MAX_REASON(), "only the first 1 KB kept");
        assertEq(a.nextIndex(), 1, "index spent");
        assertLt(used, GATE_GAS + 1_000_000, "recorded at about the cost of the signature and the Gate");
    }

    function _sign(MortiseCosignedAgent a, string memory key, uint256 q0, uint256 q1, bytes memory gateCall)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = keccak256(abi.encode(block.chainid, address(a), DEADLINE, GATE_GAS, a.cosigner(), gateCall));
        return _hssSign(key, q0, q1, abi.encodePacked(digest));
    }

    function _rotateDigest(MortiseCosignedAgent a, bytes16 id, bytes32 qroot) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(a), MortiseCosignedAgent.rotate.selector, id, qroot));
    }

    function _cosignerDigest(MortiseCosignedAgent a, address next) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(a), MortiseCosignedAgent.setCosigner.selector, next));
    }
}
