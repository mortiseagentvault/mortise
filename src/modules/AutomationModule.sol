// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {Action, IMortiseModule} from "../interfaces/IMortise.sol";
import {ChainlinkPrice, Feed} from "./ChainlinkPrice.sol";
import {Budget, ModuleBudget} from "./ModuleBudget.sol";

/// @title AutomationModule
/// @notice Runs the vault's tasks when they are due: on a schedule, once a Chainlink price crosses a level, or
/// both. One engine covers scheduled actions, recurring transfers, price triggers, take-profit and stop-loss,
/// and auto-compounding. Each task's keeper triggers it through the Gate, which runs its actions with the module
/// as the actor, so the module's adapter access, markets and caps and the vault's price floors apply to every run.
/// @dev Holds no storage: the vault's tasks live in the Gate, set by the root with setModule as
/// abi.encode(Task[]). A step either sends its action as written or, with `bps` set, writes an amount taken from
/// the vault's balance into one 32-byte word of the action data, which must hold zero as a placeholder. Tasks in
/// the same nonzero group exclude each other: once one runs, the others are finished (take-profit and stop-loss).
/// A trigger runs every due task of its caller; a task whose condition or amount is not met waits.
///
/// Amounts are read when the module proposes the run, before any step runs: a step does not see tokens an earlier
/// step of the same trigger received, only that earlier steps spend from the balance. Each amount is cut to the
/// module's cap left in the Gate for the step's token, so the step's token must be the token the step spends; a
/// stop-loss larger than the cap sells what the cap allows and counts as run. To deposit fees right after
/// collecting them, use a second task: it waits for a trigger that sees the collected fees.
///
/// Trust and failure: the keeper chooses when a due task runs, so it is trusted with timing; the price of a swap
/// is bounded by the vault's floors in the Gate, as for the DCA module. A trigger runs all of its caller's due
/// tasks at once, and the Gate reverts the whole trigger when one action fails, so a task with a broken action
/// (for example an Across bridge whose quote has expired) blocks its keeper's other tasks until the root changes
/// it. Give a task its own keeper when nothing else may hold it up, such as a stop-loss.
///
/// setModule replaces every task. An update that waits under the timelock carries the tasks as they were when it
/// was scheduled, so a task that ran during the delay, such as one side of a take-profit and stop-loss pair, comes
/// back when the update applies: cancel and reschedule such an update after a run, or disable the module, which
/// takes effect at once, while the update waits.
contract AutomationModule is IMortiseModule {
    uint256 public constant MAX_TASKS = 8;
    uint256 public constant MAX_STEPS = 4;
    /// @notice Longest interval between runs, so the next run time always fits.
    uint64 public constant MAX_INTERVAL = 366 days;
    uint256 private constant BPS = 10_000;

    /// @notice The Gate whose caps limit the amounts.
    address public immutable GATE;

    /// @notice One action, spending `token` (address(0) is ETH). With bps 0 the action runs as written and
    /// `amount` is what it spends of `token`, 0 if none. Otherwise its amount is (balance - `keep`) * bps / 10_000,
    /// cut to the module's cap left and written into word `word` of action.data, and `amount` is the least worth
    /// running. Balances and caps count what earlier steps of the trigger spend; a step that does not fit, or
    /// whose amount is below its least, makes its task wait. Only `token` is counted: a step that also spends a
    /// second token, such as a Uniswap v3 mint, needs room for it under that token's cap.
    struct Step {
        Action action;
        address token;
        uint256 keep;
        uint16 bps;
        uint16 word;
        uint256 amount;
    }

    /// @notice Run only while the feed's price is at or above (`above`) or at or below `price` (18 decimals).
    /// feed.feed address(0) means no condition.
    struct Condition {
        Feed feed;
        bool above;
        uint256 price;
    }

    /// @notice First due at `nextAt`; then every `interval` seconds, `runsLeft` more times. interval 0 runs once.
    struct Task {
        address keeper;
        uint64 nextAt;
        uint64 interval;
        uint32 runsLeft;
        uint32 group;
        Condition condition;
        Step[] steps;
    }

    error NothingToRun();
    error ZeroAddress();
    error InvalidTasks();
    error BadTemplate(uint256 task, uint256 step);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function propose(address vault, address caller, bytes calldata state)
        external
        view
        returns (Action[] memory actions, bytes memory nextState)
    {
        Task[] memory tasks = abi.decode(state, (Task[]));
        _validate(tasks);
        actions = new Action[](MAX_TASKS * MAX_STEPS);
        Budget memory budget = ModuleBudget.create(GATE, vault, MAX_TASKS * MAX_STEPS);
        uint256 n = 0;
        for (uint256 i; i < tasks.length; ++i) {
            Task memory t = tasks[i];
            if (t.keeper != caller || !_due(t)) continue;
            (bool ready, Action[] memory taskActions) = _resolve(budget, t, i);
            if (!ready) continue;
            for (uint256 j; j < taskActions.length; ++j) {
                actions[n++] = taskActions[j];
            }
            _advance(t);
            if (t.group != 0) {
                for (uint256 k; k < tasks.length; ++k) {
                    if (k != i && tasks[k].group == t.group) tasks[k].runsLeft = 0;
                }
            }
        }
        if (n == 0) revert NothingToRun();
        // Drop the unused tail: only the n actions built above run.
        assembly ("memory-safe") {
            mstore(actions, n)
        }
        nextState = abi.encode(tasks);
    }

    /// @notice The state to pass to setModule, checked.
    function encodeTasks(Task[] calldata tasks) external pure returns (bytes memory) {
        Task[] memory copy = tasks;
        _validate(copy);
        return abi.encode(copy);
    }

    function _validate(Task[] memory tasks) private pure {
        if (tasks.length == 0 || tasks.length > MAX_TASKS) revert InvalidTasks();
        for (uint256 i; i < tasks.length; ++i) {
            Task memory t = tasks[i];
            if (t.keeper == address(0) || t.steps.length == 0 || t.steps.length > MAX_STEPS) revert InvalidTasks();
            if ((t.interval == 0 && t.runsLeft > 1) || t.interval > MAX_INTERVAL) revert InvalidTasks();
            if (t.condition.feed.feed != address(0) && t.condition.feed.maxAge == 0) revert InvalidTasks();
            for (uint256 j; j < t.steps.length; ++j) {
                Step memory s = t.steps[j];
                if (s.bps > BPS) revert InvalidTasks();
                if (s.bps != 0 && !_isPlaceholder(s.action.data, s.word)) revert BadTemplate(i, j);
            }
        }
    }

    function _due(Task memory t) private view returns (bool) {
        // Tasks run minutes to days apart; seconds of drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (t.runsLeft == 0 || block.timestamp < t.nextAt) return false;
        Condition memory c = t.condition;
        if (c.feed.feed == address(0)) return true;
        uint256 price = ChainlinkPrice.read(c.feed);
        if (price == 0) return false;
        return c.above ? price >= c.price : price <= c.price;
    }

    /// @dev The task's actions with their amounts filled in, or ready false when a step does not fit the budget or
    /// is below its least amount. What the task spends is added to the budget only when it runs.
    function _resolve(Budget memory budget, Task memory t, uint256 index)
        private
        view
        returns (bool ready, Action[] memory out)
    {
        out = new Action[](t.steps.length);
        uint256[] memory amounts = new uint256[](t.steps.length);
        for (uint256 j; j < t.steps.length; ++j) {
            Step memory s = t.steps[j];
            (uint256 amount, bool fits) = _amount(budget, t.steps, amounts, j);
            if (!fits) return (ready, out);
            amounts[j] = amount;
            if (s.bps == 0) {
                out[j] = s.action;
                continue;
            }
            bytes memory data = bytes.concat(s.action.data);
            if (!_isPlaceholder(data, s.word)) revert BadTemplate(index, j);
            uint256 offset = 32 * (uint256(s.word) + 1);
            assembly ("memory-safe") {
                mstore(add(data, offset), amount)
            }
            out[j] = Action(s.action.adapter, data);
        }
        ready = true;
        for (uint256 j; j < t.steps.length; ++j) {
            if (amounts[j] != 0) ModuleBudget.use(budget, t.steps[j].token, amounts[j]);
        }
    }

    /// @dev What step j spends of its token, after what the trigger and the task's earlier steps plan to spend
    /// of it: the declared amount of a fixed step, which fits only within the balance and the cap left, or
    /// (balance - keep) * bps / 10_000 cut to the cap left, which fits when it is not zero and not below its least.
    function _amount(Budget memory budget, Step[] memory steps, uint256[] memory amounts, uint256 j)
        private
        view
        returns (uint256 amount, bool fits)
    {
        Step memory s = steps[j];
        fits = s.bps == 0 && s.amount == 0;
        if (fits) return (amount, fits);
        uint256 pending = 0;
        for (uint256 k; k < j; ++k) {
            if (steps[k].token == s.token) pending += amounts[k];
        }
        (uint256 balance, uint256 capLeft) = ModuleBudget.available(budget, s.token, pending);
        if (s.bps == 0) return (s.amount, s.amount <= balance && s.amount <= capLeft);
        amount = balance > s.keep ? (balance - s.keep) * s.bps / BPS : 0;
        if (amount > capLeft) amount = capLeft;
        fits = amount != 0 && amount >= s.amount;
    }

    /// @dev A late trigger does not let missed runs pile up: the next run is one interval from now at the earliest.
    function _advance(Task memory t) private view {
        t.runsLeft -= 1;
        if (t.interval == 0) {
            t.runsLeft = 0;
            return;
        }
        uint256 next = uint256(t.nextAt) + t.interval;
        // forge-lint: disable-next-line(block-timestamp)
        if (next <= block.timestamp) next = block.timestamp + t.interval;
        t.nextAt = SafeCastLib.toUint64(next);
    }

    /// @dev True when word `word` of `data` exists and holds zero.
    function _isPlaceholder(bytes memory data, uint16 word) private pure returns (bool zero) {
        uint256 offset = 32 * (uint256(word) + 1);
        if (data.length < offset) return false;
        assembly ("memory-safe") {
            zero := iszero(mload(add(data, offset)))
        }
    }
}
