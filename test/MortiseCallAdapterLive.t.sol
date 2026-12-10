// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {MortiseQuantumCheckV2} from "../src/MortiseQuantumCheckV2.sol";
import {MortiseAgentLease} from "../src/MortiseAgentLease.sol";
import {
    MortiseCallAdapter,
    MortiseCallAdapterFactory,
    CallSpec,
    Check,
    Step
} from "../src/adapters/MortiseCallAdapter.sol";

interface ITestProtocol {
    function owner() external view returns (address);
    function pendingOwner() external view returns (address);
    function reports() external view returns (uint256);
    function lastReport() external view returns (uint256);
    function report(uint256 value) external;
    function setFee(uint256 feeBps) external;
}

/// @notice A protocol contract whose admin rights a Mortise vault holds on mainnet, read at the block of its keeper's
/// first call. MortiseTestProtocol (Ownable2Step, source verified on Sourcify) was handed to a vault born on Lock v2
/// with HSS and SLH-DSA, and its keeper function report(uint256) given to a bot through an agent lease and a call
/// adapter, all from the Mortise app. Everything here is live state; the bot is the lease's real operator.
contract MortiseCallAdapterLiveTest is Test {
    uint256 internal constant LIVE_BLOCK = 134754112; // the bot's report(42000), tx 0xe294b552...0d15
    address internal constant PROTOCOL = 0xCd63640Db7B89424D38b1E9dEb265Ef28CF6775F;
    address internal constant VAULT = 0x98bADE46917c5e71d1Ff01F7566c07aF80D84B8c;
    address internal constant BOT = 0x0db681df063cDb67dA3dc0FEeCC37cc48de44D88;
    MortiseGate internal constant GATE = MortiseGate(0x5713DF62cFa2dACe935fc207543817dd6348b567);
    MortiseCallAdapterFactory internal constant FACTORY =
        MortiseCallAdapterFactory(0x10cB6863B1D882076eA14D936500e9308074F5f5);
    MortiseCallAdapter internal constant ADAPTER = MortiseCallAdapter(0x5bfDC2BB49E14FFf98cEA034ED99629AC90ED8eB);
    MortiseAgentLease internal constant LEASE = MortiseAgentLease(0x127443312F3B9E4936a66Fc3A84930894967Fe5A);
    MortiseQuantumCheckV2 internal constant LOCK_V2_CHECK =
        MortiseQuantumCheckV2(0x6bB2d82480dE43d9F84BD4a90a9bd7343e6f1Ae0);

    ITestProtocol internal protocol = ITestProtocol(PROTOCOL);

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("robinhood"), LIVE_BLOCK);
    }

    function test_Live_TheVaultHoldsTheProtocol() public view {
        assertEq(protocol.owner(), VAULT, "owner is the vault");
        assertEq(protocol.pendingOwner(), address(0), "nothing pending");
        assertTrue(LOCK_V2_CHECK.isLocked(VAULT), "vault on Lock v2");
    }

    function test_Live_TheKeeperIsSetUpAsListed() public view {
        assertTrue(FACTORY.isAdapter(address(ADAPTER)), "adapter from the factory");
        assertEq(ADAPTER.GATE(), address(GATE));
        assertEq(ADAPTER.watchedTokens().length, 0, "no tokens watched");
        assertEq(ADAPTER.specCount(), 1, "one listed function");
        CallSpec memory s = ADAPTER.spec(0);
        assertEq(s.target, PROTOCOL);
        assertEq(s.selector, ITestProtocol.report.selector);
        assertEq(s.words, 1);
        assertEq(s.maxValue, 0, "no ETH");
        assertEq(s.minInterval, 0, "no wait between reports");
        assertEq(s.args.length, 1);
        assertEq(s.args[0].index, 0);
        assertEq(uint8(s.args[0].check), uint8(Check.AtMost));
        assertEq(uint256(s.args[0].value), 100_000, "report at most 100000");

        assertEq(LEASE.GATE(), address(GATE));
        assertEq(LEASE.VAULT(), VAULT);
        assertEq(LEASE.OPERATOR(), BOT);
        assertTrue(LEASE.isLive(), "lease live");
        assertTrue(GATE.isAgent(VAULT, address(LEASE)), "the lease, not the bot, is the agent");
        assertFalse(GATE.isAgent(VAULT, BOT), "the bot itself is no agent");
        assertTrue(GATE.canUse(VAULT, address(LEASE), address(ADAPTER)));
        assertTrue(GATE.isMarket(VAULT, address(ADAPTER), ADAPTER.marketOf(0)), "report turned on for the vault");
    }

    function test_Live_TheBotsFirstReportLanded() public view {
        assertEq(protocol.reports(), 1);
        assertEq(protocol.lastReport(), 42_000);
    }

    function test_Live_TheBotIsHeldToItsList() public {
        // Inside the limit, again.
        vm.prank(BOT);
        LEASE.execute(_report(0, 100_000));
        assertEq(protocol.reports(), 2);
        assertEq(protocol.lastReport(), 100_000);

        _botReverts(_report(0, 100_001), abi.encodeWithSelector(MortiseCallAdapter.ArgNotAllowed.selector, 0, 0));
        _botReverts(_report(1, 10), abi.encodeWithSelector(MortiseCallAdapter.UnknownSpec.selector, 1));

        // The bot's own key has no rights on the protocol or the Gate.
        bytes memory notOwner = abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", BOT);
        vm.prank(BOT);
        vm.expectRevert(notOwner);
        protocol.setFee(10);
        vm.prank(BOT);
        vm.expectRevert(notOwner);
        protocol.report(1);
        vm.prank(BOT);
        vm.expectRevert(abi.encodeWithSelector(MortiseGate.NotAgent.selector, BOT));
        GATE.execute(VAULT, _report(0, 1));

        // No one else can use the lease, and the bot stops when the owner stops renewing it.
        vm.prank(address(0xBEEF));
        vm.expectRevert(abi.encodeWithSelector(MortiseAgentLease.NotOperator.selector, address(0xBEEF)));
        LEASE.execute(_report(0, 1));
        uint64 until = LEASE.leaseUntil();
        vm.warp(until);
        _botReverts(_report(0, 1), abi.encodeWithSelector(MortiseAgentLease.LeaseExpired.selector, until));
        assertEq(protocol.owner(), VAULT, "still the vault's");
    }

    function _report(uint256 index, uint256 value) internal pure returns (Action[] memory actions) {
        Step[] memory steps = new Step[](1);
        steps[0] = Step(index, 0, abi.encode(value));
        actions = new Action[](1);
        actions[0] = Action(address(ADAPTER), abi.encode(steps));
    }

    function _botReverts(Action[] memory actions, bytes memory reason) internal {
        vm.prank(BOT);
        vm.expectRevert(reason);
        LEASE.execute(actions);
    }
}
