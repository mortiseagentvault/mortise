// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RootCheck} from "../src/RootCheck.sol";

/// The root's checks of the real keystore proof in segments (`fixture/`, written by `keystore/host/src/bin/evm.rs`).
contract RootCheckTest is Test {
    uint256 constant CHUNK = 24575;

    RootCheck internal check;
    uint256 internal segments;
    /// The chunks holding the real key's code.
    address[] internal codeChunks;

    /// A contract whose code is a zero byte, then `data`.
    function store(bytes memory data) internal returns (address a) {
        bytes memory init = abi.encodePacked(hex"61", uint16(data.length + 1), hex"80600c6000396000f300", data);
        assembly {
            a := create(0, add(init, 32), mload(init))
        }
        require(a != address(0), "a code chunk");
    }

    function setUp() public virtual {
        bytes memory code = vm.readFileBinary("fixture/code.bin");
        string memory meta = vm.readFile("fixture/meta.json");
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
        codeChunks = chunks;
        uint256[] memory starts = vm.parseJsonUintArray(meta, ".starts");
        segments = starts.length - 1;
        assertEq(keccak256(code), vm.parseJsonBytes32(meta, ".code_hash"), "the code is the key's");
        check = new RootCheck(
            chunks,
            starts,
            vm.parseJsonUint(meta, ".registers"),
            vm.parseJsonUint(meta, ".statement"),
            vm.parseJsonUint(meta, ".values"),
            vm.parseJsonBytes32(meta, ".deployment_hash")
        );
        assertEq(check.deploymentHash(), vm.parseJsonBytes32(meta, ".deployment_hash"), "the deployment is kept");
    }

    /// The hash a deployment of this code and these numbers is checked against (`Bytecode::deployment_hash`).
    function deployment(bytes memory code, uint256[] memory starts, uint256 registers, uint256 statement, uint256 values)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(keccak256(code), registers, statement, values, starts));
    }

    /// A deployment as a call of its own, so that an expected revert is checked at the creation whatever forge does
    /// with a test's `new`.
    function deployCheck(
        address[] memory chunks,
        uint256[] memory starts,
        uint256 registers,
        uint256 statement,
        uint256 values,
        bytes32 h
    ) external returns (RootCheck) {
        return new RootCheck(chunks, starts, registers, statement, values, h);
    }

    /// A creation expected to revert, then a return: reached only if the expectation is checked at the creation.
    function probe() external returns (uint256) {
        string memory meta = vm.readFile("fixture/meta.json");
        uint256[] memory starts = vm.parseJsonUintArray(meta, ".starts");
        vm.expectRevert(bytes("the deployment is not the key's"));
        new RootCheck(
            codeChunks,
            starts,
            vm.parseJsonUint(meta, ".registers") - 1,
            vm.parseJsonUint(meta, ".statement"),
            vm.parseJsonUint(meta, ".values"),
            vm.parseJsonBytes32(meta, ".deployment_hash")
        );
        return 1;
    }

    /// Guards the suite's settings (`dynamic_test_linking = false`): a test runs on after a creation it expects to
    /// revert, instead of ending there as a pass.
    function test_a_test_runs_on_after_a_creation_it_expects_to_revert() public {
        assertEq(this.probe(), 1);
    }

    function file(string memory dir, string memory name) internal view returns (bytes memory) {
        return vm.readFileBinary(string.concat(dir, "/", name));
    }

    function seg(string memory dir, uint256 i, string memory what) internal view returns (bytes memory) {
        return file(dir, string.concat("seg", vm.toString(i), ".", what, ".bin"));
    }

    /// Make the calls of a folder; the index of the first that refuses, or `segments` if none does.
    function calls(string memory dir) internal returns (uint256 refused, bytes32 run) {
        bytes memory first = file(dir, "first.bin");
        try check.start(first, seg(dir, 0, "messages"), seg(dir, 0, "sums")) returns (bytes32 r) {
            run = r;
        } catch {
            return (0, 0);
        }
        for (uint256 i = 1; i < segments; i++) {
            try check.step(keccak256(first), seg(dir, i, "snapshot"), seg(dir, i, "messages"), seg(dir, i, "sums")) {}
            catch {
                return (i, run);
            }
        }
        return (segments, run);
    }

    function test_an_honest_root_leaves_its_batches() public {
        bytes memory first = file("fixture", "first.bin");
        uint256 before = gasleft();
        bytes32 run = check.start(first, seg("fixture", 0, "messages"), seg("fixture", 0, "sums"));
        emit log_named_uint("segment 0 gas", before - gasleft());
        for (uint256 i = 1; i < segments; i++) {
            bytes memory snapshot = seg("fixture", i, "snapshot");
            bytes memory messages = seg("fixture", i, "messages");
            bytes memory sums = seg("fixture", i, "sums");
            before = gasleft();
            check.step(keccak256(first), snapshot, messages, sums);
            emit log_named_uint(string.concat("segment ", vm.toString(i), " gas"), before - gasleft());
        }
        assertTrue(check.done(run));
        bytes memory batches = file("fixture", "batches.bin");
        assertEq(check.batchCount(run), batches.length / 32);
        for (uint256 i = 0; i < batches.length / 32; i++) {
            bytes32 h;
            assembly {
                h := mload(add(batches, add(32, mul(32, i))))
            }
            assertEq(check.batchHash(run, i), h);
        }
        // A run is its sender's: the same words start again under another sender, not twice under one.
        vm.expectRevert();
        check.start(first, seg("fixture", 0, "messages"), seg("fixture", 0, "sums"));
        vm.prank(address(0xBEEF));
        check.start(first, seg("fixture", 0, "messages"), seg("fixture", 0, "sums"));
    }

    /// A deployment of other code, or of the key's code with other numbers, is refused, as is one whose segments or
    /// chunks are malformed.
    function test_a_deployment_not_of_the_key_is_refused() public {
        bytes memory code = hex"1a1a1a";
        address[] memory chunks = new address[](1);
        chunks[0] = store(code);
        uint256[] memory starts = new uint256[](3);
        (starts[1], starts[2]) = (1, 3);
        bytes32 h = deployment(code, starts, 1, 0, 0);
        new RootCheck(chunks, starts, 1, 0, 0, h);

        // Other code, or the same code with other registers, statement, values or starts.
        string memory other = "the deployment is not the key's";
        vm.expectRevert(bytes(other));
        this.deployCheck(chunks, starts, 1, 0, 0, deployment(hex"1a1a1b", starts, 1, 0, 0));
        vm.expectRevert(bytes(other));
        this.deployCheck(chunks, starts, 2, 0, 0, h);
        vm.expectRevert(bytes(other));
        this.deployCheck(chunks, starts, 1, 1, 0, h);
        vm.expectRevert(bytes(other));
        this.deployCheck(chunks, starts, 1, 0, 1, h);
        starts[1] = 2;
        vm.expectRevert(bytes(other));
        this.deployCheck(chunks, starts, 1, 0, 0, h);

        // Malformed segments, register counts and chunks.
        (starts[1], starts[2]) = (1, 2);
        vm.expectRevert(bytes("the chunks are not the segments' code"));
        this.deployCheck(chunks, starts, 1, 0, 0, h);
        (starts[1], starts[2]) = (3, 3);
        vm.expectRevert(bytes("the segments' starts are malformed"));
        this.deployCheck(chunks, starts, 1, 0, 0, h);
        (starts[0], starts[1], starts[2]) = (1, 2, 3);
        vm.expectRevert(bytes("the segments' starts are malformed"));
        this.deployCheck(chunks, starts, 1, 0, 0, h);
        uint256[] memory one = new uint256[](1);
        vm.expectRevert(bytes("the segments' starts are malformed"));
        this.deployCheck(chunks, one, 1, 0, 0, h);
        (starts[0], starts[1], starts[2]) = (0, 1, 3);
        vm.expectRevert(bytes("the register count is malformed"));
        this.deployCheck(chunks, starts, 0, 0, 0, h);
        vm.expectRevert(bytes("the register count is malformed"));
        this.deployCheck(chunks, starts, (1 << 16) + 1, 0, 0, h);
        address[] memory bad = new address[](2);
        (bad[0], bad[1]) = (chunks[0], address(0xC0DE));
        vm.expectRevert(bytes("a chunk is not a zero byte then code"));
        this.deployCheck(bad, starts, 1, 0, 0, h);
        bytes memory init = abi.encodePacked(hex"6004600c60003960046000f3", hex"601a1a1a");
        address runnable;
        assembly {
            runnable := create(0, add(init, 32), mload(init))
        }
        assertEq(runnable.code.length, 4);
        bad[0] = runnable;
        bad[1] = chunks[0];
        vm.expectRevert(bytes("a chunk is not a zero byte then code"));
        this.deployCheck(bad, starts, 1, 0, 0, h);
    }

    /// The key's own code under the key's hash, with one register too few or two segments merged, is refused.
    function test_the_key_s_code_runs_only_with_its_numbers() public {
        string memory meta = vm.readFile("fixture/meta.json");
        uint256[] memory starts = vm.parseJsonUintArray(meta, ".starts");
        uint256 registers = vm.parseJsonUint(meta, ".registers");
        uint256 statement = vm.parseJsonUint(meta, ".statement");
        uint256 values = vm.parseJsonUint(meta, ".values");
        bytes32 h = vm.parseJsonBytes32(meta, ".deployment_hash");
        vm.expectRevert(bytes("the deployment is not the key's"));
        this.deployCheck(codeChunks, starts, registers - 1, statement, values, h);
        vm.expectRevert(bytes("the deployment is not the key's"));
        this.deployCheck(codeChunks, starts, registers, statement - 1, values + 1, h);
        uint256[] memory merged = new uint256[](starts.length - 1);
        for (uint256 i = 0; i < merged.length; i++) {
            merged[i] = starts[i < merged.length - 1 ? i : i + 1];
        }
        vm.expectRevert(bytes("the deployment is not the key's"));
        this.deployCheck(codeChunks, merged, registers, statement, values, h);
    }

    /// Each changed run refuses at the call the Rust code refuses at, and one it accepts leaves the same batches.
    function test_changed_calls_are_what_the_code_makes_of_them() public {
        uint256 n = vm.parseJsonUint(vm.readFile("fixture/cases.json"), ".cases");
        for (uint256 c = 0; c < n; c++) {
            string memory dir = string.concat("fixture/cases/", vm.toString(c));
            int256 expect = vm.parseJsonInt(vm.readFile(string.concat(dir, "/expect.json")), ".refuses");
            uint256 snap = vm.snapshotState();
            (uint256 refused, bytes32 run) = calls(dir);
            if (expect < 0) {
                assertEq(refused, segments, string.concat("case ", vm.toString(c), " is accepted"));
                string[] memory hashes = vm.parseJsonStringArray(vm.readFile(string.concat(dir, "/expect.json")), ".batches");
                for (uint256 i = 0; i < hashes.length; i++) {
                    assertEq(check.batchHash(run, i), vm.parseBytes32(string.concat("0x", hashes[i])));
                }
            } else {
                assertEq(refused, uint256(expect), string.concat("case ", vm.toString(c), " refuses there"));
            }
            vm.revertToState(snap);
        }
    }
}
