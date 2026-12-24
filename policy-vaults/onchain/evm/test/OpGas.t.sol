// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RootCheck} from "../src/RootCheck.sol";

/// Each op's gas in the interpreter: a thousand of it, against an empty program.
contract OpGasTest is Test {
    function store(bytes memory data) internal returns (address a) {
        bytes memory init = abi.encodePacked(hex"61", uint16(data.length + 1), hex"80600c6000396000f300", data);
        assembly {
            a := create(0, add(init, 32), mload(init))
        }
        require(a != address(0), "a code chunk");
    }

    /// The op `times` times after a FINISH, which costs the same in every run, as a segment has an op at least.
    function run(bytes memory one, uint256 times) internal returns (uint256 used) {
        bytes memory code = hex"1a";
        for (uint256 i = 0; i < times; i++) {
            code = bytes.concat(code, one);
        }
        address[] memory chunks = new address[](1);
        chunks[0] = store(code);
        uint256[] memory starts = new uint256[](2);
        starts[1] = code.length;
        bytes32 h = keccak256(abi.encodePacked(keccak256(code), uint256(16), uint256(0), uint256(0), starts));
        RootCheck c = new RootCheck(chunks, starts, 16, 0, 0, h);
        // No outputs, no statement, no values, no messages, no sums.
        bytes memory first = new bytes(8);
        uint256 before = gasleft();
        c.start(first, "", "");
        used = before - gasleft();
    }

    function per(string memory name, bytes memory one) internal {
        uint256 base = run(one, 0);
        uint256 used = run(one, 1000);
        emit log_named_uint(name, (used - base) / 1000);
    }

    function test_gas_per_op() public {
        // Registers 1, 2, 3, 4 hold whatever they hold: zero, as arithmetic is constant-time here.
        per("add", hex"01000100020003");
        per("mul", hex"03000100020003");
        per("mul_add", hex"020001000200030004");
        per("mul_word_add", hex"060001000200031234567890abcdef");
        per("mul_k_add", hex"0a0001000200030004");
        per("square", hex"0400010002");
        per("square_add", hex"05000100020003");
        per("constant", hex"0b0001000000000000000100000000000000020000000000000003");
        // Fused ops of 100 items, per item.
        bytes memory pairs;
        bytes memory coeffs;
        bytes memory lines;
        bytes memory roots;
        for (uint256 i = 0; i < 100; i++) {
            pairs = bytes.concat(pairs, hex"00020003");
            coeffs = bytes.concat(coeffs, hex"0002");
        }
        for (uint256 i = 0; i < 12; i++) {
            lines = bytes.concat(lines, hex"00020003");
        }
        for (uint256 i = 0; i < 11; i++) {
            roots = bytes.concat(roots, hex"1234567890abcdef");
        }
        perItem("dot pair", bytes.concat(hex"23000100", hex"64", pairs), 100);
        perItem("horner coeff", bytes.concat(hex"240001000200030064", coeffs), 100);
        perItem("product factor", bytes.concat(hex"2500010064", coeffs), 100);
        perItem("subspace line", bytes.concat(hex"11000100040c", roots, lines), 12);
    }

    function perItem(string memory name, bytes memory one, uint256 items) internal {
        uint256 base = run(one, 0);
        uint256 used = run(one, 100);
        emit log_named_uint(name, (used - base) / 100 / items);
    }
}
