// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IRootCheck {
    function batchHash(bytes32 run, uint256 index) external view returns (bytes32);
    function batchCount(bytes32 run) external view returns (uint256);
    function done(bytes32 run) external view returns (bool);
    function outputsOf(bytes32 run) external view returns (bytes32);
}

/// @notice Settles the query batches a run of `RootCheck` left, each from its rows: their Merkle paths under the batch's
/// root, and the sum the run took for them. A run's root holds once its checks are done and every batch is settled.
/// @dev Each call is `pcs::deferred::Batch::settle`, step for step: the rows of the distinct queries in ascending order,
/// then the siblings of a pruned multi-path over Keccak (a leaf `keccak(0x10 | zeros | row)`, a node
/// `keccak(0x11 | left | right)`), then the batch's weighted sum of its rows at its point.
contract RootSettle {
    IRootCheck public immutable check;
    /// Whether a run's batch is settled.
    mapping(bytes32 => mapping(uint256 => bool)) public settled;
    /// How many of a run's batches are settled.
    mapping(bytes32 => uint256) public settledCount;
    /// The outputs whose root holds, by the hash of their words' bytes.
    mapping(bytes32 => bool) public verified;

    event Verified(bytes32 indexed run, bytes32 indexed outputs);

    constructor(IRootCheck check_) {
        check = check_;
    }

    /// The statements proven: the hash of the public words' bytes (see `PolicyStatement`).
    mapping(bytes32 => bool) public isVerified;

    event Proven(bytes32 indexed statement, bytes32 indexed outputs);

    /// Mark a statement proven once a root of its outputs holds.
    /// @param publicWords The program's 27 public words, 8 bytes each, little-endian.
    /// @param links The two links between its parts, 32 bytes each.
    /// @dev The outputs are the three parts' digests: BLAKE2s-256 of the part's number, then the public words for the
    /// operation, then its links (the first for the operation, both for the signature, the second for the circuits).
    function prove(bytes calldata publicWords, bytes calldata links) external {
        require(publicWords.length == 216 && links.length == 64, "malformed public words");
        bytes32 outputs = _outputs(publicWords, links);
        require(verified[outputs], "no root of these outputs holds");
        bytes32 statement = keccak256(publicWords);
        if (!isVerified[statement]) {
            isVerified[statement] = true;
            emit Proven(statement, outputs);
        }
    }

    /// The hash of the three outputs' words' bytes.
    function outputsHash(bytes calldata publicWords, bytes calldata links) external pure returns (bytes32) {
        return _outputs(publicWords, links);
    }

    function _outputs(bytes calldata publicWords, bytes calldata links) private pure returns (bytes32 hash_) {
        assembly {
            // ---- BLAKE2s, its state at 0x800, its block at 0x900.
            function rotr(x, n) -> y {
                y := and(or(shr(n, x), shl(sub(32, n), x)), 0xffffffff)
            }
            function g2(a, b, c, d, x, y) {
                let va := mload(a)
                let vb := mload(b)
                let vc := mload(c)
                let vd := mload(d)
                va := and(add(add(va, vb), x), 0xffffffff)
                vd := rotr(xor(vd, va), 16)
                vc := and(add(vc, vd), 0xffffffff)
                vb := rotr(xor(vb, vc), 12)
                va := and(add(add(va, vb), y), 0xffffffff)
                vd := rotr(xor(vd, va), 8)
                vc := and(add(vc, vd), 0xffffffff)
                vb := rotr(xor(vb, vc), 7)
                mstore(a, va)
                mstore(b, vb)
                mstore(c, vc)
                mstore(d, vd)
            }
            // The message word `i` of the block.
            function mw(i) -> x {
                x := shr(224, mload(add(0x900, mul(4, i))))
                x := or(or(shr(24, x), and(shr(8, x), 0xff00)), or(and(shl(8, x), 0xff0000), and(shl(24, x), 0xff000000)))
            }
            // Row `round` of BLAKE2s's message schedule, sixteen nibbles, the first highest.
            function sigmaRow(round) -> s {
                let words := 0x0123456789abcdefea489fd61c02b753b8c052fdae3671947931dcbe265a40f8
                if gt(round, 3) {
                    words := 0x905724afe1bc683d2c6a0b834d75fe19c51fed4a0763928bdb7ec13950f4862a
                }
                if gt(round, 7) {
                    words := 0x6fe9b308c2d714a5a2847615fb9e3cd0
                    round := add(round, 2)
                }
                s := and(shr(sub(192, mul(64, mod(round, 4))), words), 0xffffffffffffffff)
            }
            function sched(s_, j) -> x {
                x := mload(add(0x600, mul(32, and(shr(sub(60, mul(4, j)), s_), 0xf))))
            }
            function compress(t, last) {
                let iv := 0x6a09e667bb67ae853c6ef372a54ff53a510e527f9b05688c1f83d9ab5be0cd19
                for { let i := 0 } lt(i, 8) { i := add(i, 1) } {
                    mstore(add(0x400, mul(32, i)), mload(add(0x800, mul(32, i))))
                    mstore(add(0x500, mul(32, i)), and(shr(sub(224, mul(32, i)), iv), 0xffffffff))
                }
                for { let i := 0 } lt(i, 16) { i := add(i, 1) } {
                    mstore(add(0x600, mul(32, i)), mw(i))
                }
                mstore(0x580, xor(mload(0x580), and(t, 0xffffffff)))
                mstore(0x5a0, xor(mload(0x5a0), shr(32, t)))
                if last {
                    mstore(0x5c0, xor(mload(0x5c0), 0xffffffff))
                }
                for { let round := 0 } lt(round, 10) { round := add(round, 1) } {
                    let s := sigmaRow(round)
                    g2(0x400, 0x480, 0x500, 0x580, sched(s, 0), sched(s, 1))
                    g2(0x420, 0x4a0, 0x520, 0x5a0, sched(s, 2), sched(s, 3))
                    g2(0x440, 0x4c0, 0x540, 0x5c0, sched(s, 4), sched(s, 5))
                    g2(0x460, 0x4e0, 0x560, 0x5e0, sched(s, 6), sched(s, 7))
                    g2(0x400, 0x4a0, 0x540, 0x5e0, sched(s, 8), sched(s, 9))
                    g2(0x420, 0x4c0, 0x560, 0x580, sched(s, 10), sched(s, 11))
                    g2(0x440, 0x4e0, 0x500, 0x5a0, sched(s, 12), sched(s, 13))
                    g2(0x460, 0x480, 0x520, 0x5c0, sched(s, 14), sched(s, 15))
                }
                for { let i := 0 } lt(i, 8) { i := add(i, 1) } {
                    let h := add(0x800, mul(32, i))
                    mstore(h, xor(mload(h), xor(mload(add(0x400, mul(32, i))), mload(add(0x500, mul(32, i))))))
                }
            }
            // BLAKE2s-256 of `len` bytes at memory `p`, zero past them: its digest as words, little-endian.
            function blake2s(p, len) -> d0, d1, d2, d3 {
                let iv := 0x6b08e647bb67ae853c6ef372a54ff53a510e527f9b05688c1f83d9ab5be0cd19
                for { let i := 0 } lt(i, 8) { i := add(i, 1) } {
                    mstore(add(0x800, mul(32, i)), and(shr(sub(224, mul(32, i)), iv), 0xffffffff))
                }
                let blocks := div(add(len, 63), 64)
                if iszero(blocks) {
                    blocks := 1
                }
                for { let j := 0 } lt(j, blocks) { j := add(j, 1) } {
                    let start := mul(64, j)
                    mstore(0x900, 0)
                    mstore(0x920, 0)
                    let take := sub(len, start)
                    if gt(take, 64) {
                        take := 64
                    }
                    if lt(start, len) {
                        mcopy(0x900, add(p, start), take)
                    }
                    let t := add(start, 64)
                    if gt(t, len) {
                        t := len
                    }
                    compress(t, eq(add(j, 1), blocks))
                }
                d0 := or(mload(0x800), shl(32, mload(0x820)))
                d1 := or(mload(0x840), shl(32, mload(0x860)))
                d2 := or(mload(0x880), shl(32, mload(0x8a0)))
                d3 := or(mload(0x8c0), shl(32, mload(0x8e0)))
            }

            // The message at 0xa00: the part's number, then what it commits; its digest's bytes at 0x2000 + 32 i.
            let m := 0xa00
            // Operation (1): its number, the public words, the first link.
            mstore(m, shl(192, 0x0100000000000000))
            calldatacopy(add(m, 8), publicWords.offset, 216)
            calldatacopy(add(m, 224), links.offset, 32)
            let d0, d1, d2, d3 := blake2s(m, 256)
            function out(at, x0, x1, x2, x3) {
                function le(v) -> y {
                    y := or(shr(8, and(v, 0xff00ff00ff00ff00)), shl(8, and(v, 0x00ff00ff00ff00ff)))
                    y := or(shr(16, and(y, 0xffff0000ffff0000)), shl(16, and(y, 0x0000ffff0000ffff)))
                    y := or(shr(32, y), and(shl(32, y), 0xffffffff00000000))
                }
                mstore(at, or(or(shl(192, le(x0)), shl(128, le(x1))), or(shl(64, le(x2)), le(x3))))
            }
            out(0x2000, d0, d1, d2, d3)
            // Signature (2): its number, both links.
            mstore(m, shl(192, 0x0200000000000000))
            calldatacopy(add(m, 8), links.offset, 64)
            d0, d1, d2, d3 := blake2s(m, 72)
            out(0x2020, d0, d1, d2, d3)
            // Circuits (3): its number, the second link.
            mstore(m, shl(192, 0x0300000000000000))
            calldatacopy(add(m, 8), add(links.offset, 32), 32)
            d0, d1, d2, d3 := blake2s(m, 40)
            out(0x2040, d0, d1, d2, d3)
            hash_ := keccak256(0x2000, 96)
        }
    }

    /// Settle batch `index` of a run.
    /// @param batch The batch's words (`Batch::to_words`), 8 bytes each, little-endian.
    /// @param rows The words of its rows' hint, after their number: the rows, then the siblings.
    function settle(bytes32 run, uint256 index, bytes calldata batch, bytes calldata rows) external {
        require(check.batchHash(run, index) == keccak256(batch), "not this run's batch");
        require(!settled[run][index], "settled already");
        _settle(batch, rows);
        settled[run][index] = true;
        settledCount[run] += 1;
        _finish(run);
    }

    /// Settle several batches of a run in one call. A batch settled already, by this call or another, is passed over,
    /// so that settling one of them first cannot make the call fail.
    function settleMany(bytes32 run, uint256[] calldata indices, bytes[] calldata batches, bytes[] calldata rows)
        external
    {
        require(indices.length == batches.length && indices.length == rows.length, "one batch and rows per index");
        uint256 count;
        for (uint256 i = 0; i < indices.length; i++) {
            if (settled[run][indices[i]]) {
                continue;
            }
            require(check.batchHash(run, indices[i]) == keccak256(batches[i]), "not this run's batch");
            _settle(batches[i], rows[i]);
            settled[run][indices[i]] = true;
            count += 1;
        }
        settledCount[run] += count;
        _finish(run);
    }

    /// Mark the run's outputs verified once its checks are done and every batch is settled.
    function finish(bytes32 run) external {
        _finish(run);
    }

    function _finish(bytes32 run) private {
        if (check.done(run) && settledCount[run] == check.batchCount(run)) {
            bytes32 outputs = check.outputsOf(run);
            if (!verified[outputs]) {
                verified[outputs] = true;
                emit Verified(run, outputs);
            }
        }
    }

    function _settle(bytes calldata batch, bytes calldata rows) private pure {
        assembly {
            // ---- Memory: 0x80 the batch's fields, 0x200 the sorted queries, then the levels' nodes, then scratch.
            function fail(code) {
                mstore(0, code)
                revert(0, 32)
            }
            // ---- Words.
            function swap64(x) -> y {
                y := or(shr(8, and(x, 0xff00ff00ff00ff00)), shl(8, and(x, 0x00ff00ff00ff00ff)))
                y := or(shr(16, and(y, 0xffff0000ffff0000)), shl(16, and(y, 0x0000ffff0000ffff)))
                y := or(shr(32, y), and(shl(32, y), 0xffffffff00000000))
            }
            // Each 8-byte lane of a word, its bytes reversed.
            function swapLanes(x) -> y {
                y := or(
                    shr(8, and(x, 0xff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00)),
                    shl(8, and(x, 0x00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff))
                )
                y := or(
                    shr(16, and(y, 0xffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000)),
                    shl(16, and(y, 0x0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff))
                )
                y := or(
                    shr(32, and(y, 0xffffffff00000000ffffffff00000000ffffffff00000000ffffffff00000000)),
                    shl(32, and(y, 0x00000000ffffffff00000000ffffffff00000000ffffffff00000000ffffffff))
                )
            }
            // The word at calldata `p`.
            function w64(p) -> v {
                v := swap64(shr(192, calldataload(p)))
            }
            // The element of the three words at calldata `p`.
            function eAt(p) -> e {
                let x := swapLanes(calldataload(p))
                let w := 0xffffffffffffffff
                e := or(or(shr(192, x), shl(64, and(shr(128, x), w))), shl(128, and(shr(64, x), w)))
            }
            // The root of the four words at calldata `p`.
            function rootAt(p) -> r {
                let x := swapLanes(calldataload(p))
                let w := 0xffffffffffffffff
                r := or(or(shr(192, x), shl(64, and(shr(128, x), w))), or(shl(128, and(shr(64, x), w)), shl(192, x)))
            }

            // ---- GF(2^64) and its cubic extension.
            // The carry-less product of x and y, two 128-bit lanes each, modulo 2^256, by classes modulo five.
            function cl(x, y) -> z {
                let m0 := 0x8421084210842108421084210842108421084210842108421084210842108421
                let m1 := 0x842108421084210842108421084210842108421084210842108421084210842
                let m2 := 0x1084210842108421084210842108421084210842108421084210842108421084
                let m3 := 0x2108421084210842108421084210842108421084210842108421084210842108
                let m4 := 0x4210842108421084210842108421084210842108421084210842108421084210
                let x0 := and(x, m0)
                let x1 := and(x, m1)
                let x2 := and(x, m2)
                let x3 := and(x, m3)
                let x4 := and(x, m4)
                let y0 := and(y, m0)
                let y1 := and(y, m1)
                let y2 := and(y, m2)
                let y3 := and(y, m3)
                y := and(y, m4)
                z := and(xor(xor(xor(xor(mul(x0, y0), mul(x1, y)), mul(x2, y3)), mul(x3, y2)), mul(x4, y1)), m0)
                z := or(z, and(xor(xor(xor(xor(mul(x0, y1), mul(x1, y0)), mul(x2, y)), mul(x3, y3)), mul(x4, y2)), m1))
                z := or(z, and(xor(xor(xor(xor(mul(x0, y2), mul(x1, y1)), mul(x2, y0)), mul(x3, y)), mul(x4, y3)), m2))
                z := or(z, and(xor(xor(xor(xor(mul(x0, y3), mul(x1, y2)), mul(x2, y1)), mul(x3, y0)), mul(x4, y)), m3))
                z := or(z, and(xor(xor(xor(xor(mul(x0, y), mul(x1, y3)), mul(x2, y2)), mul(x3, y1)), mul(x4, y0)), m4))
            }
            // The carry-less product of x by a word y.
            function clw(x, y) -> z {
                let x0 := and(x, 0x8421084210842108421084210842108421084210842108421084210842108421)
                let x1 := and(x, 0x842108421084210842108421084210842108421084210842108421084210842)
                let x2 := and(x, 0x1084210842108421084210842108421084210842108421084210842108421084)
                let x3 := and(x, 0x2108421084210842108421084210842108421084210842108421084210842108)
                let x4 := and(x, 0x4210842108421084210842108421084210842108421084210842108421084210)
                let y0 := and(y, 0x1084210842108421)
                let y1 := and(y, 0x2108421084210842)
                let y2 := and(y, 0x4210842108421084)
                let y3 := and(y, 0x8421084210842108)
                y := and(y, 0x842108421084210)
                z := and(xor(xor(xor(xor(mul(x0, y0), mul(x1, y)), mul(x2, y3)), mul(x3, y2)), mul(x4, y1)), 0x8421084210842108421084210842108421084210842108421084210842108421)
                z := or(z, and(xor(xor(xor(xor(mul(x0, y1), mul(x1, y0)), mul(x2, y)), mul(x3, y3)), mul(x4, y2)), 0x842108421084210842108421084210842108421084210842108421084210842))
                z := or(z, and(xor(xor(xor(xor(mul(x0, y2), mul(x1, y1)), mul(x2, y0)), mul(x3, y)), mul(x4, y3)), 0x1084210842108421084210842108421084210842108421084210842108421084))
                z := or(z, and(xor(xor(xor(xor(mul(x0, y3), mul(x1, y2)), mul(x2, y1)), mul(x3, y0)), mul(x4, y)), 0x2108421084210842108421084210842108421084210842108421084210842108))
                z := or(z, and(xor(xor(xor(xor(mul(x0, y), mul(x1, y3)), mul(x2, y2)), mul(x3, y1)), mul(x4, y0)), 0x4210842108421084210842108421084210842108421084210842108421084210))
            }
            // Two 128-bit lanes reduced modulo x^64 + x^4 + x^3 + x + 1, each left in its low half.
            function reduce2(p) -> r {
                let lw := 0x0000000000000000ffffffffffffffff0000000000000000ffffffffffffffff
                let h := and(shr(64, p), lw)
                let f := xor(xor(h, shl(1, h)), xor(shl(3, h), shl(4, h)))
                let g := and(shr(64, f), lw)
                r := and(xor(p, xor(f, xor(xor(g, shl(1, g)), xor(shl(3, g), shl(4, g))))), lw)
            }
            // One lane, a product below 2^127, reduced.
            function reduce1(p) -> r {
                let h := shr(64, p)
                let f := xor(xor(h, shl(1, h)), xor(shl(3, h), shl(4, h)))
                let g := shr(64, f)
                r := and(xor(p, xor(f, xor(xor(g, shl(1, g)), xor(shl(3, g), shl(4, g))))), 0xffffffffffffffff)
            }
            // Bit i of each 64-bit lane to bit 2i of its 128-bit lane.
            function spread(x) -> z {
                z := and(or(x, shl(32, x)), 0x00000000ffffffff00000000ffffffff00000000ffffffff00000000ffffffff)
                z := and(or(z, shl(16, z)), 0x0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff0000ffff)
                z := and(or(z, shl(8, z)), 0x00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff)
                z := and(or(z, shl(4, z)), 0x0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f)
                z := and(or(z, shl(2, z)), 0x3333333333333333333333333333333333333333333333333333333333333333)
                z := and(or(z, shl(1, z)), 0x5555555555555555555555555555555555555555555555555555555555555555)
            }
            function gmul(a, b) -> r {
                r := reduce1(clw(a, b))
            }
            function gsq(a) -> r {
                r := reduce1(spread(a))
            }
            // a^(2^n) in GF(2^64).
            function gsqn(a, n) -> r {
                r := a
                for {} n { n := sub(n, 1) } {
                    r := gsq(r)
                }
            }
            // a^(2^64 - 2), zero for zero: a_k = a^(2^k - 1) along 1, 2, 3, 6, 7, 14, 15, 30, 31, 62, 63.
            function ginv(a) -> r {
                let t := gmul(gsq(a), a)
                t := gmul(gsq(t), a)
                t := gmul(gsqn(t, 3), t)
                t := gmul(gsq(t), a)
                t := gmul(gsqn(t, 7), t)
                t := gmul(gsq(t), a)
                t := gmul(gsqn(t, 15), t)
                t := gmul(gsq(t), a)
                t := gmul(gsqn(t, 31), t)
                t := gmul(gsq(t), a)
                r := gsq(t)
            }
            function fmul(a, b) -> r {
                let w := 0xffffffffffffffff
                let a0 := and(a, w)
                let a1 := and(shr(64, a), w)
                let a2 := shr(128, a)
                let b0 := and(b, w)
                let b1 := and(shr(64, b), w)
                let b2 := shr(128, b)
                let low := cl(or(a0, shl(128, a1)), or(b0, shl(128, b1)))
                let high := cl(or(a2, shl(128, a1)), or(b2, shl(128, b1)))
                let sum := cl(xor(xor(a0, a1), a2), xor(xor(b0, b1), b2))
                let t := xor(low, high)
                let q := 0xffffffffffffffffffffffffffffffff
                let c3 := shr(128, high)
                let c4 := and(high, q)
                let r01 := xor(low, xor(c3, shl(128, xor(c3, c4))))
                let r2 := xor(and(xor(sum, xor(t, shr(128, t))), q), c4)
                r01 := reduce2(r01)
                r2 := reduce1(r2)
                r := or(or(and(r01, w), shr(64, and(r01, not(q)))), shl(128, r2))
            }
            function fmulw(a, k) -> r {
                let w := 0xffffffffffffffff
                let p01 := reduce2(clw(or(and(a, w), shl(128, and(shr(64, a), w))), k))
                let p2 := reduce1(clw(shr(128, a), k))
                r := or(or(and(p01, w), shr(64, and(p01, not(0xffffffffffffffffffffffffffffffff)))), shl(128, p2))
            }
            function fsq(a) -> r {
                let w := 0xffffffffffffffff
                let s02 := spread(or(and(a, w), shl(128, shr(128, a))))
                let s1 := spread(and(shr(64, a), w))
                let q := 0xffffffffffffffffffffffffffffffff
                let c2s := shr(128, s02)
                let r01 := reduce2(xor(and(s02, q), shl(128, c2s)))
                let r2 := reduce1(xor(s1, c2s))
                r := or(or(and(r01, w), shr(64, and(r01, not(q)))), shl(128, r2))
            }
            // a^(2^64): (c0, c2, c1 + c2).
            function frob(a) -> r {
                let w := 0xffffffffffffffff
                let c1 := and(shr(64, a), w)
                let c2 := shr(128, a)
                r := or(or(and(a, w), shl(64, c2)), shl(128, xor(c1, c2)))
            }
            // a^(2^128): (c0, c1 + c2, c1).
            function frob2(a) -> r {
                let w := 0xffffffffffffffff
                let c1 := and(shr(64, a), w)
                let c2 := shr(128, a)
                r := or(or(and(a, w), shl(64, xor(c1, c2))), shl(128, c1))
            }
            // 1 / a by the norm: m = frob(a) frob2(a), a m in GF(2^64). Zero for zero.
            function finv(a) -> r {
                let m := fmul(frob(a), frob2(a))
                let n := fmul(a, m)
                r := fmulw(m, ginv(and(n, 0xffffffffffffffff)))
            }


            // ---- The batch's fields in memory: 0x80 depth, 0xa0 lanes, 0xc0 leaf, 0xe0 queries, 0x100 point length,
            // 0x120 challenge, 0x140 sum, 0x160 point, 0x180 queries' place, 0x1a0 row words, 0x1c0 leaf words,
            // 0x1e0 distinct queries, 0x200 rows' place, 0x220 siblings' place, 0x240 their end, 0x260 columns.
            // 0x400 the sorted queries, then the nodes, then scratch.
            function fields(b, len, rowsOffset, rowsLength) {
                let depth := w64(add(b, 32))
                let lanes := w64(add(b, 40))
                let leaf := w64(add(b, 48))
                let nq := w64(add(b, 56))
                let np := w64(add(b, 64))
                if or(or(gt(depth, 64), gt(lanes, 0xffff)), or(gt(leaf, 0xffff), or(gt(nq, 0xffff), gt(np, 64)))) {
                    fail(1)
                }
                if iszero(eq(len, mul(8, add(add(16, mul(3, np)), nq)))) {
                    fail(1)
                }
                if iszero(eq(w64(add(b, 72)), 1)) {
                    fail(1)
                }
                mstore(0x80, depth)
                mstore(0xa0, lanes)
                mstore(0xc0, leaf)
                mstore(0xe0, nq)
                mstore(0x100, np)
                mstore(0x120, eAt(add(b, 80)))
                mstore(0x140, eAt(add(b, 104)))
                mstore(0x160, add(b, 128))
                mstore(0x180, add(add(b, 128), mul(24, np)))
                // A row: `lanes` committed words of a leaf of `leaf`, or `leaf` elements of three words.
                let rowWords := lanes
                let leafWords := leaf
                let cols := lanes
                if iszero(lanes) {
                    rowWords := mul(3, leaf)
                    leafWords := rowWords
                    cols := leaf
                }
                if or(iszero(nq), or(iszero(rowWords), gt(rowWords, leafWords))) {
                    fail(1)
                }
                mstore(0x1a0, rowWords)
                mstore(0x1c0, leafWords)
                mstore(0x260, cols)
                mstore(0x200, rowsOffset)
                mstore(0x240, add(rowsOffset, rowsLength))
            }
            // The distinct queries, ascending, at 0x400: an insertion sort, then the repeats dropped.
            function sortQueries() -> n {
                let sorted := 0x400
                let nq := mload(0xe0)
                let depth := mload(0x80)
                let at := mload(0x180)
                for { let i := 0 } lt(i, nq) { i := add(i, 1) } {
                    let q := w64(add(at, mul(8, i)))
                    if shr(depth, q) {
                        fail(2)
                    }
                    let j := n
                    for {} j {} {
                        let prev := mload(add(sorted, mul(32, sub(j, 1))))
                        if iszero(gt(prev, q)) {
                            break
                        }
                        mstore(add(sorted, mul(32, j)), prev)
                        j := sub(j, 1)
                    }
                    mstore(add(sorted, mul(32, j)), q)
                    n := add(n, 1)
                }
                let k := 0
                for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                    let q := mload(add(sorted, mul(32, i)))
                    if or(iszero(k), iszero(eq(q, mload(add(sorted, mul(32, sub(k, 1))))))) {
                        mstore(add(sorted, mul(32, k)), q)
                        k := add(k, 1)
                    }
                }
                n := k
            }
            // One level's fold: each node with its pair, or with the next sibling. The nodes left, and the next sibling.
            function fold(nodes, n, next, end, scratch) -> written, nextOut {
                let read := 0
                for {} lt(read, n) {} {
                    let position := mload(add(nodes, mul(64, read)))
                    let node := mload(add(add(nodes, mul(64, read)), 32))
                    read := add(read, 1)
                    let sibling := 0
                    let paired := 0
                    if lt(read, n) {
                        paired := eq(mload(add(nodes, mul(64, read))), xor(position, 1))
                    }
                    switch paired
                    case 1 {
                        sibling := mload(add(add(nodes, mul(64, read)), 32))
                        read := add(read, 1)
                    }
                    default {
                        if iszero(lt(next, end)) {
                            fail(4)
                        }
                        sibling := calldataload(next)
                        next := add(next, 32)
                    }
                    mstore8(scratch, 0x11)
                    switch and(position, 1)
                    case 0 {
                        mstore(add(scratch, 1), node)
                        mstore(add(scratch, 33), sibling)
                    }
                    default {
                        mstore(add(scratch, 1), sibling)
                        mstore(add(scratch, 33), node)
                    }
                    mstore(add(nodes, mul(64, written)), shr(1, position))
                    mstore(add(add(nodes, mul(64, written)), 32), keccak256(scratch, 65))
                    written := add(written, 1)
                }
                nextOut := next
            }
            // The rows under the root: leaves from the rows, then every level, nothing left over.
            function merkle(n, root) -> scratch {
                let rowBytes := mul(8, mload(0x1a0))
                let rowsAt := mload(0x200)
                let siblingsAt := add(rowsAt, mul(n, rowBytes))
                let end := mload(0x240)
                if gt(siblingsAt, end) {
                    fail(3)
                }
                if mod(sub(end, siblingsAt), 32) {
                    fail(3)
                }
                let nodes := add(0x400, mul(32, add(mload(0xe0), 1)))
                scratch := add(nodes, mul(64, add(n, 1)))
                let zeros := mul(8, sub(mload(0x1c0), mload(0x1a0)))
                for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                    mstore8(scratch, 0x10)
                    calldatacopy(add(scratch, 1), calldatasize(), zeros)
                    calldatacopy(add(add(scratch, 1), zeros), add(rowsAt, mul(i, rowBytes)), rowBytes)
                    mstore(add(nodes, mul(64, i)), mload(add(0x400, mul(32, i))))
                    mstore(add(add(nodes, mul(64, i)), 32), keccak256(scratch, add(add(1, zeros), rowBytes)))
                }
                let next := siblingsAt
                let depth := mload(0x80)
                for { let level := 0 } lt(level, depth) { level := add(level, 1) } {
                    n, next := fold(nodes, n, next, end, scratch)
                }
                // Exactly the root, and no sibling left over.
                if or(iszero(eq(next, end)), iszero(eq(mload(add(nodes, 32)), root))) {
                    fail(5)
                }
            }
            // eq(point, l) for the first `cols` vertices, lowest coordinate first, at `eqt`.
            function eqTable(eqt) {
                let cols := mload(0x260)
                let np := mload(0x100)
                let pointAt := mload(0x160)
                mstore(eqt, 1)
                let len := 1
                for { let i := 0 } lt(i, np) { i := add(i, 1) } {
                    let r := eAt(add(pointAt, mul(24, i)))
                    let need := shl(add(i, 1), 1)
                    if gt(need, cols) {
                        need := cols
                    }
                    let highs := 0
                    if gt(need, len) {
                        highs := sub(need, len)
                    }
                    for { let x := 0 } lt(x, len) { x := add(x, 1) } {
                        let t := mload(add(eqt, mul(32, x)))
                        let hi := fmul(t, r)
                        if lt(x, highs) {
                            mstore(add(eqt, mul(32, add(len, x))), hi)
                        }
                        mstore(add(eqt, mul(32, x)), xor(t, hi))
                    }
                    len := add(len, highs)
                }
                if lt(len, cols) {
                    fail(6)
                }
            }
            // A query's row: its place among the `n` distinct queries.
            function rowOf(q, n) -> p {
                let lo := 0
                let hi := n
                for {} lt(lo, hi) {} {
                    let mid := shr(1, add(lo, hi))
                    switch lt(mload(add(0x400, mul(32, mid))), q)
                    case 1 {
                        lo := add(mid, 1)
                    }
                    default {
                        hi := mid
                    }
                }
                p := add(mload(0x200), mul(lo, mul(8, mload(0x1a0))))
            }
            // The rows' weighted sum, the queries' weights the powers of the challenge.
            function rowSum(eqt, n) -> acc {
                let cols := mload(0x260)
                let nq := mload(0xe0)
                let queriesAt := mload(0x180)
                let challenge := mload(0x120)
                let w := 1
                switch mload(0xa0)
                case 0 {
                    // Rows of elements: sum_l eq_l sum_i w_i row_i[l].
                    let column := add(eqt, mul(32, cols))
                    for { let l := 0 } lt(l, cols) { l := add(l, 1) } {
                        mstore(add(column, mul(32, l)), 0)
                    }
                    for { let i := 0 } lt(i, nq) { i := add(i, 1) } {
                        let row := rowOf(w64(add(queriesAt, mul(8, i))), n)
                        for { let l := 0 } lt(l, cols) { l := add(l, 1) } {
                            let at := add(column, mul(32, l))
                            mstore(at, xor(mload(at), fmul(w, eAt(add(row, mul(24, l))))))
                        }
                        w := fmul(w, challenge)
                    }
                    for { let l := 0 } lt(l, cols) { l := add(l, 1) } {
                        acc := xor(acc, fmul(mload(add(eqt, mul(32, l))), mload(add(column, mul(32, l)))))
                    }
                }
                default {
                    // Rows of words, read last word first: sum_i w_i sum_l eq_l row_i[cols - 1 - l].
                    for { let i := 0 } lt(i, nq) { i := add(i, 1) } {
                        let row := rowOf(w64(add(queriesAt, mul(8, i))), n)
                        let inner := 0
                        for { let l := 0 } lt(l, cols) { l := add(l, 1) } {
                            inner := xor(inner, fmulw(mload(add(eqt, mul(32, l))), w64(add(row, mul(8, sub(sub(cols, 1), l))))))
                        }
                        acc := xor(acc, fmul(w, inner))
                        w := fmul(w, challenge)
                    }
                }
            }

            fields(batch.offset, batch.length, rows.offset, rows.length)
            let n := sortQueries()
            let scratch := merkle(n, calldataload(batch.offset))
            eqTable(scratch)
            if iszero(eq(rowSum(scratch, n), mload(0x140))) {
                fail(7)
            }
        }
    }
}
