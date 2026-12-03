// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {Action, IMortiseModule} from "../interfaces/IMortise.sol";
import {Budget, ModuleBudget} from "./ModuleBudget.sol";

/// @title CompoundModule
/// @notice Puts the fees of the vault's liquidity positions back into them on a schedule. A position earns in two
/// tokens and its deposit takes both amounts at once, which a single AutomationModule step cannot fill, so each
/// round runs in two triggers: the first collects the fees and notes the vault's balances, the second deposits
/// what the balances rose by since then. The keeper sends the second trigger right after the first.
/// @dev Holds no storage: the positions live in the Gate, set by the root with setModule as abi.encode(Position[]).
/// The deposit action is a template whose words `word0` and `word1` hold zero; the module writes the two amounts
/// there. The Gate runs both actions with the module as the actor, so its adapter access, the pool listing, its
/// caps on both tokens and the vault's price floors apply. Amounts are cut to the module's cap left.
///
/// The rise is measured on the vault's whole balance, so tokens that reach the vault between the two triggers
/// count as fees and are deposited too: the keeper, trusted with timing, can wait for such an inflow and put it
/// into the position. Set the module's caps on both tokens to what one round of fees can be. The deposit is
/// allowed for DEPOSIT_WINDOW after the collect and needs both amounts at or above their least, which must not be
/// zero: a concentrated position in range takes no single-token or dust deposit. Set each least to an amount that
/// adds liquidity; a deposit that still fails reverts its keeper's trigger until the window passes, so give a
/// position its own keeper when nothing else may wait. Later, or below the least amounts, the round ends without
/// a deposit and the fees stay in the vault. Positions that collect the same token in the same trigger share its
/// rise, earlier positions first.
contract CompoundModule is IMortiseModule {
    uint256 public constant MAX_POSITIONS = 8;
    uint64 public constant MAX_INTERVAL = 366 days;
    /// @notice How long after a collect its deposit may run.
    uint64 public constant DEPOSIT_WINDOW = 1 hours;

    /// @notice One position, collected every `interval` seconds from `nextAt`. collectedAt, base0 and base1 are
    /// written by the module: zero outside a round, else the collect time and the balances it noted.
    struct Position {
        address keeper;
        uint64 nextAt;
        uint64 interval;
        uint64 collectedAt;
        Action collect;
        Action deposit;
        address token0;
        address token1;
        uint16 word0;
        uint16 word1;
        uint256 min0;
        uint256 min1;
        uint256 base0;
        uint256 base1;
    }

    address public immutable GATE;

    error ZeroAddress();
    error NothingToRun();
    error InvalidPositions();
    error BadTemplate(uint256 position);

    constructor(address gate) {
        if (gate == address(0)) revert ZeroAddress();
        GATE = gate;
    }

    function propose(address vault, address caller, bytes calldata state)
        external
        view
        returns (Action[] memory actions, bytes memory nextState)
    {
        Position[] memory ps = abi.decode(state, (Position[]));
        _validate(ps);
        actions = new Action[](ps.length);
        Budget memory budget = ModuleBudget.create(GATE, vault, 2 * MAX_POSITIONS);
        uint256 n = 0;
        bool changed = false;
        for (uint256 i; i < ps.length; ++i) {
            Position memory p = ps[i];
            if (p.keeper != caller) continue;
            if (p.collectedAt == 0) {
                // Rounds run hours to days apart; seconds of drift do not matter.
                // forge-lint: disable-next-line(block-timestamp)
                if (block.timestamp < p.nextAt) continue;
                p.base0 = _balance(budget, vault, p.token0);
                p.base1 = _balance(budget, vault, p.token1);
                p.collectedAt = SafeCastLib.toUint64(block.timestamp);
                _advance(p);
                actions[n++] = p.collect;
            } else {
                // forge-lint: disable-next-line(block-timestamp)
                if (block.timestamp <= uint256(p.collectedAt) + DEPOSIT_WINDOW) {
                    (bool ready, Action memory deposit) = _deposit(budget, p, i);
                    if (ready) actions[n++] = deposit;
                }
                (p.collectedAt, p.base0, p.base1) = (0, 0, 0);
            }
            changed = true;
        }
        if (!changed) revert NothingToRun();
        // Drop the unused tail: only the n actions built above run.
        assembly ("memory-safe") {
            mstore(actions, n)
        }
        nextState = abi.encode(ps);
    }

    /// @notice The state to pass to setModule, checked.
    function encodePositions(Position[] calldata positions) external pure returns (bytes memory) {
        Position[] memory copy = positions;
        _validate(copy);
        for (uint256 i; i < copy.length; ++i) {
            if (copy[i].collectedAt != 0 || copy[i].base0 != 0 || copy[i].base1 != 0) revert InvalidPositions();
        }
        return abi.encode(copy);
    }

    function _validate(Position[] memory ps) private pure {
        if (ps.length == 0 || ps.length > MAX_POSITIONS) revert InvalidPositions();
        for (uint256 i; i < ps.length; ++i) {
            Position memory p = ps[i];
            if (p.keeper == address(0) || p.interval == 0 || p.interval > MAX_INTERVAL) revert InvalidPositions();
            if (p.collect.adapter == address(0) || p.deposit.adapter == address(0)) revert InvalidPositions();
            if (p.token0 == address(0) || p.token1 == address(0) || p.token0 == p.token1) revert InvalidPositions();
            if (p.min0 == 0 || p.min1 == 0) revert InvalidPositions();
            if (p.word0 == p.word1) revert BadTemplate(i);
            if (!_isPlaceholder(p.deposit.data, p.word0) || !_isPlaceholder(p.deposit.data, p.word1)) {
                revert BadTemplate(i);
            }
        }
    }

    /// @dev The deposit with both amounts filled in: the rise of each balance since the collect, after what the
    /// trigger already plans to spend, cut to the cap left. Ready when both reach their least, which is not zero.
    function _deposit(Budget memory budget, Position memory p, uint256 index)
        private
        view
        returns (bool ready, Action memory out)
    {
        uint256 a0 = _rise(budget, p.token0, p.base0);
        uint256 a1 = _rise(budget, p.token1, p.base1);
        if (a0 < p.min0 || a1 < p.min1) return (ready, out);
        bytes memory data = bytes.concat(p.deposit.data);
        if (!_isPlaceholder(data, p.word0) || !_isPlaceholder(data, p.word1)) revert BadTemplate(index);
        uint256 o0 = 32 * (uint256(p.word0) + 1);
        uint256 o1 = 32 * (uint256(p.word1) + 1);
        assembly ("memory-safe") {
            mstore(add(data, o0), a0)
            mstore(add(data, o1), a1)
        }
        ModuleBudget.use(budget, p.token0, a0);
        ModuleBudget.use(budget, p.token1, a1);
        ready = true;
        out = Action(p.deposit.adapter, data);
    }

    function _rise(Budget memory budget, address token, uint256 base) private view returns (uint256 amount) {
        (uint256 balance, uint256 capLeft) = ModuleBudget.available(budget, token, 0);
        amount = balance > base ? balance - base : 0;
        if (amount > capLeft) amount = capLeft;
    }

    /// @dev The vault's balance of `token` less what the trigger already plans to spend of it.
    function _balance(Budget memory budget, address vault, address token) private view returns (uint256) {
        uint256 balance = SafeTransferLib.balanceOf(token, vault);
        uint256 spent = ModuleBudget.spentOf(budget, token);
        return balance > spent ? balance - spent : 0;
    }

    /// @dev A late trigger does not let missed rounds pile up: the next one is one interval from now at the earliest.
    function _advance(Position memory p) private view {
        uint256 next = uint256(p.nextAt) + p.interval;
        // forge-lint: disable-next-line(block-timestamp)
        if (next <= block.timestamp) next = block.timestamp + p.interval;
        p.nextAt = SafeCastLib.toUint64(next);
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
