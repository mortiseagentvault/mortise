// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {Action, IMortiseModule} from "../interfaces/IMortise.sol";

/// @title DcaModule
/// @notice Dollar-cost averaging: the same swap at a fixed interval, a set number of times. The plan's keeper
/// triggers it through the Gate once a run is due; the Gate then runs the swap with the module as the actor,
/// so the module's adapter access, the market, its caps and the vault's price floor apply to every run.
/// @dev Holds no storage. The vault's state for it lives in the Gate and is set by the root with setModule:
/// abi.encode(Plan). `action` is the swap, as an agent would send it. Only `keeper` may trigger a run, so no
/// one else can move the pool price and run the swap in the same transaction; the keeper is trusted with the
/// timing of each run, within the vault's floor and the module's caps. The first run is due at `nextAt`. One
/// plan per vault per module deployment.
contract DcaModule is IMortiseModule {
    struct Plan {
        Action action;
        address keeper;
        uint64 interval;
        uint64 nextAt;
        uint32 runsLeft;
    }

    error NotKeeper(address caller);
    error NotDue(uint64 nextAt);
    error Finished();
    error ZeroInterval();
    error ZeroKeeper();

    function propose(address, address caller, bytes calldata state)
        external
        view
        returns (Action[] memory actions, bytes memory nextState)
    {
        Plan memory p = abi.decode(state, (Plan));
        if (caller != p.keeper) revert NotKeeper(caller);
        if (p.runsLeft == 0) revert Finished();
        if (p.interval == 0) revert ZeroInterval();
        // Runs are hours or days apart; seconds of drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < p.nextAt) revert NotDue(p.nextAt);

        // A late trigger does not let missed runs pile up: the next run is one interval from now at the earliest.
        uint256 next = uint256(p.nextAt) + p.interval;
        // forge-lint: disable-next-line(block-timestamp)
        if (next <= block.timestamp) next = block.timestamp + p.interval;
        p.nextAt = SafeCastLib.toUint64(next);
        p.runsLeft -= 1;

        actions = new Action[](1);
        actions[0] = p.action;
        nextState = abi.encode(p);
    }

    /// @notice The state to pass to setModule for a new plan.
    function encodePlan(Action calldata action, address keeper, uint64 interval, uint64 firstAt, uint32 runs)
        external
        pure
        returns (bytes memory)
    {
        if (keeper == address(0)) revert ZeroKeeper();
        return abi.encode(Plan(action, keeper, interval, firstAt, runs));
    }
}
