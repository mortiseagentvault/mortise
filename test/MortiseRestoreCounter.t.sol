// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MortiseRestoreCounter} from "../src/MortiseRestoreCounter.sol";

/// @notice The restore counter numbering restores of real hash chains, built the way the SDK builds them: from a seed,
/// each value the stepHash of the one before, the last one the anchor.
contract MortiseRestoreCounterTest is Test {
    uint256 internal constant ROBINHOOD = 4663;
    uint256 internal constant LINKS = 8;

    MortiseRestoreCounter internal counter;

    event Numbered(bytes32 indexed anchor, uint64 count, bytes32 value);

    function setUp() public {
        vm.chainId(ROBINHOOD);
        counter = new MortiseRestoreCounter();
    }

    /// @dev chain[0] is the seed, chain[n] = stepHash(chain[n - 1]), chain[length] the anchor.
    function _chain(MortiseRestoreCounter c, bytes32 seed, uint256 length)
        internal
        view
        returns (bytes32[] memory chain)
    {
        chain = new bytes32[](length + 1);
        chain[0] = seed;
        for (uint256 i = 1; i <= length; i++) {
            chain[i] = c.stepHash(chain[i - 1]);
        }
    }

    function _bad(bytes32 anchor, uint64 count) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(MortiseRestoreCounter.BadValue.selector, anchor, count);
    }

    function test_StepHashIsTheDocumentedHash() public view {
        bytes32 value = keccak256("value");
        assertEq(
            counter.stepHash(value),
            keccak256(abi.encode(keccak256("mortise/restore/step/v1"), ROBINHOOD, address(counter), value))
        );
        assertEq(counter.STEP_TAG(), keccak256("mortise/restore/step/v1"));
    }

    function test_NumbersEachRestoreInOrderDownTheChain() public {
        bytes32[] memory chain = _chain(counter, keccak256("seed"), LINKS);
        bytes32 anchor = chain[LINKS];
        (uint64 count, bytes32 tip) = counter.counterOf(anchor);
        assertEq(count, 0);
        assertEq(tip, anchor);
        for (uint256 n = 1; n <= LINKS; n++) {
            bytes32 value = chain[LINKS - n];
            vm.expectEmit(address(counter));
            emit Numbered(anchor, uint64(n), value);
            // Anyone may submit a value: here a different account each time.
            vm.prank(address(uint160(0x1000 + n)));
            assertEq(counter.numberRestore(anchor, value), n);
            (count, tip) = counter.counterOf(anchor);
            assertEq(count, n);
            assertEq(tip, value);
        }
        // The seed was the last value: the chain is spent.
        vm.expectRevert(_bad(anchor, uint64(LINKS)));
        counter.numberRestore(anchor, keccak256("past the seed"));
    }

    function test_RefusesEveryValueButTheNext() public {
        bytes32[] memory chain = _chain(counter, keccak256("seed"), LINKS);
        bytes32 anchor = chain[LINKS];
        // Before the first restore: an unrelated value, a value two steps down, and the anchor itself.
        vm.expectRevert(_bad(anchor, 0));
        counter.numberRestore(anchor, keccak256("unrelated"));
        vm.expectRevert(_bad(anchor, 0));
        counter.numberRestore(anchor, chain[LINKS - 2]);
        vm.expectRevert(_bad(anchor, 0));
        counter.numberRestore(anchor, anchor);
        counter.numberRestore(anchor, chain[LINKS - 1]);
        // After it: the same value again (a copy, or a second device that revealed it too), the anchor, and a skip.
        vm.expectRevert(_bad(anchor, 1));
        counter.numberRestore(anchor, chain[LINKS - 1]);
        vm.expectRevert(_bad(anchor, 1));
        counter.numberRestore(anchor, anchor);
        vm.expectRevert(_bad(anchor, 1));
        counter.numberRestore(anchor, chain[LINKS - 3]);
        (uint64 count, bytes32 tip) = counter.counterOf(anchor);
        assertEq(count, 1);
        assertEq(tip, chain[LINKS - 1]);
        // The loser of a race reads the counter again and reveals the next value.
        assertEq(counter.numberRestore(anchor, chain[LINKS - 2]), 2);
    }

    function test_AnchorsAreIndependent() public {
        bytes32[] memory a = _chain(counter, keccak256("phrase a"), LINKS);
        bytes32[] memory b = _chain(counter, keccak256("phrase b"), LINKS);
        counter.numberRestore(a[LINKS], a[LINKS - 1]);
        counter.numberRestore(a[LINKS], a[LINKS - 2]);
        (uint64 count, bytes32 tip) = counter.counterOf(b[LINKS]);
        assertEq(count, 0);
        assertEq(tip, b[LINKS]);
        // A value of one chain never numbers a restore of another.
        vm.expectRevert(_bad(b[LINKS], 0));
        counter.numberRestore(b[LINKS], a[LINKS - 3]);
        assertEq(counter.numberRestore(b[LINKS], b[LINKS - 1]), 1);
        (count,) = counter.counterOf(a[LINKS]);
        assertEq(count, 2);
    }

    function test_ChainsAreBoundToOneCounterOnOneChain() public {
        bytes32 seed = keccak256("seed");
        bytes32[] memory here = _chain(counter, seed, LINKS);
        // A second counter on the same chain steps differently, so values revealed to one mean nothing to the other.
        MortiseRestoreCounter other = new MortiseRestoreCounter();
        assertTrue(other.stepHash(seed) != counter.stepHash(seed));
        counter.numberRestore(here[LINKS], here[LINKS - 1]);
        vm.expectRevert(_bad(here[LINKS], 0));
        other.numberRestore(here[LINKS], here[LINKS - 1]);
        // So does the same counter on another chain id.
        vm.chainId(1);
        assertTrue(counter.stepHash(seed) != here[1]);
        vm.expectRevert(_bad(here[LINKS], 1));
        counter.numberRestore(here[LINKS], here[LINKS - 2]);
        vm.chainId(ROBINHOOD);
        assertEq(counter.numberRestore(here[LINKS], here[LINKS - 2]), 2);
    }

    /// @notice The SDK's chain is 65,536 values long, and its values number restores the same way.
    function test_FullLengthChain() public {
        uint256 length = 1 << 16;
        bytes32[] memory chain = _chain(counter, keccak256("full length"), length);
        bytes32 anchor = chain[length];
        assertEq(counter.numberRestore(anchor, chain[length - 1]), 1);
        assertEq(counter.numberRestore(anchor, chain[length - 2]), 2);
        (uint64 count, bytes32 tip) = counter.counterOf(anchor);
        assertEq(count, 2);
        assertEq(tip, chain[length - 2]);
    }
}
