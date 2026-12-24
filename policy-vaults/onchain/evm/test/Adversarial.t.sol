// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RootSettleTest} from "./RootSettle.t.sol";

/// Call sequences a sender might try on the real keystore proof's run.
contract AdversarialTest is RootSettleTest {
    function rowsOf(uint256 i) internal view returns (bytes memory) {
        return file("fixture/settle", string.concat("rows", vm.toString(i), ".bin"));
    }

    function test_segments_run_once_in_order_by_their_sender() public {
        bytes memory first = file("fixture", "first.bin");
        bytes32 fh = keccak256(first);
        // No step before the start.
        vm.expectRevert();
        check.step(fh, seg("fixture", 1, "snapshot"), seg("fixture", 1, "messages"), seg("fixture", 1, "sums"));
        bytes32 run = check.start(first, seg("fixture", 0, "messages"), seg("fixture", 0, "sums"));
        // Segment 2's inputs where segment 1 is next are refused.
        vm.expectRevert();
        check.step(fh, seg("fixture", 2, "snapshot"), seg("fixture", 2, "messages"), seg("fixture", 2, "sums"));
        // Another sender cannot step this run.
        vm.prank(address(0xBAD));
        vm.expectRevert();
        check.step(fh, seg("fixture", 1, "snapshot"), seg("fixture", 1, "messages"), seg("fixture", 1, "sums"));
        for (uint256 i = 1; i < 4; i++) {
            check.step(fh, seg("fixture", i, "snapshot"), seg("fixture", i, "messages"), seg("fixture", i, "sums"));
        }
        // A segment that ran does not run again.
        vm.expectRevert();
        check.step(fh, seg("fixture", 3, "snapshot"), seg("fixture", 3, "messages"), seg("fixture", 3, "sums"));
        assertFalse(check.done(run));
        // Every batch left so far settles, but nothing is verified before the last segment.
        uint256 n = check.batchCount(run);
        for (uint256 i = 0; i < n; i++) {
            settle.settle(run, i, batchOf(i), rowsOf(i));
        }
        assertFalse(settle.verified(check.outputsOf(run)));
        check.step(fh, seg("fixture", 4, "snapshot"), seg("fixture", 4, "messages"), seg("fixture", 4, "sums"));
        assertTrue(check.done(run));
        // The last segment leaves no batch, so a finish verifies.
        assertEq(check.batchCount(run), n);
        settle.finish(run);
        assertTrue(settle.verified(check.outputsOf(run)));
        // A run that is done takes no more steps.
        vm.expectRevert();
        check.step(fh, seg("fixture", 4, "snapshot"), seg("fixture", 4, "messages"), seg("fixture", 4, "sums"));
    }

    /// One batch of a pending settleMany settled first, and an index twice in one call: the call passes over them.
    function test_settle_many_passes_over_batches_settled_already() public {
        bytes32 run = honestRun();
        uint256[] memory idx = new uint256[](4);
        bytes[] memory b = new bytes[](4);
        bytes[] memory r = new bytes[](4);
        uint256[4] memory order = [uint256(0), 1, 2, 1];
        for (uint256 k = 0; k < 4; k++) {
            idx[k] = order[k];
            b[k] = batchOf(order[k]);
            r[k] = rowsOf(order[k]);
        }
        vm.prank(address(0xF00));
        settle.settle(run, 2, b[2], r[2]);
        settle.settleMany(run, idx, b, r);
        assertEq(settle.settledCount(run), 3);
        for (uint256 k = 0; k < 3; k++) {
            assertTrue(settle.settled(run, k));
        }
        // The rest settle, and the run's outputs are verified once every batch is.
        uint256 n = check.batchCount(run);
        uint256[] memory rest = new uint256[](n);
        bytes[] memory rb = new bytes[](n);
        bytes[] memory rr = new bytes[](n);
        for (uint256 i = 0; i < n; i++) {
            rest[i] = i;
            rb[i] = batchOf(i);
            rr[i] = rowsOf(i);
        }
        assertFalse(settle.verified(check.outputsOf(run)));
        settle.settleMany(run, rest, rb, rr);
        assertEq(settle.settledCount(run), n);
        assertTrue(settle.verified(check.outputsOf(run)));
        // A batch not the run's is still refused.
        uint256[] memory wrong = new uint256[](1);
        bytes[] memory wb = new bytes[](1);
        bytes[] memory wr = new bytes[](1);
        (wrong[0], wb[0], wr[0]) = (n, batchOf(0), rowsOf(0));
        vm.expectRevert(bytes("not this run's batch"));
        settle.settleMany(run, wrong, wb, wr);
    }
}
