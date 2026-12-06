// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MortiseRestoreCounter} from "../src/MortiseRestoreCounter.sol";

/// @notice Symbolic proofs with Halmos for MortiseRestoreCounter. Each holds for every anchor, value and sender, from a
/// counter with no restore numbered and from one with a restore already numbered by any value.
contract MortiseHalmosRestoreCounterTest is Test {
    MortiseRestoreCounter internal counter;

    function setUp() public {
        counter = new MortiseRestoreCounter();
    }

    /// @notice A restore is numbered exactly when the value steps to the tip: then the count rises by one, the value
    /// becomes the tip and the new count is returned. Any other value is refused with BadValue and changes nothing.
    function check_numbersOnlyTheNextValue(bytes32 anchor, bytes32 first, bytes32 value, address sender, bool primed)
        public
    {
        if (primed) {
            // A counter that already numbered one restore, revealed by any value.
            anchor = counter.stepHash(first);
            counter.numberRestore(anchor, first);
        }
        (uint64 count, bytes32 tip) = counter.counterOf(anchor);
        assert(primed ? count == 1 && tip == first : count == 0 && tip == anchor);
        bool next = counter.stepHash(value) == tip;
        vm.prank(sender);
        try counter.numberRestore(anchor, value) returns (uint64 numbered) {
            assert(next);
            assert(numbered == count + 1);
            (uint64 nowCount, bytes32 nowTip) = counter.counterOf(anchor);
            assert(nowCount == count + 1 && nowTip == value);
        } catch (bytes memory reason) {
            assert(!next);
            assert(
                keccak256(reason)
                    == keccak256(abi.encodeWithSelector(MortiseRestoreCounter.BadValue.selector, anchor, count))
            );
            (uint64 nowCount, bytes32 nowTip) = counter.counterOf(anchor);
            assert(nowCount == count && nowTip == tip);
        }
    }

    /// @notice Numbering a restore of one anchor never changes another anchor's counter, whether or not that one has
    /// numbered a restore.
    function check_otherAnchorsUntouched(bytes32 anchor, bytes32 other, bytes32 first, bytes32 value, bool primed)
        public
    {
        if (primed) {
            other = counter.stepHash(first);
            counter.numberRestore(other, first);
        }
        vm.assume(anchor != other);
        (uint64 count, bytes32 tip) = counter.counterOf(other);
        try counter.numberRestore(anchor, value) {} catch {}
        (uint64 nowCount, bytes32 nowTip) = counter.counterOf(other);
        assert(nowCount == count && nowTip == tip);
    }
}
