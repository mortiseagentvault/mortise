// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RootCheck} from "../src/RootCheck.sol";

/// Each op on random registers, against the Rust code's run of it (`fixture-ops/`, written by the `op_vectors` test of
/// leanvm's `bytecode.rs` with `OP_VECTORS` set). A vector's first segment loads its registers from the statement,
/// runs its ops and saves every register; a middle segment, if any, loads them, runs more ops and saves them again; the
/// last loads them back.
contract OpVectorsTest is Test {
    uint256 constant CHUNK = 24575;

    function store(bytes memory data) internal returns (address a) {
        bytes memory init = abi.encodePacked(hex"61", uint16(data.length + 1), hex"80600c6000396000f300", data);
        assembly {
            a := create(0, add(init, 32), mload(init))
        }
        require(a != address(0), "a code chunk");
    }

    function deploy(string memory dir, string memory json) internal returns (RootCheck) {
        bytes memory code = vm.readFileBinary(string.concat(dir, "/code.bin"));
        uint256 n = (code.length + CHUNK - 1) / CHUNK;
        address[] memory chunks = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 from = i * CHUNK;
            uint256 len = code.length - from < CHUNK ? code.length - from : CHUNK;
            bytes memory part = new bytes(len);
            for (uint256 j = 0; j < len; j++) {
                part[j] = code[from + j];
            }
            chunks[i] = store(part);
        }
        return new RootCheck(
            chunks,
            vm.parseJsonUintArray(json, ".starts"),
            vm.parseJsonUint(json, ".registers"),
            vm.parseJsonUint(json, ".statement"),
            vm.parseJsonUint(json, ".values"),
            vm.parseJsonBytes32(json, ".deployment_hash")
        );
    }

    function test_each_op_is_what_the_rust_code_makes_of_it() public {
        uint256 count = vm.parseJsonUint(vm.readFile("fixture-ops/count.json"), ".count");
        assertGt(count, 30);
        for (uint256 i = 0; i < count; i++) {
            string memory dir = string.concat("fixture-ops/", vm.toString(i));
            string memory json = vm.readFile(string.concat(dir, "/expect.json"));
            string memory name = vm.parseJsonString(json, ".name");
            RootCheck c = deploy(dir, json);
            bytes memory first = vm.readFileBinary(string.concat(dir, "/first.bin"));
            bytes memory messages = vm.readFileBinary(string.concat(dir, "/messages.bin"));
            bytes memory sums = vm.readFileBinary(string.concat(dir, "/sums.bin"));
            uint256 refuses = vm.parseJsonUint(json, ".refuses");
            (bool ok, bytes memory err) = address(c).call(abi.encodeCall(RootCheck.start, (first, messages, sums)));
            if (refuses != 0) {
                assertFalse(ok, string.concat(name, ": refused"));
                (uint256 code, uint256 at) = abi.decode(err, (uint256, uint256));
                assertEq(code, refuses, string.concat(name, ": the error"));
                assertEq(at, vm.parseJsonUint(json, ".at"), string.concat(name, ": the op"));
                continue;
            }
            assertTrue(ok, string.concat(name, ": holds"));
            bytes32 run = abi.decode(err, (bytes32));
            bytes memory snapshot = vm.readFileBinary(string.concat(dir, "/snapshot.bin"));
            assertEq(c.state(run), keccak256(snapshot), string.concat(name, ": the registers and the transcript"));
            string[] memory batches = vm.parseJsonStringArray(json, ".batches");
            assertEq(c.batchCount(run), batches.length, string.concat(name, ": the batches"));
            for (uint256 j = 0; j < batches.length; j++) {
                assertEq(c.batchHash(run, j), vm.parseBytes32(batches[j]), string.concat(name, ": a batch"));
            }
            uint256 outputs = uint256(uint64(bytes8(first)));
            outputs = (outputs >> 56) | ((outputs >> 40) & 0xff00) | ((outputs >> 24) & 0xff0000);
            bytes memory words = new bytes(32 * outputs);
            for (uint256 j = 0; j < words.length; j++) {
                words[j] = first[8 + j];
            }
            assertEq(c.outputsOf(run), keccak256(words), string.concat(name, ": the outputs"));
            // A middle segment runs its ops from the snapshot; the last takes the snapshot back, and the run is done.
            if (vm.parseJsonUintArray(json, ".starts").length == 4) {
                c.step(keccak256(first), snapshot, vm.readFileBinary(string.concat(dir, "/messages1.bin")), "");
                bytes memory middle = vm.readFileBinary(string.concat(dir, "/snapshot1.bin"));
                assertEq(c.state(run), keccak256(middle), string.concat(name, ": the middle segment's snapshot"));
                snapshot = middle;
            }
            c.step(keccak256(first), snapshot, "", "");
            assertTrue(c.done(run), string.concat(name, ": done"));
        }
    }
}
