// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseAgentLeaseV2} from "../src/MortiseAgentLeaseV2.sol";

/// @notice Symbolic proofs with Halmos for MortiseAgentLeaseV2. Each holds for every value of the arguments, from any
/// lease state the contract can reach: leaseUntil never past MAX_AHEAD from the time it was set, so never past
/// MAX_AHEAD from now. The renewal properties also hold for every STEP and MAX_AHEAD the constructor accepts, and
/// cover one and two values per renewal, the next value always being accepted with the exact new lease end.
/// @custom:halmos --loop 3
contract MortiseHalmosLeaseV2Test is Test {
    address internal constant VAULT = address(0x3003);
    address internal constant OPERATOR = address(0x4004);
    uint256 internal constant NUMBER = 7;
    uint64 internal constant STEP = 1 days;
    uint64 internal constant AHEAD = 7 days;
    // Storage: slot 0 holds tip, slot 1 holds leaseUntil (low 64 bits) and ended (the next byte).
    bytes32 internal constant TIP_SLOT = bytes32(uint256(0));
    bytes32 internal constant STATE_SLOT = bytes32(uint256(1));

    MortiseGate internal gate;

    function setUp() public {
        gate = new MortiseGate();
    }

    /// @dev The hash a renewal value must have, computed here from the lease's terms: the test deploys the lease, so
    /// it is the factory the terms name.
    function _renewLink(MortiseAgentLeaseV2 lease, bytes32 value) internal view returns (bytes32) {
        return keccak256(abi.encode(lease.RENEW_TAG(), block.chainid, _terms(lease), lease.KILL(), value));
    }

    function _killLink(MortiseAgentLeaseV2 lease, bytes32 value) internal view returns (bytes32) {
        return keccak256(abi.encode(lease.KILL_TAG(), block.chainid, _terms(lease), value));
    }

    function _terms(MortiseAgentLeaseV2 lease) internal view returns (bytes32) {
        return
            keccak256(
                abi.encode(address(this), address(gate), VAULT, OPERATOR, NUMBER, lease.STEP(), lease.MAX_AHEAD())
            );
    }

    /// @dev A lease in any reachable state at time `now_`: tip, leaseUntil at most MAX_AHEAD past now, and ended.
    function _lease(bytes32 kill, bytes32 tip, uint64 until, bool ended, uint64 now_)
        internal
        returns (MortiseAgentLeaseV2)
    {
        return _leaseWith(STEP, AHEAD, kill, tip, until, ended, now_);
    }

    /// @dev The same for any terms the constructor accepts.
    function _leaseWith(uint64 step, uint64 ahead, bytes32 kill, bytes32 tip, uint64 until, bool ended, uint64 now_)
        internal
        returns (MortiseAgentLeaseV2 lease)
    {
        vm.assume(tip != bytes32(0));
        vm.assume(step >= 1 hours && step <= 7 days && ahead >= step && ahead <= 30 days);
        vm.assume(now_ < type(uint64).max - ahead);
        vm.assume(until <= now_ + ahead);
        vm.warp(now_);
        lease = new MortiseAgentLeaseV2(address(gate), VAULT, OPERATOR, NUMBER, step, ahead, tip, kill);
        vm.store(address(lease), STATE_SLOT, bytes32(uint256(until) | (ended ? uint256(1) << 64 : 0)));
        assert(lease.tip() == tip && lease.leaseUntil() == until && lease.ended() == ended);
    }

    function _one(bytes32 a) internal pure returns (bytes32[] memory l) {
        l = new bytes32[](1);
        l[0] = a;
    }

    /// @notice A renewal never runs the lease past MAX_AHEAD from now, never shortens it, and moves the tip only to a
    /// value whose hash is the tip.
    function check_renewalBoundedAndOnlyByPreimage(
        uint64 step,
        uint64 ahead,
        bytes32 tip,
        uint64 until,
        uint64 now_,
        bytes32 value
    ) public {
        MortiseAgentLeaseV2 lease = _leaseWith(step, ahead, 0, tip, until, false, now_);
        try lease.renew(_one(value)) returns (uint64 got) {
            assert(got == lease.leaseUntil());
            // No overflow: _leaseWith keeps now_ at least MAX_AHEAD below the largest uint64.
            assert(got <= now_ + ahead);
            assert(got >= until);
            if (value == tip) {
                // A value already revealed: nothing changes.
                assert(lease.tip() == tip && got == until);
            } else {
                assert(_renewLink(lease, value) == tip);
                assert(lease.tip() == value);
                assert(got > now_);
            }
        } catch {
            assert(lease.tip() == tip && lease.leaseUntil() == until);
        }
    }

    /// @notice A renewal of two values stays within the same bounds, and moves the tip to the second value only along
    /// the chain: from the tip through the first value, or from a first value equal to the tip, which is skipped.
    function check_twoValueRenewalFollowsTheChain(
        uint64 step,
        uint64 ahead,
        bytes32 tip,
        uint64 until,
        uint64 now_,
        bytes32 first,
        bytes32 second
    ) public {
        MortiseAgentLeaseV2 lease = _leaseWith(step, ahead, 0, tip, until, false, now_);
        bytes32[] memory values = new bytes32[](2);
        values[0] = first;
        values[1] = second;
        try lease.renew(values) returns (uint64 got) {
            assert(got == lease.leaseUntil());
            assert(got <= now_ + ahead);
            assert(got >= until);
            if (lease.tip() == tip) {
                // Nothing new: the second value was the tip already.
                assert(second == tip && got == until);
            } else {
                assert(lease.tip() == second);
                assert(
                    (first == tip && _renewLink(lease, second) == tip)
                        || (_renewLink(lease, first) == tip && _renewLink(lease, second) == first)
                );
                assert(got > now_);
            }
        } catch {
            assert(lease.tip() == tip && lease.leaseUntil() == until);
        }
    }

    /// @notice The next value of the chain is always accepted and sets the lease to exactly
    /// min(max(leaseUntil, now) + STEP, now + MAX_AHEAD); sending the tip again changes nothing and does not fail.
    function check_renewalAcceptsTheNextValue(
        uint64 step,
        uint64 ahead,
        bytes32 kill,
        uint64 until,
        uint64 now_,
        bytes32 value,
        bool again
    ) public {
        MortiseAgentLeaseV2 lease = _leaseWith(step, ahead, kill, bytes32(uint256(1)), until, false, now_);
        bytes32 tip = _renewLink(lease, value);
        // A value that hashes to itself would be skipped as the tip; no such value is known for keccak256.
        vm.assume(tip != bytes32(0) && tip != value);
        vm.store(address(lease), TIP_SLOT, tip);
        if (again) {
            try lease.renew(_one(tip)) returns (uint64 got) {
                assert(got == until && lease.tip() == tip && lease.leaseUntil() == until);
            } catch {
                assert(false);
            }
        } else {
            uint64 from = until > now_ ? until : now_;
            uint64 expected = from + step < now_ + ahead ? from + step : now_ + ahead;
            try lease.renew(_one(value)) returns (uint64 got) {
                assert(got == expected && lease.leaseUntil() == expected && lease.tip() == value);
            } catch {
                assert(false);
            }
        }
    }

    /// @notice A value that is neither the tip nor a preimage of it is always refused.
    function check_renewalRefusesOtherValues(
        uint64 step,
        uint64 ahead,
        bytes32 tip,
        uint64 until,
        uint64 now_,
        bytes32 value
    ) public {
        MortiseAgentLeaseV2 lease = _leaseWith(step, ahead, 0, tip, until, false, now_);
        vm.assume(value != tip);
        vm.assume(_renewLink(lease, value) != tip);
        try lease.renew(_one(value)) {
            assert(false);
        } catch {}
        assert(lease.tip() == tip && lease.leaseUntil() == until);
    }

    /// @notice The operator acts only while the lease is live: any other caller, an ended lease or an expired one
    /// is refused by the lease itself, before the Gate is reached.
    function check_actsOnlyWhileLive(
        address caller,
        bytes32 tip,
        uint64 until,
        bool ended,
        uint64 now_,
        bool viaTrigger
    ) public {
        MortiseAgentLeaseV2 lease = _lease(0, tip, until, ended, now_);
        vm.assume(caller != OPERATOR || ended || now_ >= until);
        bytes memory call = viaTrigger
            ? abi.encodeCall(MortiseAgentLeaseV2.trigger, (address(0x5005)))
            : abi.encodeCall(MortiseAgentLeaseV2.execute, (new Action[](0)));
        vm.prank(caller);
        (bool ok, bytes memory reason) = address(lease).call(call);
        assert(!ok);
        bytes4 sel = bytes4(reason);
        assert(
            sel == MortiseAgentLeaseV2.NotOperator.selector || sel == MortiseAgentLeaseV2.LeaseEnded.selector
                || sel == MortiseAgentLeaseV2.LeaseExpired.selector
        );
    }

    /// @notice An ended lease stays ended: no call to it, from anyone, with any arguments, renews it, acts through it or
    /// brings it back.
    function check_endedForGood(
        bytes32 kill,
        bytes32 tip,
        uint64 until,
        uint64 now_,
        address caller,
        uint8 which,
        bytes32 value,
        address module
    ) public {
        MortiseAgentLeaseV2 lease = _lease(kill, tip, until, true, now_);
        bytes memory call;
        if (which == 0) call = abi.encodeCall(MortiseAgentLeaseV2.renew, (_one(value)));
        else if (which == 1) call = abi.encodeCall(MortiseAgentLeaseV2.execute, (new Action[](0)));
        else if (which == 2) call = abi.encodeCall(MortiseAgentLeaseV2.trigger, (module));
        else if (which == 3) call = abi.encodeCall(MortiseAgentLeaseV2.kill, (value));
        else call = abi.encodeCall(MortiseAgentLeaseV2.end, ());
        vm.prank(caller);
        (bool ok,) = address(lease).call(call);
        if (which < 3) assert(!ok);
        assert(lease.ended());
        assert(lease.tip() == tip && lease.leaseUntil() == until);
    }

    /// @notice Only the kill value's preimage ends a lease that has one, and a lease without one cannot be killed.
    function check_killOnlyByPreimage(bytes32 kill, bytes32 tip, uint64 until, uint64 now_, bytes32 value) public {
        MortiseAgentLeaseV2 lease = _lease(kill, tip, until, false, now_);
        try lease.kill(value) {
            assert(kill != bytes32(0));
            assert(_killLink(lease, value) == kill);
            assert(lease.ended());
        } catch {
            assert(!lease.ended());
        }
    }

    /// @notice Only the vault ends a lease with end().
    function check_onlyVaultEnds(address caller, bytes32 tip, uint64 until, uint64 now_) public {
        MortiseAgentLeaseV2 lease = _lease(0, tip, until, false, now_);
        vm.prank(caller);
        try lease.end() {
            assert(caller == VAULT);
            assert(lease.ended());
        } catch {
            assert(caller != VAULT);
            assert(!lease.ended());
        }
    }

    /// @notice Found in review (L1): the Gate's trigger does not check agents, so a lease the vault had removed with
    /// setAgent(lease, 0) could still trigger modules. A live lease now triggers only while the Gate names it as a
    /// live agent; otherwise it refuses before the Gate is reached.
    function check_triggerNeedsTheGateToNameTheLease(
        bytes32 tip,
        uint64 until,
        uint64 now_,
        uint64 agentUntil,
        address module
    ) public {
        MortiseAgentLeaseV2 lease = _lease(0, tip, until, false, now_);
        vm.assume(now_ < until);
        vm.prank(VAULT);
        gate.onInstall("");
        vm.prank(VAULT);
        gate.setAgent(address(lease), agentUntil);
        vm.prank(OPERATOR);
        (bool ok, bytes memory reason) = address(lease).call(abi.encodeCall(MortiseAgentLeaseV2.trigger, (module)));
        bytes4 sel = bytes4(reason);
        if (agentUntil <= now_) {
            assert(!ok);
            assert(sel == MortiseAgentLeaseV2.NotAgent.selector);
        } else {
            assert(ok || sel != MortiseAgentLeaseV2.NotAgent.selector);
        }
    }
}
