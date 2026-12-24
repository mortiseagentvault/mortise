// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {RootCheckTest} from "./RootCheck.t.sol";
import {RootSettle, IRootCheck} from "../src/RootSettle.sol";

/// The batches the real keystore proof's run leaves, settled from their rows.
contract RootSettleTest is RootCheckTest {
    RootSettle internal settle;

    function setUp() public override {
        super.setUp();
        settle = new RootSettle(IRootCheck(address(check)));
    }

    function honestRun() internal returns (bytes32 run) {
        bytes memory first = file("fixture", "first.bin");
        run = check.start(first, seg("fixture", 0, "messages"), seg("fixture", 0, "sums"));
        for (uint256 i = 1; i < segments; i++) {
            check.step(keccak256(first), seg("fixture", i, "snapshot"), seg("fixture", i, "messages"), seg("fixture", i, "sums"));
        }
    }

    function batchOf(uint256 i) internal view returns (bytes memory) {
        return file("fixture/settle", string.concat("batch", vm.toString(i), ".bin"));
    }

    function test_every_batch_settles_and_the_outputs_are_verified() public {
        bytes32 run = honestRun();
        uint256 n = check.batchCount(run);
        bytes32 outputs = check.outputsOf(run);
        uint256 total;
        for (uint256 i = 0; i < n; i++) {
            assertFalse(settle.verified(outputs));
            bytes memory batch = batchOf(i);
            bytes memory rows = file("fixture/settle", string.concat("rows", vm.toString(i), ".bin"));
            uint256 before = gasleft();
            settle.settle(run, i, batch, rows);
            uint256 used = before - gasleft();
            total += used;
            emit log_named_uint(string.concat("batch ", vm.toString(i), " gas"), used);
            // Settled once.
            vm.expectRevert();
            settle.settle(run, i, batch, rows);
        }
        emit log_named_uint("all batches gas", total);
        assertTrue(settle.verified(outputs));

        // The statement: its public words' outputs are the run's, and it is proven once.
        bytes memory words = file("fixture", "public.bin");
        bytes memory publicWords = new bytes(216);
        bytes memory links = new bytes(64);
        for (uint256 i = 0; i < 216; i++) {
            publicWords[i] = words[i];
        }
        for (uint256 i = 0; i < 64; i++) {
            links[i] = words[216 + i];
        }
        assertEq(settle.outputsHash(publicWords, links), outputs);
        bytes32 statement = bytes32(file("fixture", "statement.bin"));
        assertFalse(settle.isVerified(statement));
        uint256 g = gasleft();
        settle.prove(publicWords, links);
        emit log_named_uint("prove gas", g - gasleft());
        assertTrue(settle.isVerified(statement));
        // Other public words name other outputs, which no root states.
        publicWords[0] ^= 0x01;
        vm.expectRevert();
        settle.prove(publicWords, links);
        // Another run's batch, or a batch at another index, is refused.
        vm.expectRevert();
        settle.settle(run, 0, batchOf(1), file("fixture/settle", "rows1.bin"));
    }

    /// The batches in calls of at most 94,000 bytes of data, the way a sender packs them.
    function test_batches_settle_in_a_few_calls() public {
        bytes32 run = honestRun();
        uint256 n = check.batchCount(run);
        uint256 calls;
        uint256 i;
        while (i < n) {
            uint256 size;
            uint256 j = i;
            while (j < n) {
                uint256 more = batchOf(j).length + file("fixture/settle", string.concat("rows", vm.toString(j), ".bin")).length + 200;
                if (size + more > 94_000 && j > i) break;
                size += more;
                j++;
            }
            uint256[] memory indices = new uint256[](j - i);
            bytes[] memory batches = new bytes[](j - i);
            bytes[] memory rows = new bytes[](j - i);
            for (uint256 k = i; k < j; k++) {
                indices[k - i] = k;
                batches[k - i] = batchOf(k);
                rows[k - i] = file("fixture/settle", string.concat("rows", vm.toString(k), ".bin"));
            }
            uint256 before = gasleft();
            settle.settleMany(run, indices, batches, rows);
            emit log_named_uint(string.concat("call ", vm.toString(calls), " gas, bytes"), before - gasleft());
            emit log_named_uint("  bytes", size);
            calls++;
            i = j;
        }
        emit log_named_uint("calls", calls);
        assertTrue(settle.verified(check.outputsOf(run)));
    }

    function test_changed_rows_are_what_the_batch_makes_of_them() public {
        bytes32 run = honestRun();
        uint256 n = vm.parseJsonUint(vm.readFile("fixture/settle/cases.json"), ".cases");
        for (uint256 c = 0; c < n; c++) {
            string memory json = vm.readFile(string.concat("fixture/settle/case", vm.toString(c), ".json"));
            uint256 i = vm.parseJsonUint(json, ".batch");
            bool holds = vm.parseJsonBool(json, ".holds");
            bytes memory rows = file("fixture/settle", string.concat("case", vm.toString(c), ".bin"));
            uint256 snap = vm.snapshotState();
            try settle.settle(run, i, batchOf(i), rows) {
                assertTrue(holds, string.concat("case ", vm.toString(c), " settles"));
            } catch {
                assertFalse(holds, string.concat("case ", vm.toString(c), " is refused"));
            }
            vm.revertToState(snap);
        }
    }
}

/// A second proof of the same key, for another statement: the same contracts verify it.
contract SecondProofTest is RootSettleTest {
    function test_a_second_proof_of_the_key_verifies() public {
        bytes memory code = vm.readFileBinary("fixture/code.bin");
        assertEq(keccak256(code), keccak256(vm.readFileBinary("fixture2/code.bin")), "one key, one code");
        bytes memory first = file("fixture2", "first.bin");
        bytes32 run = check.start(first, seg("fixture2", 0, "messages"), seg("fixture2", 0, "sums"));
        for (uint256 i = 1; i < segments; i++) {
            check.step(keccak256(first), seg("fixture2", i, "snapshot"), seg("fixture2", i, "messages"), seg("fixture2", i, "sums"));
        }
        uint256 n = check.batchCount(run);
        for (uint256 i = 0; i < n; i++) {
            settle.settle(
                run,
                i,
                file("fixture2/settle", string.concat("batch", vm.toString(i), ".bin")),
                file("fixture2/settle", string.concat("rows", vm.toString(i), ".bin"))
            );
        }
        assertTrue(settle.verified(check.outputsOf(run)));
        bytes memory words = file("fixture2", "public.bin");
        bytes memory publicWords = new bytes(216);
        bytes memory links = new bytes(64);
        for (uint256 i = 0; i < 216; i++) {
            publicWords[i] = words[i];
        }
        for (uint256 i = 0; i < 64; i++) {
            links[i] = words[216 + i];
        }
        settle.prove(publicWords, links);
        assertTrue(settle.isVerified(bytes32(file("fixture2", "statement.bin"))));
        // The first proof's statement is not proven by the second.
        assertFalse(settle.isVerified(bytes32(file("fixture", "statement.bin"))));
    }
}
