// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {LibBit} from "solady/utils/LibBit.sol";

/// @title Blake2s
/// @notice BLAKE2s-256 without a key (RFC 7693).
library Blake2s {
    // The IV xored with the parameter block of a 32-byte digest. Word i of a state half sits at bit 32i.
    uint256 private constant INIT = 0x5be0cd191f83d9ab9b05688c510e527fa54ff53a3c6ef372bb67ae856a09e667 ^ 0x01010020;
    // The message schedule, a nibble an entry from the lowest: rounds 0 to 3, 4 to 7, 8 and 9.
    uint256 private constant SIGMA_0 = 0x8f04a562ebcd1397491763eadf250c8b357b20c16df984aefedcba9876543210;
    uint256 private constant SIGMA_4 = 0xa2684f05931ce7bdb8293670a4def15c91ef57d438b0a6c2d386cb1efa427509;
    uint256 private constant SIGMA_8 = 0x000000000000000000000000000000000dc3e9bf5167482a5a417d2c803b9ef6;

    function hash(bytes memory data) internal pure returns (bytes32) {
        uint256 h = INIT;
        uint256[16] memory m;
        uint256 at = 0;
        for (; data.length > at + 64; at += 64) {
            _load(m, data, at);
            h = _compress(h, m, at + 64, false);
        }
        _load(m, data, at);
        return bytes32(LibBit.reverseBytes(_compress(h, m, data.length, true)));
    }

    /// @dev Reads the 64 bytes at `at` as sixteen little-endian words, with zeros past the end of `data`.
    function _load(uint256[16] memory m, bytes memory data, uint256 at) private pure {
        for (uint256 half; half < 2; ++half) {
            uint256 from = at + 32 * half;
            uint256 word = 0;
            if (from < data.length) {
                assembly ("memory-safe") {
                    word := mload(add(add(data, 32), from))
                }
                uint256 left = data.length - from;
                if (left < 32) word &= ~(type(uint256).max >> (8 * left));
                word = LibBit.reverseBytes(word);
            }
            for (uint256 i; i < 8; ++i) {
                m[8 * half + i] = (word >> (32 * i)) & 0xffffffff;
            }
        }
    }

    /// @dev Compresses block `m` into `h`; `t` is the byte count, under 2^32. The four columns run at once: each row
    /// of the state is one word, column i in the 64-bit lane i, so a lane's carry never reaches the next.
    function _compress(uint256 h, uint256[16] memory m, uint256 t, bool last) private pure returns (uint256 out) {
        assembly ("memory-safe") {
            function lanes() -> r {
                r := 0x00000000ffffffff00000000ffffffff00000000ffffffff00000000ffffffff
            }
            function rotr(x, n) -> r {
                r := and(or(shr(n, x), shl(sub(32, n), x)), lanes())
            }
            // Four 32-bit words to and from the four lanes.
            function spread(x) -> r {
                r := or(and(x, 0xffffffff), shl(32, and(x, 0xffffffff00000000)))
                r := or(r, shl(64, and(x, 0xffffffff0000000000000000)))
                r := or(r, shl(96, and(x, 0xffffffff000000000000000000000000)))
            }
            function gather(x) -> r {
                r := or(and(x, 0xffffffff), and(shr(32, x), 0xffffffff00000000))
                r := or(r, and(shr(64, x), 0xffffffff0000000000000000))
                r := or(r, and(shr(96, x), 0xffffffff000000000000000000000000))
            }
            // The message words that entries 0, 2, 4 and 6 of the schedule name, one a lane.
            function pick(p, s) -> r {
                r := mload(add(p, and(shl(5, s), 0x1e0)))
                r := or(r, shl(64, mload(add(p, and(shr(3, s), 0x1e0)))))
                r := or(r, shl(128, mload(add(p, and(shr(11, s), 0x1e0)))))
                r := or(r, shl(192, mload(add(p, and(shr(19, s), 0x1e0)))))
            }
            // G on the four columns.
            function mix(a, b, c, d, x, y) -> e, f, g, i {
                e := and(add(add(a, b), x), lanes())
                i := rotr(xor(d, e), 16)
                g := and(add(c, i), lanes())
                f := rotr(xor(b, g), 12)
                e := and(add(add(e, f), y), lanes())
                i := rotr(xor(i, e), 8)
                g := and(add(g, i), lanes())
                f := rotr(xor(f, g), 7)
            }

            let a := spread(h)
            let b := spread(shr(128, h))
            let c := 0x00000000a54ff53a000000003c6ef37200000000bb67ae85000000006a09e667
            let d := xor(0x000000005be0cd19000000001f83d9ab000000009b05688c00000000510e527f, t)
            if last { d := xor(d, shl(128, 0xffffffff)) }
            for { let r := 0 } lt(r, 10) { r := add(r, 1) } {
                let s := SIGMA_0
                if gt(r, 3) { s := SIGMA_4 }
                if gt(r, 7) { s := SIGMA_8 }
                s := shr(shl(6, and(r, 3)), s)
                a, b, c, d := mix(a, b, c, d, pick(m, s), pick(m, shr(4, s)))
                // The diagonals are columns once the rows are turned.
                b := or(shr(64, b), shl(192, b))
                c := or(shr(128, c), shl(128, c))
                d := or(shr(192, d), shl(64, d))
                a, b, c, d := mix(a, b, c, d, pick(m, shr(32, s)), pick(m, shr(36, s)))
                b := or(shl(64, b), shr(192, b))
                c := or(shl(128, c), shr(128, c))
                d := or(shl(192, d), shr(64, d))
            }
            out := xor(h, or(gather(xor(a, c)), shl(128, gather(xor(b, d)))))
        }
    }
}
