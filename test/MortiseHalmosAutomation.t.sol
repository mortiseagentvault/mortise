// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Action} from "../src/interfaces/IMortise.sol";
import {MortiseGate} from "../src/MortiseGate.sol";
import {TransferAdapter} from "../src/adapters/TransferAdapter.sol";
import {AcrossAdapter} from "../src/adapters/AcrossAdapter.sol";
import {AutomationModule} from "../src/modules/AutomationModule.sol";
import {Feed} from "../src/modules/ChainlinkPrice.sol";

/// @notice Symbolic proofs with Halmos for the automation modules and adapters: who may run a task and when, how
/// a run counts down, groups, amounts taken from the balance and the limit, tasks sharing them, and the listing
/// rules of the transfer and bridge adapters. No fork: price conditions, the bridge's minimum output and the
/// real venues are covered by the fork tests.
/// @custom:halmos --loop 4
contract MortiseHalmosAutomationTest is Test {
    address internal constant VAULT = address(0xBEEF);
    address internal constant TOKEN = address(0x70CE);
    address internal constant ADAPTER = address(0xADA);

    MortiseGate internal gate;
    AutomationModule internal automation;
    TransferAdapter internal transfer;
    AcrossAdapter internal across;

    function setUp() public {
        gate = new MortiseGate();
        automation = new AutomationModule(address(gate));
        transfer = new TransferAdapter(address(gate));
        across = new AcrossAdapter(address(gate));
        vm.prank(VAULT);
        gate.onInstall("");
    }

    // K21: only the keeper, never before nextAt, and each run counts down.

    function check_OnlyTheKeeperRunsWhenDue(
        address keeper,
        address caller,
        uint64 nextAt,
        uint64 interval,
        uint32 runs,
        uint64 now_
    ) public {
        vm.assume(keeper != address(0) && runs != 0 && (interval != 0 || runs == 1));
        vm.assume(interval <= automation.MAX_INTERVAL() && now_ < type(uint64).max / 2);
        vm.warp(now_);
        bytes memory state = abi.encode(_one(keeper, nextAt, interval, runs, 0));
        try automation.propose(VAULT, caller, state) returns (Action[] memory actions, bytes memory next) {
            assertEq(caller, keeper, "only the keeper");
            assertGe(uint256(now_), uint256(nextAt), "never early");
            assertEq(actions.length, 1, "its one action");
            AutomationModule.Task[] memory after_ = abi.decode(next, (AutomationModule.Task[]));
            uint32 expected = interval == 0 ? 0 : runs - 1;
            assertEq(after_[0].runsLeft, expected, "one run used");
            if (interval != 0) assertGt(uint256(after_[0].nextAt), uint256(now_), "next run later");
        } catch {
            assertTrue(caller != keeper || now_ < nextAt, "refused only when not the keeper or not due");
        }
    }

    function check_GroupRunsOnlyOne(address keeper, uint32 group, uint64 now_) public {
        vm.assume(keeper != address(0) && group != 0);
        vm.warp(now_);
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](2);
        tasks[0] = _one(keeper, 0, 0, 1, group)[0];
        tasks[1] = _one(keeper, 0, 0, 1, group)[0];
        (Action[] memory actions, bytes memory next) = automation.propose(VAULT, keeper, abi.encode(tasks));
        assertEq(actions.length, 1, "one task of the group ran");
        AutomationModule.Task[] memory after_ = abi.decode(next, (AutomationModule.Task[]));
        assertEq(after_[0].runsLeft, 0, "the one that ran is used");
        assertEq(after_[1].runsLeft, 0, "the other is finished");
    }

    function check_AmountFromBalance(uint96 balance, uint96 keep, uint16 bps, uint96 minAmount, uint96 capLimit)
        public
    {
        vm.assume(bps != 0 && bps <= 10_000);
        vm.deal(VAULT, balance);
        _cap(capLimit);
        AutomationModule.Task[] memory tasks = _one(address(this), 0, 0, 1, 0);
        tasks[0].steps[0] = _ethStep(abi.encode(TOKEN, uint256(0), uint256(7)), keep, bps, minAmount);
        uint256 expected = balance > keep ? (uint256(balance) - keep) * bps / 10_000 : 0;
        if (expected > capLimit) expected = capLimit;
        try automation.propose(VAULT, address(this), abi.encode(tasks)) returns (
            Action[] memory actions, bytes memory
        ) {
            (address token, uint256 amount, uint256 other) = abi.decode(actions[0].data, (address, uint256, uint256));
            assertEq(amount, expected, "balance above the reserve, times bps, within the cap");
            assertGe(amount, uint256(minAmount), "never below the minimum");
            assertTrue(amount != 0, "never zero");
            assertEq(token, TOKEN, "other words untouched");
            assertEq(other, 7, "other words untouched");
        } catch {
            assertTrue(expected == 0 || expected < minAmount, "waits only below the minimum");
        }
    }

    /// @dev Two tasks of one trigger never plan more than the balance or the cap between them. The shares are fixed
    /// (60% then 50%) so the solver finishes; the balance and the cap are free.
    function check_TasksShareTheBudget(uint96 balance, uint96 capLimit) public {
        (uint16 bps1, uint16 bps2) = (6000, 5000);
        vm.deal(VAULT, balance);
        _cap(capLimit);
        AutomationModule.Task[] memory tasks = new AutomationModule.Task[](2);
        tasks[0] = _one(address(this), 0, 0, 1, 0)[0];
        tasks[0].steps[0] = _ethStep(abi.encode(uint256(0)), 0, bps1, 0);
        tasks[1] = _one(address(this), 0, 0, 1, 0)[0];
        tasks[1].steps[0] = _ethStep(abi.encode(uint256(0)), 0, bps2, 0);
        try automation.propose(VAULT, address(this), abi.encode(tasks)) returns (
            Action[] memory actions, bytes memory
        ) {
            uint256 first = abi.decode(actions[0].data, (uint256));
            uint256 second = actions.length > 1 ? abi.decode(actions[1].data, (uint256)) : 0;
            assertLe(first + second, uint256(balance), "within the balance");
            assertLe(first + second, uint256(capLimit), "within the cap");
        } catch {}
    }

    // K23 and K25: only listed recipients and routes.

    function check_TransferOnlyToListed(address token, address to, address listedTo, uint256 amount) public {
        vm.assume(token != address(0) && to != address(0) && listedTo != address(0) && amount != 0);
        bytes32 market = transfer.marketOf(token, listedTo);
        vm.prank(VAULT);
        gate.setMarket(address(transfer), market, true);
        try transfer.plan(VAULT, abi.encode(token, to, amount)) {
            assertEq(to, listedTo, "listed recipient only");
        } catch {
            assertTrue(to != listedTo, "a listed recipient is never refused");
        }
    }

    /// @dev The amounts are fixed so the solver only reasons about the route.
    function check_BridgeOnlyOnListedRoute(bytes32 recipient, uint256 minRate, bytes32 listedTo, uint256 listedRate)
        public
    {
        vm.assume(listedTo != bytes32(0) && listedRate != 0);
        _list(listedTo, listedRate);
        try across.plan(VAULT, abi.encode(_bridge(recipient, minRate, 1e6, type(uint128).max))) {
            assertEq(recipient, listedTo, "listed recipient only");
            assertEq(minRate, listedRate, "listed rate only");
        } catch {}
    }

    function _list(bytes32 to, uint256 rate) internal {
        bytes32 route = across.routeOf(1, to, TOKEN, bytes32(uint256(1)), rate);
        vm.prank(VAULT);
        gate.setMarket(address(across), route, true);
    }

    function _bridge(bytes32 to, uint256 rate, uint256 inputAmount, uint256 outputAmount)
        internal
        pure
        returns (AcrossAdapter.Bridge memory)
    {
        return AcrossAdapter.Bridge(1, to, TOKEN, bytes32(uint256(1)), rate, inputAmount, outputAmount, 0, 0);
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev The module may spend `limit` ETH a day.
    function _cap(uint96 limit) internal {
        vm.prank(VAULT);
        gate.setCap(address(automation), address(0), limit, 1 days);
    }

    /// @dev A step paying `bps` of the ETH above `keep`, written into word 1 of `data`, or word 0 for one word.
    function _ethStep(bytes memory data, uint96 keep, uint16 bps, uint96 minAmount)
        internal
        pure
        returns (AutomationModule.Step memory)
    {
        return AutomationModule.Step({
            action: Action(ADAPTER, data),
            token: address(0),
            keep: keep,
            bps: bps,
            word: data.length > 32 ? 1 : 0,
            amount: minAmount
        });
    }

    /// @dev One task with one fixed action.
    function _one(address keeper, uint64 nextAt, uint64 interval, uint32 runs, uint32 group)
        internal
        pure
        returns (AutomationModule.Task[] memory tasks)
    {
        tasks = new AutomationModule.Task[](1);
        tasks[0].keeper = keeper;
        tasks[0].nextAt = nextAt;
        tasks[0].interval = interval;
        tasks[0].runsLeft = runs;
        tasks[0].group = group;
        tasks[0].condition.feed = Feed(address(0), 0, address(0));
        tasks[0].steps = new AutomationModule.Step[](1);
        tasks[0].steps[0].action = Action(ADAPTER, abi.encode(uint256(1)));
    }
}
