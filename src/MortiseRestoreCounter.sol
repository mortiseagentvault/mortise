// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title MortiseRestoreCounter
/// @notice Numbers the restores of a quantum backup phrase with a hash chain, so the numbering depends on no signature
/// scheme. The phrase gives a chain of values, each the stepHash of the one before; its last value is the anchor. Each
/// restore reveals the next value down the chain and raises the anchor's count by one. Only the phrase's holder knows
/// the values not yet revealed, and anyone may submit one, so any funded account can number a restore.
/// @dev A value is accepted when stepHash(value) = keccak256(abi.encode(STEP_TAG, block.chainid, this, value)) equals
/// the tip: the anchor itself before the first restore, the last value revealed after it. Revealed values are public,
/// and a value is accepted once, so a copied value only numbers the restore it was revealed for. Counts never go down.
contract MortiseRestoreCounter {
    bytes32 public constant STEP_TAG = keccak256("mortise/restore/step/v1");

    struct Counter {
        bytes32 tip;
        uint64 count;
    }

    mapping(bytes32 anchor => Counter) private _counters;

    event Numbered(bytes32 indexed anchor, uint64 count, bytes32 value);

    error BadValue(bytes32 anchor, uint64 count);

    /// @notice Numbers one restore of the phrase whose chain ends at `anchor`: `value` must be the next value down the
    /// chain. Returns the anchor's new count.
    function numberRestore(bytes32 anchor, bytes32 value) external returns (uint64 count) {
        Counter storage c = _counters[anchor];
        count = c.count;
        if (stepHash(value) != (count == 0 ? anchor : c.tip)) revert BadValue(anchor, count);
        count += 1;
        c.tip = value;
        c.count = count;
        emit Numbered(anchor, count, value);
    }

    /// @notice How many restores of `anchor` were numbered, and the last value revealed (the anchor before any).
    function counterOf(bytes32 anchor) external view returns (uint64 count, bytes32 tip) {
        Counter storage c = _counters[anchor];
        count = c.count;
        tip = count == 0 ? anchor : c.tip;
    }

    /// @notice The value a chain value steps to: the tip `value` must lead to when revealed.
    function stepHash(bytes32 value) public view returns (bytes32) {
        return keccak256(abi.encode(STEP_TAG, block.chainid, address(this), value));
    }
}
