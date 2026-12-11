// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {CallSpec, ArgRule, Check, Step} from "../src/adapters/MortiseCallAdapter.sol";
import {MortiseCallAdapterV2, MortiseCallAdapterFactoryV2} from "../src/adapters/MortiseCallAdapterV2.sol";

/// @notice Symbolic proofs with Halmos for MortiseCallAdapterV2, with a real MortiseGate holding the vault's markets.
/// Each holds for every value of its arguments. Real contracts stand as call targets: the adapter only needs code
/// there. Arguments are explored as whole words, zero to two of them, in actions of one or two calls; the exact
/// length check makes longer or partial inputs fail the same way (unit tests cover those). _matchesRules restates
/// the Gate's rule matching for explicit targets, which is all an adapter can list: targets 0 and 1 are refused.
/// @custom:halmos --loop 4
contract MortiseHalmosCallAdapterV2Test is Test {
    address internal constant VAULT = address(0x1001);
    bytes4 internal constant HARVEST = 0x4641257d; // harvest()
    bytes4 internal constant SET_FEE = 0x69fe0e2d; // setFee(uint256)
    bytes4 internal constant CLAIM = 0xaad3ec96; // claim(address,uint256)
    bytes4 internal constant SWEEP = 0x01681a62; // sweep(address)
    bytes4 internal constant NUDGE = 0x5aa247f1; // nudge(int256)

    MortiseGate internal gate;
    MortiseCallAdapterV2 internal adapter;
    address internal targetA;
    address internal targetB;

    function setUp() public {
        gate = new MortiseGate();
        targetA = address(new MortiseGate());
        targetB = address(new MortiseGate());
        CallSpec[] memory specs = new CallSpec[](7);
        // 0: harvest() on A.
        specs[0].target = targetA;
        specs[0].selector = HARVEST;
        // 1: setFee(fee <= 500) on A, once a day.
        specs[1].target = targetA;
        specs[1].selector = SET_FEE;
        specs[1].words = 1;
        specs[1].minInterval = 1 days;
        specs[1].args = new ArgRule[](1);
        specs[1].args[0] = ArgRule(0, Check.AtMost, bytes32(uint256(500)));
        // 2: claim(the vault, 10 <= amount <= 1e18) on B.
        specs[2].target = targetB;
        specs[2].selector = CLAIM;
        specs[2].words = 2;
        specs[2].args = new ArgRule[](3);
        specs[2].args[0] = ArgRule(0, Check.Vault, bytes32(0));
        specs[2].args[1] = ArgRule(1, Check.AtLeast, bytes32(uint256(10)));
        specs[2].args[2] = ArgRule(1, Check.AtMost, bytes32(uint256(1e18)));
        // 3: a plain ETH send of up to 1 ether to B.
        specs[3].target = targetB;
        specs[3].maxValue = 1 ether;
        // 4: sweep(exactly A) on B.
        specs[4].target = targetB;
        specs[4].selector = SWEEP;
        specs[4].words = 1;
        specs[4].args = new ArgRule[](1);
        specs[4].args[0] = ArgRule(0, Check.Equal, bytes32(uint256(uint160(targetA))));
        // 5: nudge(-5 <= step <= 5) on A.
        specs[5].target = targetA;
        specs[5].selector = NUDGE;
        specs[5].words = 1;
        specs[5].args = new ArgRule[](2);
        specs[5].args[0] = ArgRule(0, Check.SignedAtLeast, bytes32(uint256(int256(-5))));
        specs[5].args[1] = ArgRule(0, Check.SignedAtMost, bytes32(uint256(int256(5))));
        // 6: setFee again with its own limit and no interval of its own: it shares entry 1's clock.
        specs[6].target = targetA;
        specs[6].selector = SET_FEE;
        specs[6].words = 1;
        specs[6].args = new ArgRule[](1);
        specs[6].args[0] = ArgRule(0, Check.AtMost, bytes32(uint256(100)));
        address[] memory watched = new address[](1);
        watched[0] = targetA;
        // V2 instances come from a factory; the reserved list holds the Gate.
        address[] memory reserved = new address[](1);
        reserved[0] = address(gate);
        MortiseCallAdapterFactoryV2 factory = new MortiseCallAdapterFactoryV2(address(gate), reserved);
        adapter = MortiseCallAdapterV2(factory.create(specs, watched, bytes32(0)));
        vm.prank(VAULT);
        gate.onInstall("");
    }

    function _args(uint8 words, bytes32 w0, bytes32 w1) internal pure returns (bytes memory) {
        if (words == 0) return "";
        if (words == 1) return abi.encode(w0);
        return abi.encode(w0, w1);
    }

    function _matchesRules(Execution memory c) internal view returns (bool) {
        bytes4 sel = c.callData.length == 0 ? bytes4(0) : bytes4(c.callData);
        CallRule[] memory r = adapter.rules();
        for (uint256 i; i < r.length; ++i) {
            if (r[i].target == c.target && r[i].selector == sel) return true;
        }
        return false;
    }

    /// @dev A plan exists only for a function the vault turned on, and its call is that function on its target,
    /// with exactly its argument words, within its argument and ETH limits, behind the vault's own mark when the
    /// function has an interval; every call matches the adapter's rules, and ETH is declared whenever a call
    /// carries any. The function index is concrete per check: Halmos cannot index the list symbolically.
    function _oneCall(uint8 index, bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) internal {
        vm.assume(words <= 2);
        bytes32 market = adapter.marketOf(index);
        vm.prank(VAULT);
        gate.setMarket(address(adapter), market, on);
        Step[] memory steps = new Step[](1);
        steps[0] = Step(index, value, _args(words, w0, w1));

        Plan memory p = adapter.plan(VAULT, abi.encode(steps));

        assert(on);
        assert(p.market == market);
        CallSpec memory s = adapter.spec(index);
        uint256 n = s.minInterval == 0 ? 1 : 2;
        assert(p.calls.length == n);
        if (n == 2) {
            assert(p.calls[0].target == address(adapter) && p.calls[0].value == 0);
            assert(
                keccak256(p.calls[0].callData) == keccak256(abi.encodeCall(MortiseCallAdapterV2.markCalled, (index)))
            );
        }
        Execution memory c = p.calls[n - 1];
        assert(c.target == s.target);
        assert(c.value == value && value <= s.maxValue);
        assert(words == s.words);
        if (s.selector == bytes4(0)) {
            assert(c.callData.length == 0);
        } else {
            assert(keccak256(c.callData) == keccak256(bytes.concat(s.selector, _args(words, w0, w1))));
        }
        for (uint256 i; i < p.calls.length; ++i) {
            assert(_matchesRules(p.calls[i]));
        }
        assert(p.tokens[0] == targetA);
        assert(p.tokens.length == (value == 0 ? 1 : 2));
        if (value != 0) assert(p.tokens[1] == address(0));
        assert(!p.isSwap);
    }

    function check_HarvestStaysInsideTheList(bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) public {
        _oneCall(0, on, value, words, w0, w1);
    }

    function check_SetFeeStaysInsideTheList(bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) public {
        _oneCall(1, on, value, words, w0, w1);
        assert(uint256(w0) <= 500);
    }

    function check_ClaimStaysInsideTheList(bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) public {
        _oneCall(2, on, value, words, w0, w1);
        assert(w0 == bytes32(uint256(uint160(VAULT))));
        assert(uint256(w1) >= 10 && uint256(w1) <= 1e18);
    }

    function check_EthSendStaysInsideTheList(bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) public {
        _oneCall(3, on, value, words, w0, w1);
        assert(value <= 1 ether);
    }

    function check_SweepStaysInsideTheList(bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) public {
        _oneCall(4, on, value, words, w0, w1);
        assert(w0 == bytes32(uint256(uint160(targetA))));
    }

    function check_NudgeStaysInsideTheList(bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) public {
        _oneCall(5, on, value, words, w0, w1);
        int256 v = int256(uint256(w0));
        assert(v >= -5 && v <= 5);
    }

    function check_SecondSetFeeStaysInsideTheList(bool on, uint256 value, uint8 words, bytes32 w0, bytes32 w1) public {
        _oneCall(6, on, value, words, w0, w1);
        assert(uint256(w0) <= 100);
    }

    /// @notice With tokens the vault added, the plan measures the adapter's tokens, then the vault's, then ETH last
    /// when a call carries value, with no token twice.
    function check_VaultTokensAreMeasured(uint256 value) public {
        address[] memory extra = new address[](2);
        extra[0] = targetB;
        extra[1] = address(gate);
        vm.prank(VAULT);
        adapter.setVaultTokens(extra);
        bytes32 market = adapter.marketOf(3);
        vm.prank(VAULT);
        gate.setMarket(address(adapter), market, true);
        Step[] memory steps = new Step[](1);
        steps[0] = Step(3, value, "");

        Plan memory p = adapter.plan(VAULT, abi.encode(steps));

        assert(p.tokens.length == (value == 0 ? 3 : 4));
        assert(p.tokens[0] == targetA && p.tokens[1] == targetB && p.tokens[2] == address(gate));
        if (value != 0) assert(p.tokens[3] == address(0));
        for (uint256 i; i < p.tokens.length; ++i) {
            for (uint256 j = i + 1; j < p.tokens.length; ++j) {
                assert(p.tokens[i] != p.tokens[j]);
            }
        }
    }

    /// @notice Two calls in one action, an interval-limited setFee and an ETH send: each is checked on its own,
    /// and the plan keeps their order with the mark in front of setFee.
    function check_TwoCallsEachStayInsideTheList(uint256 fee, uint256 va, uint256 vb) public {
        for (uint256 i; i < 7; ++i) {
            bytes32 market = adapter.marketOf(i);
            vm.prank(VAULT);
            gate.setMarket(address(adapter), market, true);
        }
        Step[] memory steps = new Step[](2);
        steps[0] = Step(1, va, abi.encode(fee));
        steps[1] = Step(3, vb, "");

        Plan memory p = adapter.plan(VAULT, abi.encode(steps));

        assert(fee <= 500 && va == 0 && vb <= 1 ether);
        assert(p.calls.length == 3);
        assert(p.calls[0].target == address(adapter));
        assert(p.calls[1].target == targetA && p.calls[1].value == 0);
        assert(p.calls[2].target == targetB && p.calls[2].value == vb && p.calls[2].callData.length == 0);
        for (uint256 i; i < p.calls.length; ++i) {
            assert(_matchesRules(p.calls[i]));
        }
        assert(p.tokens.length == (vb == 0 ? 1 : 2));
        if (vb != 0) assert(p.tokens[1] == address(0));
        assert(p.market == adapter.marketOf(1));
    }

    /// @notice After the vault marks a function at t1, a second mark at t2 succeeds only once the interval passed,
    /// and only the vault moves its own clock.
    function check_IntervalHolds(uint32 t1, uint32 t2, address other) public {
        vm.assume(t1 > 0 && other != VAULT);
        vm.warp(t1);
        vm.prank(VAULT);
        adapter.markCalled(1);
        vm.prank(other);
        adapter.markCalled(1);
        assert(adapter.lastCall(VAULT, 1) == t1);
        vm.warp(t2);
        vm.prank(VAULT);
        adapter.markCalled(1);
        assert(uint256(t2) >= uint256(t1) + 1 days);
        assert(adapter.lastCall(VAULT, 1) == t2);
    }

    /// @notice Two entries of one function share one clock: after entry 1 is marked at t1, entry 6 (no interval of
    /// its own) can be marked at t2 only once entry 1's interval passed.
    function check_OneFunctionOneClock(uint32 t1, uint32 t2) public {
        vm.assume(t1 > 0);
        vm.warp(t1);
        vm.prank(VAULT);
        adapter.markCalled(1);
        vm.warp(t2);
        vm.prank(VAULT);
        adapter.markCalled(6);
        assert(uint256(t2) >= uint256(t1) + 1 days);
        assert(adapter.lastCall(VAULT, 1) == t2);
    }
}
