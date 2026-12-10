// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Execution} from "erc7579/interfaces/IERC7579Account.sol";
import {CallRule, Plan} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseAgentLeaseFactory} from "../src/MortiseAgentLease.sol";
import {
    MortiseCallAdapter,
    MortiseCallAdapterFactory,
    CallSpec,
    ArgRule,
    Check,
    Step
} from "../src/adapters/MortiseCallAdapter.sol";

/// @notice MortiseCallAdapter planning against a real MortiseGate. No chain is needed: the adapter only reads
/// the Gate's market list and code sizes. Actions through a real vault, lease, Gate and partner contract are
/// for the fork tests.
contract MortiseCallAdapterTest is Test {
    bytes4 internal constant HARVEST = bytes4(keccak256("harvest()"));
    bytes4 internal constant SET_FEE = bytes4(keccak256("setFee(uint256)"));
    bytes4 internal constant CLAIM = bytes4(keccak256("claim(address,uint256)"));
    bytes4 internal constant FUND = bytes4(keccak256("fund(uint256)"));

    MortiseGate internal gate;
    MortiseCallAdapterFactory internal factory;
    // Real contracts used only as call targets and watched tokens: the adapter needs code there, nothing more.
    address internal targetA;
    address internal targetB;
    address internal vault;
    address internal otherVault;

    function setUp() public {
        gate = new MortiseGate();
        factory = new MortiseCallAdapterFactory(address(gate));
        targetA = address(new MortiseAgentLeaseFactory(address(gate)));
        targetB = address(new MortiseAgentLeaseFactory(address(1)));
        vault = makeAddr("vault");
        otherVault = makeAddr("otherVault");
        vm.prank(vault);
        gate.onInstall("");
        vm.prank(otherVault);
        gate.onInstall("");
    }

    // ---------------------------------------------------------------- helpers

    function _spec(address target, bytes4 sel, uint8 words, uint256 maxValue)
        internal
        pure
        returns (CallSpec memory s)
    {
        s.target = target;
        s.selector = sel;
        s.words = words;
        s.maxValue = maxValue;
    }

    /// @dev Four functions: harvest() on A; setFee(uint256 <= 500) on A; claim(vault, amount <= 1e18) on B;
    /// fund(uint256) on B with up to 1 ether.
    function _specs() internal view returns (CallSpec[] memory specs) {
        specs = new CallSpec[](4);
        specs[0] = _spec(targetA, HARVEST, 0, 0);
        specs[1] = _spec(targetA, SET_FEE, 1, 0);
        specs[1].args = new ArgRule[](1);
        specs[1].args[0] = ArgRule(0, Check.AtMost, bytes32(uint256(500)));
        specs[2] = _spec(targetB, CLAIM, 2, 0);
        specs[2].args = new ArgRule[](2);
        specs[2].args[0] = ArgRule(0, Check.Vault, bytes32(0));
        specs[2].args[1] = ArgRule(1, Check.AtMost, bytes32(uint256(1e18)));
        specs[3] = _spec(targetB, FUND, 1, 1 ether);
    }

    function _watched() internal view returns (address[] memory w) {
        w = new address[](1);
        w[0] = address(gate);
    }

    function _adapter() internal returns (MortiseCallAdapter) {
        return MortiseCallAdapter(factory.create(_specs(), _watched(), bytes32(0)));
    }

    function _enable(address v, MortiseCallAdapter a, uint256 index, bool on) internal {
        bytes32 market = a.marketOf(index);
        vm.prank(v);
        gate.setMarket(address(a), market, on);
    }

    function _enableAll(address v, MortiseCallAdapter a) internal {
        for (uint256 i; i < a.specCount(); ++i) {
            _enable(v, a, i, true);
        }
    }

    function _one(uint256 spec, uint256 value, bytes memory args) internal pure returns (bytes memory) {
        Step[] memory steps = new Step[](1);
        steps[0] = Step(spec, value, args);
        return abi.encode(steps);
    }

    function _deploy(CallSpec[] memory specs, address[] memory watched) internal returns (address) {
        return address(new MortiseCallAdapter(address(gate), specs, watched));
    }

    /// @dev The Gate's own matching: every call must match one of the adapter's rules.
    function _assertMatchesRules(MortiseCallAdapter a, Plan memory p) internal view {
        CallRule[] memory r = a.rules();
        for (uint256 i; i < p.calls.length; ++i) {
            bytes memory d = p.calls[i].callData;
            bytes4 sel = d.length == 0 ? bytes4(0) : bytes4(d);
            bool found;
            for (uint256 j; j < r.length; ++j) {
                if (r[j].target == p.calls[i].target && r[j].selector == sel) found = true;
            }
            assertTrue(found, "call outside the rules");
            assertTrue(r.length > 0 && p.calls[i].target != address(0), "target");
        }
    }

    // ---------------------------------------------------------------- creation

    function test_RulesAreDeduplicatedAndFixed() public {
        CallSpec[] memory specs = _specs();
        // A second setFee entry with a different limit shares the rule (targetA, setFee).
        CallSpec[] memory more = new CallSpec[](5);
        for (uint256 i; i < 4; ++i) {
            more[i] = specs[i];
        }
        more[4] = _spec(targetA, SET_FEE, 1, 0);
        MortiseCallAdapter a = MortiseCallAdapter(_deploy(more, _watched()));
        CallRule[] memory r = a.rules();
        assertEq(r.length, 4, "four distinct call shapes");
        assertEq(r[0].target, targetA);
        assertEq(r[0].selector, HARVEST);
        assertEq(r[1].selector, SET_FEE);
        assertEq(r[2].target, targetB);
        assertEq(r[2].selector, CLAIM);
        assertEq(r[3].selector, FUND);
        assertEq(a.specCount(), 5);
        assertEq(a.GATE(), address(gate));
    }

    function test_SpecReadsBackAsListed() public {
        MortiseCallAdapter a = _adapter();
        CallSpec memory s = a.spec(2);
        assertEq(s.target, targetB);
        assertEq(s.selector, CLAIM);
        assertEq(s.words, 2);
        assertEq(s.maxValue, 0);
        assertEq(s.args.length, 2);
        assertEq(uint8(s.args[0].check), uint8(Check.Vault));
        assertEq(s.args[1].index, 1);
        assertEq(uint256(s.args[1].value), 1e18);
        address[] memory w = a.watchedTokens();
        assertEq(w.length, 1);
        assertEq(w[0], address(gate));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.UnknownSpec.selector, 4));
        a.spec(4);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.UnknownSpec.selector, 4));
        a.marketOf(4);
    }

    function test_MarketsDifferPerFunction() public {
        MortiseCallAdapter a = _adapter();
        for (uint256 i; i < 4; ++i) {
            for (uint256 j = i + 1; j < 4; ++j) {
                assertTrue(a.marketOf(i) != a.marketOf(j), "distinct markets");
            }
        }
        assertEq(a.marketOf(1), keccak256(abi.encode(uint256(1), targetA, SET_FEE)));
    }

    function test_RevertWhen_ZeroGate() public {
        vm.expectRevert(MortiseCallAdapter.ZeroAddress.selector);
        new MortiseCallAdapter(address(0), _specs(), _watched());
        vm.expectRevert(MortiseCallAdapterFactory.ZeroAddress.selector);
        new MortiseCallAdapterFactory(address(0));
    }

    function test_RevertWhen_NoSpecsOrTooMany() public {
        vm.expectRevert(MortiseCallAdapter.NoSpecs.selector);
        _deploy(new CallSpec[](0), _watched());
        CallSpec[] memory many = new CallSpec[](65);
        for (uint256 i; i < 65; ++i) {
            many[i] = _spec(targetA, HARVEST, 0, 0);
        }
        vm.expectRevert(MortiseCallAdapter.TooManySpecs.selector);
        _deploy(many, _watched());
        CallSpec[] memory most = new CallSpec[](64);
        for (uint256 i; i < 64; ++i) {
            most[i] = _spec(targetA, HARVEST, 0, 0);
        }
        assertEq(MortiseCallAdapter(_deploy(most, _watched())).rules().length, 1, "64 fit");
    }

    function test_RevertWhen_ReservedOrEmptyTarget() public {
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(address(0), HARVEST, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ReservedTarget.selector, address(0)));
        _deploy(specs, _watched());
        specs[0].target = address(1);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ReservedTarget.selector, address(1)));
        _deploy(specs, _watched());
        address eoa = makeAddr("eoa");
        specs[0].target = eoa;
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NoCode.selector, eoa));
        _deploy(specs, _watched());
    }

    /// @dev Every refused function, by signature: a wrong number in the adapter's list fails here.
    function test_RevertWhen_SelectorHandsOverAssetsOrControl() public {
        string[55] memory refused = [
            "approve(address,uint256)",
            "increaseAllowance(address,uint256)",
            "permit(address,address,uint256,uint256,uint8,bytes32,bytes32)",
            "permit(address,address,uint256,uint256,bool,uint8,bytes32,bytes32)",
            "approve(address,address,uint160,uint48)",
            "setApprovalForAll(address,bool)",
            "transfer(address,uint256)",
            "transferFrom(address,address,uint256)",
            "transferAndCall(address,uint256,bytes)",
            "safeTransferFrom(address,address,uint256)",
            "safeTransferFrom(address,address,uint256,bytes)",
            "safeTransferFrom(address,address,uint256,uint256,bytes)",
            "safeBatchTransferFrom(address,address,uint256[],uint256[],bytes)",
            "send(address,uint256,bytes)",
            "authorizeOperator(address)",
            "delegate(address)",
            "delegateBySig(address,uint256,uint256,uint8,bytes32,bytes32)",
            "transferOwnership(address)",
            "renounceOwnership()",
            "setOwner(address)",
            "changeOwner(address)",
            "setPendingOwner(address)",
            "grantRole(bytes32,address)",
            "revokeRole(bytes32,address)",
            "renounceRole(bytes32,address)",
            "beginDefaultAdminTransfer(address)",
            "setAdmin(address)",
            "_setPendingAdmin(address)",
            "upgradeTo(address)",
            "upgradeToAndCall(address,bytes)",
            "changeAdmin(address)",
            "upgrade(address,address)",
            "upgradeAndCall(address,address,bytes)",
            "changeProxyAdmin(address,address)",
            "addOwnerWithThreshold(address,uint256)",
            "swapOwner(address,address,address)",
            "enableModule(address)",
            "setGuard(address)",
            "setFallbackHandler(address)",
            "execTransaction(address,uint256,bytes,uint8,uint256,uint256,uint256,address,address,bytes)",
            "execTransactionFromModule(address,uint256,bytes,uint8)",
            "execTransactionFromModuleReturnData(address,uint256,bytes,uint8)",
            "approveHash(bytes32)",
            "multicall(bytes[])",
            "multicall(uint256,bytes[])",
            "multicall(bytes32,bytes[])",
            "execute(address,uint256,bytes)",
            "executeBatch(address[],uint256[],bytes[])",
            "aggregate((address,bytes)[])",
            "aggregate3((address,bool,bytes)[])",
            "tryAggregate(bool,(address,bytes)[])",
            "schedule(address,uint256,bytes,bytes32,bytes32,uint256)",
            "scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)",
            "setVaultTokens(address[])",
            "markCalled(uint256)"
        ];
        CallSpec[] memory specs = new CallSpec[](1);
        for (uint256 i; i < refused.length; ++i) {
            bytes4 sel = bytes4(keccak256(bytes(refused[i])));
            specs[0] = _spec(targetA, sel, 1, 0);
            vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.RefusedSelector.selector, sel));
            _deploy(specs, _watched());
        }
        // A selector next to a refused one is accepted.
        specs[0] = _spec(targetA, bytes4(uint32(0x095ea7b3) + 1), 1, 0);
        _deploy(specs, _watched());
    }

    function test_RevertWhen_TargetIsTheAdapterItself() public {
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(vm.computeCreateAddress(address(this), vm.getNonce(address(this))), HARVEST, 0, 0);
        vm.expectRevert(MortiseCallAdapter.SelfTarget.selector);
        _deploy(specs, _watched());
    }

    function test_RevertWhen_WordsOrArgRulesAreWrong() public {
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(targetA, SET_FEE, 33, 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.TooManyWords.selector, uint8(33)));
        _deploy(specs, _watched());

        specs[0] = _spec(targetA, bytes4(0), 1, 1 ether);
        vm.expectRevert(MortiseCallAdapter.EmptyCallWithArgs.selector);
        _deploy(specs, _watched());

        // Rule past the last word.
        specs[0] = _spec(targetA, SET_FEE, 1, 0);
        specs[0].args = new ArgRule[](1);
        specs[0].args[0] = ArgRule(1, Check.Equal, bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgRule.selector, 0, 0));
        _deploy(specs, _watched());

        // Rules out of order.
        specs[0] = _spec(targetB, CLAIM, 2, 0);
        specs[0].args = new ArgRule[](2);
        specs[0].args[0] = ArgRule(1, Check.AtMost, bytes32(uint256(1)));
        specs[0].args[1] = ArgRule(0, Check.Vault, bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgRule.selector, 0, 1));
        _deploy(specs, _watched());

        // A lower bound needs an upper bound of the same kind on the same word.
        specs[0] = _spec(targetB, CLAIM, 2, 0);
        specs[0].args = new ArgRule[](1);
        specs[0].args[0] = ArgRule(1, Check.AtLeast, bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgRule.selector, 0, 0));
        _deploy(specs, _watched());
        specs[0].args = new ArgRule[](2);
        specs[0].args[0] = ArgRule(0, Check.AtMost, bytes32(uint256(9)));
        specs[0].args[1] = ArgRule(1, Check.AtLeast, bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgRule.selector, 0, 1));
        _deploy(specs, _watched());
        specs[0].args[0] = ArgRule(1, Check.SignedAtLeast, bytes32(uint256(1)));
        specs[0].args[1] = ArgRule(1, Check.AtMost, bytes32(uint256(9)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgRule.selector, 0, 0));
        _deploy(specs, _watched());

        // A Vault rule carries no value.
        specs[0].args = new ArgRule[](1);
        specs[0].args[0] = ArgRule(0, Check.Vault, bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgRule.selector, 0, 0));
        _deploy(specs, _watched());
    }

    function test_RevertWhen_WatchedTokensAreWrong() public {
        address[] memory w = new address[](1);
        vm.expectRevert(MortiseCallAdapter.ZeroAddress.selector);
        _deploy(_specs(), w);
        address eoa = makeAddr("eoa");
        w[0] = eoa;
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NoCode.selector, eoa));
        _deploy(_specs(), w);
        w = new address[](2);
        w[0] = targetA;
        w[1] = targetA;
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.DuplicateWatched.selector, targetA));
        _deploy(_specs(), w);
        w = new address[](17);
        vm.expectRevert(MortiseCallAdapter.TooManyWatched.selector);
        _deploy(_specs(), w);
    }

    // ---------------------------------------------------------------- planning

    function test_PlanOneCall() public {
        MortiseCallAdapter a = _adapter();
        _enable(vault, a, 1, true);
        Plan memory p = a.plan(vault, _one(1, 0, abi.encode(uint256(500))));
        assertEq(p.market, a.marketOf(1));
        assertEq(p.calls.length, 1);
        assertEq(p.calls[0].target, targetA);
        assertEq(p.calls[0].value, 0);
        assertEq(p.calls[0].callData, abi.encodeWithSelector(SET_FEE, uint256(500)));
        assertEq(p.tokens.length, 1, "watched only, no ETH");
        assertEq(p.tokens[0], address(gate));
        assertFalse(p.isSwap);
        _assertMatchesRules(a, p);
    }

    function test_PlanNoArgsAndManyCalls() public {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        Step[] memory steps = new Step[](3);
        steps[0] = Step(0, 0, "");
        steps[1] = Step(2, 0, abi.encode(vault, uint256(1e18)));
        steps[2] = Step(3, 1 ether, abi.encode(uint256(7)));
        Plan memory p = a.plan(vault, abi.encode(steps));
        assertEq(p.market, a.marketOf(0), "market of the first call");
        assertEq(p.calls.length, 3);
        assertEq(p.calls[0].callData, abi.encodeWithSelector(HARVEST));
        assertEq(p.calls[1].callData, abi.encodeWithSelector(CLAIM, vault, uint256(1e18)));
        assertEq(p.calls[2].target, targetB);
        assertEq(p.calls[2].value, 1 ether);
        assertEq(p.tokens.length, 2, "watched plus ETH");
        assertEq(p.tokens[0], address(gate));
        assertEq(p.tokens[1], address(0));
        _assertMatchesRules(a, p);
    }

    function test_PlainEthSend() public {
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(targetB, bytes4(0), 0, 0.1 ether);
        MortiseCallAdapter a = MortiseCallAdapter(_deploy(specs, new address[](0)));
        _enable(vault, a, 0, true);
        Plan memory p = a.plan(vault, _one(0, 0.1 ether, ""));
        assertEq(p.calls[0].callData.length, 0, "empty call data");
        assertEq(p.calls[0].value, 0.1 ether);
        assertEq(p.tokens.length, 1);
        assertEq(p.tokens[0], address(0));
        assertEq(a.rules()[0].selector, bytes4(0));
        _assertMatchesRules(a, p);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ValueTooHigh.selector, 0, 0.1 ether + 1));
        a.plan(vault, _one(0, 0.1 ether + 1, ""));
    }

    function test_RevertWhen_FunctionNotEnabledForThisVault() public {
        MortiseCallAdapter a = _adapter();
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 0));
        a.plan(vault, _one(0, 0, ""));

        _enable(vault, a, 0, true);
        a.plan(vault, _one(0, 0, ""));
        // Turning one function on does not turn on another, nor the same one for another vault.
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 1));
        a.plan(vault, _one(1, 0, abi.encode(uint256(1))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 0));
        a.plan(otherVault, _one(0, 0, ""));

        // Off again.
        _enable(vault, a, 0, false);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 0));
        a.plan(vault, _one(0, 0, ""));
    }

    function test_RevertWhen_OneOfManyCallsNotEnabled() public {
        MortiseCallAdapter a = _adapter();
        _enable(vault, a, 0, true);
        Step[] memory steps = new Step[](2);
        steps[0] = Step(0, 0, "");
        steps[1] = Step(1, 0, abi.encode(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 1));
        a.plan(vault, abi.encode(steps));
    }

    function test_OpenMarketsDoNotEnableFunctions() public {
        MortiseCallAdapter a = _adapter();
        address agent = makeAddr("agent");
        vm.prank(vault);
        gate.setOpenMarkets(agent, address(a), true);
        assertTrue(gate.hasOpenMarkets(vault, agent, address(a)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 0));
        a.plan(vault, _one(0, 0, ""));
    }

    function test_RevertWhen_UninstalledVault() public {
        MortiseCallAdapter a = _adapter();
        _enable(vault, a, 0, true);
        vm.prank(vault);
        gate.onUninstall("");
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 0));
        a.plan(vault, _one(0, 0, ""));
    }

    function test_RevertWhen_NoStepsOrUnknownSpec() public {
        MortiseCallAdapter a = _adapter();
        vm.expectRevert(MortiseCallAdapter.NoSteps.selector);
        a.plan(vault, abi.encode(new Step[](0)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.UnknownSpec.selector, 4));
        a.plan(vault, _one(4, 0, ""));
        vm.expectRevert();
        a.plan(vault, hex"1234");
    }

    function test_RevertWhen_EthNotAllowedOrTooMuch() public {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ValueTooHigh.selector, 0, 1));
        a.plan(vault, _one(0, 1, ""));
        a.plan(vault, _one(3, 1 ether, abi.encode(uint256(1))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ValueTooHigh.selector, 3, 1 ether + 1));
        a.plan(vault, _one(3, 1 ether + 1, abi.encode(uint256(1))));
    }

    function test_RevertWhen_ArgsHaveWrongLength() public {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgsLength.selector, 0));
        a.plan(vault, _one(0, 0, abi.encode(uint256(1))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgsLength.selector, 1));
        a.plan(vault, _one(1, 0, ""));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgsLength.selector, 1));
        a.plan(vault, _one(1, 0, abi.encodePacked(uint256(1), uint8(0))));
        // A one-word bytes argument encodes as three words, so it does not fit a one-word function.
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.BadArgsLength.selector, 1));
        a.plan(vault, _one(1, 0, abi.encode(bytes("x"))));
    }

    /// @dev Free words are free whatever they encode: a dynamic argument fits when its words are listed. This is
    /// why the lister must judge every free word, and why call wrappers are refused.
    function test_DynamicArgumentFitsWhenItsWordsAreListed() public {
        bytes4 exec = bytes4(keccak256("exec(bytes)"));
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(targetA, exec, 3, 0);
        MortiseCallAdapter a = MortiseCallAdapter(_deploy(specs, new address[](0)));
        _enable(vault, a, 0, true);
        Plan memory p = a.plan(vault, _one(0, 0, abi.encode(bytes("any 32 bytes the agent picks"))));
        assertEq(p.calls[0].callData, abi.encodeWithSelector(exec, bytes("any 32 bytes the agent picks")));
    }

    function test_ArgLimitsAtLeastRangeAndSigned() public {
        bytes4 sweep = bytes4(keccak256("sweep(uint256,int256,uint256)"));
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(targetA, sweep, 3, 0);
        specs[0].args = new ArgRule[](6);
        // Word 0: at least 100 (a minimum output). Word 1: between -5 and 5 as int256. Word 2: exactly the max.
        specs[0].args[0] = ArgRule(0, Check.AtLeast, bytes32(uint256(100)));
        specs[0].args[1] = ArgRule(0, Check.AtMost, bytes32(type(uint256).max));
        specs[0].args[2] = ArgRule(1, Check.SignedAtLeast, bytes32(uint256(int256(-5))));
        specs[0].args[3] = ArgRule(1, Check.SignedAtMost, bytes32(uint256(int256(5))));
        specs[0].args[4] = ArgRule(2, Check.AtLeast, bytes32(type(uint256).max));
        specs[0].args[5] = ArgRule(2, Check.AtMost, bytes32(type(uint256).max));
        MortiseCallAdapter a = MortiseCallAdapter(_deploy(specs, new address[](0)));
        _enable(vault, a, 0, true);
        uint256 max = type(uint256).max;
        a.plan(vault, _one(0, 0, abi.encode(uint256(100), int256(-5), max)));
        a.plan(vault, _one(0, 0, abi.encode(max, int256(5), max)));
        a.plan(vault, _one(0, 0, abi.encode(uint256(1000), int256(0), max)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 0));
        a.plan(vault, _one(0, 0, abi.encode(uint256(99), int256(0), max)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 1));
        a.plan(vault, _one(0, 0, abi.encode(uint256(100), int256(-6), max)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 1));
        a.plan(vault, _one(0, 0, abi.encode(uint256(100), int256(6), max)));
        // A word with the top bit set is a negative int256: 2**255 is the lowest, far below -5.
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 1));
        a.plan(vault, _one(0, 0, abi.encode(uint256(100), uint256(1) << 255, max)));
        // As unsigned the same word would pass an AtLeast of 100; signed it is -1, inside the range.
        a.plan(vault, _one(0, 0, abi.encode(uint256(100), max, max)));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 2));
        a.plan(vault, _one(0, 0, abi.encode(uint256(100), int256(0), max - 1)));
    }

    function test_SameFunctionTwiceAndEthOnEveryStep() public {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        Step[] memory steps = new Step[](3);
        steps[0] = Step(3, 1 ether, abi.encode(uint256(1)));
        steps[1] = Step(3, 1 ether, abi.encode(uint256(2)));
        steps[2] = Step(3, 0, abi.encode(uint256(3)));
        Plan memory p = a.plan(vault, abi.encode(steps));
        assertEq(p.calls.length, 3);
        assertEq(p.calls[0].value + p.calls[1].value, 2 ether, "each call within its own limit");
        assertEq(p.tokens.length, 2);
        assertEq(p.tokens[1], address(0), "ETH declared once");
        steps[2].value = 1 ether + 1;
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ValueTooHigh.selector, 3, 1 ether + 1));
        a.plan(vault, abi.encode(steps));
    }

    function test_EmptyCallWithoutEthIsListedAsIs() public {
        CallSpec[] memory specs = new CallSpec[](2);
        specs[0] = _spec(targetB, bytes4(0), 0, 0);
        specs[1] = _spec(targetB, bytes4(0), 0, 1 ether);
        MortiseCallAdapter a = MortiseCallAdapter(_deploy(specs, new address[](0)));
        assertEq(a.rules().length, 1, "one call shape");
        assertTrue(a.marketOf(0) != a.marketOf(1), "same shape, own markets");
        _enable(vault, a, 0, true);
        Plan memory p = a.plan(vault, _one(0, 0, ""));
        assertEq(p.calls[0].callData.length, 0);
        assertEq(p.tokens.length, 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ValueTooHigh.selector, 0, 1));
        a.plan(vault, _one(0, 1, ""));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NotEnabled.selector, 1));
        a.plan(vault, _one(1, 1, ""));
    }

    function test_VaultTokensAreMeasuredForThatVaultOnly() public {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        _enableAll(otherVault, a);
        address[] memory extra = new address[](2);
        extra[0] = targetA;
        extra[1] = targetB;
        vm.expectEmit(true, false, false, true, address(a));
        emit MortiseCallAdapter.VaultTokensSet(vault, extra);
        vm.prank(vault);
        a.setVaultTokens(extra);
        assertEq(a.vaultTokens(vault).length, 2);
        assertEq(a.vaultTokens(otherVault).length, 0);

        Plan memory p = a.plan(vault, _one(3, 1, abi.encode(uint256(1))));
        assertEq(p.tokens.length, 4, "watched, the vault's two, then ETH");
        assertEq(p.tokens[0], address(gate));
        assertEq(p.tokens[1], targetA);
        assertEq(p.tokens[2], targetB);
        assertEq(p.tokens[3], address(0));
        p = a.plan(otherVault, _one(3, 1, abi.encode(uint256(1))));
        assertEq(p.tokens.length, 2, "another vault keeps its own list");

        // Replaced, then cleared.
        address[] memory one = new address[](1);
        one[0] = targetB;
        vm.prank(vault);
        a.setVaultTokens(one);
        assertEq(a.vaultTokens(vault)[0], targetB);
        vm.prank(vault);
        a.setVaultTokens(new address[](0));
        assertEq(a.plan(vault, _one(0, 0, "")).tokens.length, 1);
    }

    function test_RevertWhen_VaultTokensAreWrong() public {
        MortiseCallAdapter a = _adapter();
        address[] memory t = new address[](1);
        vm.prank(vault);
        vm.expectRevert(MortiseCallAdapter.ZeroAddress.selector);
        a.setVaultTokens(t);
        address eoa = makeAddr("eoa");
        t[0] = eoa;
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.NoCode.selector, eoa));
        a.setVaultTokens(t);
        // Already watched by the adapter.
        t[0] = address(gate);
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.DuplicateWatched.selector, address(gate)));
        a.setVaultTokens(t);
        t = new address[](2);
        t[0] = targetA;
        t[1] = targetA;
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.DuplicateWatched.selector, targetA));
        a.setVaultTokens(t);
        vm.prank(vault);
        vm.expectRevert(MortiseCallAdapter.TooManyWatched.selector);
        a.setVaultTokens(new address[](17));
    }

    /// @dev Valid input built from the limits is always planned, and the plan carries it unchanged.
    function testFuzz_ValidInputIsAlwaysPlanned(uint256 fee, uint256 amount, uint256 v, uint256 fundArg) public {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        fee = bound(fee, 0, 500);
        amount = bound(amount, 0, 1e18);
        v = bound(v, 0, 1 ether);
        Step[] memory steps = new Step[](4);
        steps[0] = Step(0, 0, "");
        steps[1] = Step(1, 0, abi.encode(fee));
        steps[2] = Step(2, 0, abi.encode(vault, amount));
        steps[3] = Step(3, v, abi.encode(fundArg));
        Plan memory p = a.plan(vault, abi.encode(steps));
        assertEq(p.calls[1].callData, abi.encodeWithSelector(SET_FEE, fee));
        assertEq(p.calls[2].callData, abi.encodeWithSelector(CLAIM, vault, amount));
        assertEq(p.calls[3].callData, abi.encodeWithSelector(FUND, fundArg));
        assertEq(p.calls[3].value, v);
        assertEq(p.tokens.length, v == 0 ? 1 : 2);
        _assertMatchesRules(a, p);
    }

    function test_ArgLimits() public {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        _enableAll(otherVault, a);
        // AtMost.
        a.plan(vault, _one(1, 0, abi.encode(uint256(0))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 1, 0));
        a.plan(vault, _one(1, 0, abi.encode(uint256(501))));
        // Vault: the recipient must be the acting vault, whichever vault acts.
        a.plan(otherVault, _one(2, 0, abi.encode(otherVault, uint256(5))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 2, 0));
        a.plan(vault, _one(2, 0, abi.encode(otherVault, uint256(5))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 2, 0));
        a.plan(vault, _one(2, 0, abi.encode(uint256(uint160(vault)) | (1 << 200), uint256(5))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 2, 1));
        a.plan(vault, _one(2, 0, abi.encode(vault, uint256(1e18 + 1))));
    }

    function test_EqualLimit() public {
        address payee = makeAddr("payee");
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(targetB, CLAIM, 2, 0);
        specs[0].args = new ArgRule[](1);
        specs[0].args[0] = ArgRule(0, Check.Equal, bytes32(uint256(uint160(payee))));
        MortiseCallAdapter a = MortiseCallAdapter(_deploy(specs, new address[](0)));
        _enable(vault, a, 0, true);
        Plan memory p = a.plan(vault, _one(0, 0, abi.encode(payee, type(uint256).max)));
        assertEq(p.tokens.length, 0, "nothing watched, no ETH");
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 0));
        a.plan(vault, _one(0, 0, abi.encode(vault, uint256(1))));
    }

    /// @dev Whatever the agent sends, a planned call is a listed function with the listed target, exact length
    /// and value within its limit, and every limited word holds.
    function testFuzz_PlannedCallsStayInsideTheList(uint256 spec, uint256 value, uint256 w0, uint256 w1, uint8 len)
        public
    {
        MortiseCallAdapter a = _adapter();
        _enableAll(vault, a);
        spec = bound(spec, 0, 4);
        len = uint8(bound(len, 0, 3));
        bytes memory args;
        if (len == 1) args = abi.encode(w0);
        if (len == 2) args = abi.encode(w0, w1);
        if (len == 3) args = abi.encode(w0, w1, w0);
        try a.plan(vault, _one(spec, value, args)) returns (Plan memory p) {
            assertLt(spec, 4);
            CallSpec memory s = a.spec(spec);
            assertEq(p.calls[0].target, s.target);
            assertLe(p.calls[0].value, s.maxValue);
            assertEq(p.calls[0].callData.length, 4 + 32 * uint256(s.words));
            assertEq(bytes4(p.calls[0].callData), s.selector);
            if (spec == 1) assertLe(w0, 500);
            if (spec == 2) {
                assertEq(w0, uint256(uint160(vault)));
                assertLe(w1, 1e18);
            }
            assertEq(p.tokens.length, value == 0 ? 1 : 2);
            _assertMatchesRules(a, p);
        } catch {}
    }

    // ---------------------------------------------------------------- minimum interval

    /// @dev harvest() is function 0 with no interval; setFee is function 1 with a one-day interval.
    function _intervalAdapter() internal returns (MortiseCallAdapter a) {
        CallSpec[] memory specs = new CallSpec[](2);
        specs[0] = _spec(targetA, HARVEST, 0, 0);
        specs[1] = _spec(targetA, SET_FEE, 1, 0);
        specs[1].minInterval = 1 days;
        a = MortiseCallAdapter(_deploy(specs, new address[](0)));
        _enableAll(vault, a);
        _enableAll(otherVault, a);
    }

    function test_IntervalAddsTheMarkCallInFront() public {
        MortiseCallAdapter a = _intervalAdapter();
        CallRule[] memory r = a.rules();
        assertEq(r.length, 3, "harvest, setFee, markCalled");
        assertEq(r[2].target, address(a));
        assertEq(r[2].selector, MortiseCallAdapter.markCalled.selector);
        assertEq(a.spec(1).minInterval, 1 days);
        assertEq(a.spec(0).minInterval, 0);

        Step[] memory steps = new Step[](2);
        steps[0] = Step(0, 0, "");
        steps[1] = Step(1, 0, abi.encode(uint256(7)));
        Plan memory p = a.plan(vault, abi.encode(steps));
        assertEq(p.calls.length, 3);
        assertEq(p.calls[0].callData, abi.encodeWithSelector(HARVEST), "harvest has no interval");
        assertEq(p.calls[1].target, address(a));
        assertEq(p.calls[1].callData, abi.encodeCall(MortiseCallAdapter.markCalled, (1)));
        assertEq(p.calls[2].callData, abi.encodeWithSelector(SET_FEE, uint256(7)));
        assertEq(p.market, a.marketOf(0), "market of the first step");
        _assertMatchesRules(a, p);
    }

    function test_IntervalHoldsPerVault() public {
        MortiseCallAdapter a = _intervalAdapter();
        vm.warp(1_000_000);
        // The vault runs the planned mark call when the action executes.
        vm.prank(vault);
        a.markCalled(1);
        assertEq(a.lastCall(vault, 1), 1_000_000);
        assertEq(a.lastCall(vault, 0), 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.TooSoon.selector, 1, 1_000_000 + 1 days));
        a.plan(vault, _one(1, 0, abi.encode(uint256(1))));
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.TooSoon.selector, 1, 1_000_000 + 1 days));
        a.markCalled(1);
        // Another vault and another function are not held back.
        a.plan(otherVault, _one(1, 0, abi.encode(uint256(1))));
        a.plan(vault, _one(0, 0, ""));

        vm.warp(1_000_000 + 1 days - 1);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.TooSoon.selector, 1, 1_000_000 + 1 days));
        a.plan(vault, _one(1, 0, abi.encode(uint256(1))));
        vm.warp(1_000_000 + 1 days);
        a.plan(vault, _one(1, 0, abi.encode(uint256(1))));
        vm.prank(vault);
        a.markCalled(1);
        assertEq(a.lastCall(vault, 1), 1_000_000 + 1 days);
    }

    function test_IntervalAllowsOneCallPerAction() public {
        MortiseCallAdapter a = _intervalAdapter();
        Step[] memory steps = new Step[](2);
        steps[0] = Step(1, 0, abi.encode(uint256(1)));
        steps[1] = Step(1, 0, abi.encode(uint256(2)));
        Plan memory p = a.plan(vault, abi.encode(steps));
        assertEq(p.calls.length, 4);
        // Run as the vault would, in order: the second mark call refuses.
        vm.startPrank(vault);
        (bool ok,) = p.calls[0].target.call(p.calls[0].callData);
        assertTrue(ok);
        (ok,) = p.calls[2].target.call(p.calls[2].callData);
        assertFalse(ok, "second call in the same action is too soon");
        vm.stopPrank();
    }

    function test_RevertWhen_MarkCalledForUnknownSpec() public {
        MortiseCallAdapter a = _intervalAdapter();
        vm.prank(vault);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.UnknownSpec.selector, 2));
        a.markCalled(2);
    }

    function test_OneFunctionListedTwiceSharesOneClock() public {
        CallSpec[] memory specs = new CallSpec[](3);
        specs[0] = _spec(targetA, SET_FEE, 1, 0);
        specs[0].minInterval = 1 days;
        // Another entry for the same function, with other limits and no interval of its own.
        specs[1] = _spec(targetA, SET_FEE, 1, 1);
        specs[1].args = new ArgRule[](1);
        specs[1].args[0] = ArgRule(0, Check.AtMost, bytes32(uint256(400)));
        specs[2] = _spec(targetB, SET_FEE, 1, 0);
        specs[2].minInterval = 1 hours;
        MortiseCallAdapter a = MortiseCallAdapter(_deploy(specs, new address[](0)));
        _enableAll(vault, a);
        assertEq(a.spec(1).minInterval, 1 days, "the longest interval of the function applies");
        assertEq(a.spec(2).minInterval, 1 hours, "another target keeps its own");

        vm.warp(1_000_000);
        vm.prank(vault);
        a.markCalled(0);
        assertEq(a.lastCall(vault, 1), 1_000_000, "one clock for the function");
        assertEq(a.lastCall(vault, 2), 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.TooSoon.selector, 1, 1_000_000 + 1 days));
        a.plan(vault, _one(1, 0, abi.encode(uint256(1))));
        a.plan(vault, _one(2, 0, abi.encode(uint256(1))));
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.UnknownSpec.selector, 3));
        a.lastCall(vault, 3);
    }

    function test_NoIntervalAddsNoMarkCall() public {
        MortiseCallAdapter a = _adapter();
        CallRule[] memory r = a.rules();
        for (uint256 i; i < r.length; ++i) {
            assertTrue(r[i].target != address(a), "no self rule without an interval");
        }
    }

    // ---------------------------------------------------------------- factory

    function test_FactoryCreatesAtPredictedAddressOnce() public {
        CallSpec[] memory specs = _specs();
        address[] memory w = _watched();
        address predicted = factory.predict(specs, w, bytes32("partner"));
        assertFalse(factory.isAdapter(predicted));
        vm.expectEmit(true, true, false, false, address(factory));
        emit MortiseCallAdapterFactory.AdapterCreated(predicted, bytes32("partner"));
        address a = factory.create(specs, w, bytes32("partner"));
        assertEq(a, predicted);
        assertTrue(factory.isAdapter(a));
        assertEq(MortiseCallAdapter(a).GATE(), address(gate));
        // A second create returns the same instance.
        vm.recordLogs();
        assertEq(factory.create(specs, w, bytes32("partner")), a);
        assertEq(vm.getRecordedLogs().length, 0, "no second event");
    }

    function test_FactoryAddressFollowsTheWholeConfiguration() public view {
        CallSpec[] memory specs = _specs();
        address[] memory w = _watched();
        address base = factory.predict(specs, w, bytes32(0));
        assertTrue(factory.predict(specs, w, bytes32(uint256(1))) != base, "salt");
        assertTrue(factory.predict(specs, new address[](0), bytes32(0)) != base, "watched");
        specs[1].args[0].value = bytes32(uint256(501));
        assertTrue(factory.predict(specs, w, bytes32(0)) != base, "argument limit");
        specs = _specs();
        specs[3].maxValue = 2 ether;
        assertTrue(factory.predict(specs, w, bytes32(0)) != base, "ETH limit");
        assertFalse(factory.isAdapter(base));
        assertFalse(factory.isAdapter(address(gate)));
    }

    function test_FactoryPassesCreationChecksThrough() public {
        CallSpec[] memory specs = new CallSpec[](1);
        specs[0] = _spec(targetA, bytes4(0xf2fde38b), 1, 0);
        vm.expectRevert(abi.encodeWithSelector(MortiseCallAdapter.RefusedSelector.selector, bytes4(0xf2fde38b)));
        factory.create(specs, new address[](0), bytes32(0));
    }
}
