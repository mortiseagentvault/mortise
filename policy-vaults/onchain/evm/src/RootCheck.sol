// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Runs a tree root's checks, recorded as code by leanVM (`RootKey::program`, `RootProgram::bytecode`), over a
/// root's and an opening's words up to their first hint, at the sums claimed for their batches, one segment of the
/// code per call.
/// @dev Each call is `Bytecode::run_segment`, op for op. A segment starts from the snapshot the last one left, whose hash
/// the contract kept, and reads exactly the message words and sums it takes. Each register is one word; an element is
/// `c0 | c1 << 64 | c2 << 128` of GF(2^64)[y] / (y^3 + y + 1), GF(2^64) being GF(2)[x] / (x^64 + x^4 + x^3 + x + 1). The
/// proof's words are 8 bytes, little-endian, as its transcript absorbs them. The batches the code leaves are kept by the
/// hash of their words, for later calls to settle from their rows. A sender's runs are his own.
contract RootCheck {
    /// The contracts holding the code, each a zero byte then its part.
    address[] public chunks;
    /// Where each segment starts in the code, and where the last ends.
    uint256[] public starts;
    /// The hash of the snapshot a run's next segment starts from.
    mapping(bytes32 => bytes32) public state;
    /// A run's next segment, one past the first; the segments' count once it is done.
    mapping(bytes32 => uint256) public nextSegment;
    /// The batches a run has left.
    mapping(bytes32 => uint256) public batchCount;
    /// Each batch a run left, the hash of its words' bytes.
    mapping(bytes32 => mapping(uint256 => bytes32)) public batchHash;
    /// The outputs a run's root states, the hash of their words' bytes.
    mapping(bytes32 => bytes32) public outputsOf;

    /// The registers the code needs.
    uint256 public immutable registers;
    /// The statement's words.
    uint256 public immutable statement;
    /// The values the opening starts with.
    uint256 public immutable values;
    /// What the contract was deployed with: keccak of the code's keccak, then the registers, the statement's words, the
    /// values and the segments' starts, each a 32-byte word (`Bytecode::deployment_hash`). The code holds the key's
    /// constants (its setup's root and its sessions), so this one hash names the key and every number the code runs with.
    bytes32 public immutable deploymentHash;

    /// @param deploymentHash_ The hash the code and these numbers must have, as `evm.rs` writes it for the key.
    constructor(
        address[] memory chunks_,
        uint256[] memory starts_,
        uint256 registers_,
        uint256 statement_,
        uint256 values_,
        bytes32 deploymentHash_
    ) {
        require(starts_.length >= 2 && starts_[0] == 0, "the segments' starts are malformed");
        uint256 last = starts_.length - 1;
        for (uint256 i = 1; i <= last; i++) {
            require(starts_[i] > starts_[i - 1], "the segments' starts are malformed");
        }
        require(registers_ > 0 && registers_ <= 1 << 16, "the register count is malformed");
        // The code from its chunks, each a zero byte then its part, in memory past the free pointer for the hash alone.
        bool wellFormed = true;
        bytes32 hash_;
        uint256 total;
        assembly ("memory-safe") {
            let code := mload(0x40)
            let n := mload(chunks_)
            for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                let chunk := mload(add(chunks_, add(32, shl(5, i))))
                let size := extcodesize(chunk)
                mstore(0, not(0))
                extcodecopy(chunk, 0, 0, 1)
                switch and(gt(size, 1), iszero(byte(0, mload(0))))
                case 0 {
                    wellFormed := 0
                }
                default {
                    extcodecopy(chunk, add(code, total), 1, sub(size, 1))
                    total := add(total, sub(size, 1))
                }
            }
            hash_ := keccak256(code, total)
        }
        require(wellFormed, "a chunk is not a zero byte then code");
        require(total == starts_[last], "the chunks are not the segments' code");
        require(
            keccak256(abi.encodePacked(hash_, registers_, statement_, values_, starts_)) == deploymentHash_,
            "the deployment is not the key's"
        );
        chunks = chunks_;
        starts = starts_;
        registers = registers_;
        statement = statement_;
        values = values_;
        deploymentHash = deploymentHash_;
    }

    /// The run of a sender whose first call took words of this hash.
    function runOf(address sender, bytes32 firstHash) public pure returns (bytes32) {
        return keccak256(abi.encode(sender, firstHash));
    }

    /// Run the first segment.
    /// @param first Words of 8 bytes, little-endian: the outputs' count and words, the statement's words, the values the
    /// opening starts with.
    /// @param messages The message words the segment reads, the root's stream's length first.
    /// @param sums The sums its batches take, three words each.
    function start(bytes calldata first, bytes calldata messages, bytes calldata sums) external returns (bytes32 run) {
        run = runOf(msg.sender, keccak256(first));
        require(nextSegment[run] == 0, "a run of these words is under way");
        uint256 outputs = _word(first, 0);
        if (first.length != 8 + 32 * outputs + 24 * statement + 24 * values) {
            revert("the first words are malformed");
        }
        outputsOf[run] = keccak256(first[8:8 + 32 * outputs]);
        _run(0, run, true, first, messages, sums, msg.data[0:0]);
    }

    /// Run the next segment, from the snapshot the last one left.
    function step(bytes32 firstHash, bytes calldata snapshot, bytes calldata messages, bytes calldata sums) external {
        bytes32 run = runOf(msg.sender, firstHash);
        uint256 index = nextSegment[run];
        require(index > 0 && index < starts.length - 1, "no segment of this run is next");
        require(keccak256(snapshot) == state[run], "the snapshot is not the last segment's");
        _run(index, run, false, msg.data[0:0], messages, sums, snapshot);
    }

    /// Whether a run checked every message, and the batches it left are all it needs settled.
    function done(bytes32 run) external view returns (bool) {
        return nextSegment[run] == starts.length - 1;
    }

    function _word(bytes calldata data, uint256 i) private pure returns (uint256 v) {
        assembly {
            let x := shr(192, calldataload(add(data.offset, mul(8, i))))
            x := or(shr(8, and(x, 0xff00ff00ff00ff00)), shl(8, and(x, 0x00ff00ff00ff00ff)))
            x := or(shr(16, and(x, 0xffff0000ffff0000)), shl(16, and(x, 0x0000ffff0000ffff)))
            v := or(shr(32, x), and(shl(32, x), 0xffffffff00000000))
        }
        if (v > 1 << 32) {
            revert("the first words are malformed");
        }
    }

    function _run(
        uint256 index,
        bytes32 session,
        bool isFirst,
        bytes calldata first,
        bytes calldata messages,
        bytes calldata sums,
        bytes calldata snapshot
    ) private {
        uint256 nRegs = registers;
        uint256 nStatement = statement;
        uint256 segments = starts.length - 1;
        uint256 codeFrom = starts[index];
        uint256 codeTo = starts[index + 1];
        uint256 chunksSlot;
        assembly {
            chunksSlot := chunks.slot
        }
        assembly {
            // ---- Memory: state slots, then registers, the segment's code, the absorb run, a batch's words, scratch.
            // 0x80 cv, 0xa0 output block, 0xc0 previous, 0xe0 squeezed, 0x100 run length (0: none),
            // 0x120 messages cursor, 0x140 messages end, 0x160 messages the stream has left,
            // 0x180 sums cursor, 0x1a0 sums end, 0x1c0 batches left so far, 0x1e0 statement words, 0x200 first call,
            // 0x220 the opening's values, 0x260 outputs, 0x280 outputs count, 0x2a0 snapshot, 0x2c0 its length,
            // 0x2e0 the run, 0x300 the snapshot left, 0x320 op offset, 0x340 code base, 0x360 run base,
            // 0x380 batch base, 0x3a0 scratch base, 0x3e0 code length.
            // 0x400 BLAKE2s v, 0x600 m, 0x800 h, 0x900 block. Scratch is the top of memory, which one op at a time
            // takes: inverses' prefix products, a proof-of-work block, the snapshot saved, the outputs' message.
            function fail(code) {
                mstore(0, code)
                mstore(0x20, mload(0x320))
                revert(0, 0x40)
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

            // ---- The Keccak duplex: absorb runs and output blocks, as the proof's transcript runs it.
            function openRun() {
                let squeezed := mload(0xe0)
                if squeezed {
                    mstore(0xc0, squeezed)
                    mstore(0xe0, 0)
                }
                if iszero(mload(0x100)) {
                    let run := mload(0x360)
                    mstore8(run, 0x02)
                    mstore(add(run, 1), mload(0x80))
                    mstore(add(run, 33), shl(192, swap64(mload(0xc0))))
                    mstore(0xc0, 0)
                    mstore(0x100, 41)
                }
            }
            // Absorb `len` bytes at calldata `p`.
            function absorbCd(p, len) {
                openRun()
                let n := mload(0x100)
                calldatacopy(add(mload(0x360), n), p, len)
                mstore(0x100, add(n, len))
            }
            // Absorb a word's 8 bytes.
            function absorbWord(v) {
                openRun()
                let n := mload(0x100)
                mstore(add(mload(0x360), n), shl(192, swap64(v)))
                mstore(0x100, add(n, 8))
            }
            // Absorb 8 bytes as they are, the top of `x`.
            function absorbBytes(x) {
                openRun()
                let n := mload(0x100)
                mstore(add(mload(0x360), n), x)
                mstore(0x100, add(n, 8))
            }
            function squeeze() -> v {
                let n := mload(0x100)
                if n {
                    mstore(0x80, keccak256(mload(0x360), n))
                    mstore(0x100, 0)
                }
                let squeezed := mload(0xe0)
                let offset := mod(squeezed, 32)
                if iszero(offset) {
                    mstore8(0, 0x06)
                    mstore(1, mload(0x80))
                    mstore(33, shl(192, swap64(div(squeezed, 32))))
                    mstore(0xa0, keccak256(0, 41))
                }
                mstore(0xe0, add(squeezed, 8))
                v := swap64(and(shr(sub(192, mul(8, offset)), mload(0xa0)), 0xffffffffffffffff))
            }
            // The next message's `n` words: their calldata place, absorbed, as many fewer left in the stream.
            function message(n) -> p {
                p := mload(0x120)
                let next := add(p, mul(8, n))
                if or(gt(next, mload(0x140)), lt(mload(0x160), n)) {
                    fail(1)
                }
                absorbCd(p, mul(8, n))
                mstore(0x120, next)
                mstore(0x160, sub(mload(0x160), n))
            }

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

            // ---- Ops too long for the main loop's stack.
            // A register's place.
            function reg(i) -> p {
                p := add(0x2000, shl(5, i))
            }
            // The register named by the two bytes at `p`.
            function regAt(p) -> r {
                r := add(0x2000, shl(5, shr(240, mload(p))))
            }
            function advance(p, end, words) -> next {
                next := add(p, mul(8, words))
                if gt(next, end) {
                    fail(1)
                }
            }
            // A word into a batch's words, little-endian.
            function put(d, v) -> next {
                mstore(d, shl(192, swap64(v)))
                next := add(d, 8)
            }
            function putE(d, e) -> next {
                let w := 0xffffffffffffffff
                next := put(put(put(d, and(e, w)), and(shr(64, e), w)), shr(128, e))
            }
            // 1 / x for each x, zero for zero: one inversion, the prefix products in scratch.
            function opInverses(at_) -> next {
                let scratch := mload(0x3a0)
                let n := shr(240, mload(add(at_, 1)))
                let outs := add(at_, 3)
                let ins := add(outs, mul(2, n))
                let acc := 1
                for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                    mstore(add(scratch, shl(5, i)), acc)
                    let x := mload(regAt(add(ins, mul(2, i))))
                    if x {
                        acc := fmul(acc, x)
                    }
                }
                let inv := finv(acc)
                for { let i := n } i {} {
                    i := sub(i, 1)
                    let x := mload(regAt(add(ins, mul(2, i))))
                    let out := regAt(add(outs, mul(2, i)))
                    switch x
                    case 0 {
                        mstore(out, 0)
                    }
                    default {
                        mstore(out, fmul(inv, mload(add(scratch, shl(5, i)))))
                        inv := fmul(inv, x)
                    }
                }
                next := add(ins, mul(2, n))
            }
            // A proof-of-work trial: four squeezed words, the nonce, then BLAKE2s of the block.
            function opPow(bits) {
                let c := 0
                for { let i := 0 } lt(i, 4) { i := add(i, 1) } {
                    c := or(c, shl(sub(192, mul(64, i)), swap64(squeeze())))
                }
                let nonce := message(1)
                let b := mload(0x3a0)
                mstore(b, c)
                mstore(add(b, 32), and(calldataload(nonce), not(0xffffffffffffffffffffffffffffffffffffffffffffffff)))
                mstore(add(b, 56), shl(192, 0x46532d504f572d31))
                let d0, d1, d2, d3 := blake2s(b, 64)
                if iszero(lt(d0, shl(sub(64, bits), 1))) {
                    fail(3)
                }
            }
            // Queries: each challenge's depth-bit chunks, lowest first, then each index's stratum.
            function opQueries(at_, word) -> next {
                let depth := byte(1, word)
                let n := and(shr(224, word), 0xffff)
                let outs := add(at_, 4)
                let per := div(192, depth)
                let mask := sub(shl(depth, 1), 1)
                let i := 0
                for {} lt(i, n) {} {
                    let c0 := squeeze()
                    let c1 := squeeze()
                    let v := or(or(c0, shl(64, c1)), shl(128, squeeze()))
                    for { let j := 0 } and(lt(j, per), lt(i, n)) { j := add(j, 1) } {
                        mstore(regAt(add(outs, mul(2, i))), and(shr(mul(j, depth), v), mask))
                        i := add(i, 1)
                    }
                }
                i := 0
                for { let g := 16 } g {} {
                    g := sub(g, 1)
                    if and(shr(g, n), 1) {
                        let bits := g
                        if gt(bits, depth) {
                            bits := depth
                        }
                        let low := sub(depth, bits)
                        for { let j := 0 } lt(j, shl(g, 1)) { j := add(j, 1) } {
                            let at := regAt(add(outs, mul(2, i)))
                            let stratum := and(j, sub(shl(bits, 1), 1))
                            mstore(at, or(and(mload(at), sub(shl(low, 1), 1)), shl(low, stratum)))
                            i := add(i, 1)
                        }
                    }
                }
                next := add(outs, mul(2, n))
            }
            // A batch: its words, little-endian, into the batches' hash, its sum the next claimed.
            function opBatch(at_, word) -> next {
                let lanes := shr(240, mload(add(at_, 6)))
                let leaf := shr(240, mload(add(at_, 8)))
                let nq := shr(240, mload(add(at_, 10)))
                let np := shr(240, mload(add(at_, 12)))
                let challenge := 1
                if byte(14, word) {
                    challenge := mload(regAt(add(at_, 15)))
                }
                let sp := mload(0x180)
                if gt(add(sp, 24), mload(0x1a0)) {
                    fail(4)
                }
                let sum := eAt(sp)
                mstore(0x180, add(sp, 24))
                let d := mload(0x380)
                let root := mload(regAt(add(at_, 3)))
                let w := 0xffffffffffffffff
                let q := d
                q := put(q, and(root, w))
                q := put(q, and(shr(64, root), w))
                q := put(q, and(shr(128, root), w))
                q := put(q, shr(192, root))
                q := put(q, byte(5, word))
                q := put(q, lanes)
                q := put(q, leaf)
                q := put(q, nq)
                q := put(q, np)
                q := put(q, 1)
                q := putE(q, challenge)
                q := putE(q, sum)
                let regs := add(at_, 17)
                for { let i := 0 } lt(i, np) { i := add(i, 1) } {
                    q := putE(q, mload(regAt(add(regs, mul(2, add(nq, i))))))
                }
                for { let i := 0 } lt(i, nq) { i := add(i, 1) } {
                    q := put(q, mload(regAt(add(regs, mul(2, i)))))
                }
                // batchHash[key][count] = keccak(words), and the count one more.
                let count := mload(0x1c0)
                mstore(0, mload(0x2e0))
                mstore(32, 5)
                mstore(32, keccak256(0, 64))
                mstore(0, count)
                sstore(keccak256(0, 64), keccak256(d, sub(q, d)))
                mstore(0x1c0, add(count, 1))
                mstore(regAt(add(at_, 1)), sum)
                next := add(regs, mul(2, add(nq, np)))
            }
            // The outputs' digest is the statement's: BLAKE2s of "tree-fst", the count, zeros, the outputs.
            function opOutputs(word) {
                let n := mload(0x280)
                // Built in scratch, above every register and the code, however many outputs there are.
                let m := mload(0x3a0)
                mstore(m, 0x747265652d667374000000000000000000000000000000000000000000000000)
                mstore(add(m, 8), shl(192, swap64(n)))
                mstore(add(m, 16), 0)
                mstore(add(m, 32), 0)
                calldatacopy(add(m, 64), mload(0x260), mul(32, n))
                let d0, d1, d2, d3 := blake2s(m, add(64, mul(32, n)))
                let lo := mload(reg(and(shr(232, word), 0xffff)))
                let hi := mload(reg(and(shr(216, word), 0xffff)))
                let w := 0xffffffffffffffff
                let ok := and(eq(d0, and(lo, w)), eq(d1, and(shr(64, lo), w)))
                ok := and(ok, and(eq(d2, and(hi, w)), eq(d3, and(shr(64, hi), w))))
                if iszero(ok) {
                    fail(5)
                }
            }
            // A transcript: its seed's chaining value, the instance after its length, then its stream.
            function opStart(at_, word) -> next {
                let stream := byte(1, word)
                mstore(0x80, mload(add(at_, 2)))
                mstore(0xc0, 0)
                mstore(0xe0, 0)
                mstore(0x100, 0)
                let n := shr(240, mload(add(at_, 34)))
                absorbWord(n)
                let p := add(at_, 36)
                for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                    switch byte(0, mload(p))
                    case 0 {
                        absorbBytes(mload(add(p, 1)))
                        p := add(p, 9)
                    }
                    case 1 {
                        absorbWord(mload(regAt(add(p, 1))))
                        p := add(p, 3)
                    }
                    default {
                        let e := mload(regAt(add(p, 1)))
                        absorbWord(and(shr(mul(64, byte(0, mload(add(p, 3)))), e), 0xffffffffffffffff))
                        p := add(p, 4)
                    }
                }
                // The stream's length, the word before its messages, which the transcript does not absorb.
                let at := mload(0x120)
                if gt(add(at, 8), mload(0x140)) {
                    fail(1)
                }
                mstore(0x160, w64(at))
                mstore(0x120, add(at, 8))
                next := p
            }

            // prod_k (a_k + c_k s_k(q)), s_0 the query's index, s_k = s (s + root) in GF(2^64).
            function opSubspace(at_, word) -> next {
                let s := mload(regAt(add(at_, 3)))
                let n := byte(5, word)
                let roots := add(at_, 6)
                let lines := add(roots, mul(8, sub(n, 1)))
                let product := xor(mload(regAt(lines)), fmulw(mload(regAt(add(lines, 2))), s))
                for { let k := 1 } lt(k, n) { k := add(k, 1) } {
                    s := gmul(s, xor(s, shr(192, mload(add(roots, mul(8, sub(k, 1)))))))
                    let line := add(lines, mul(4, k))
                    product := fmul(product, xor(mload(regAt(line)), fmulw(mload(regAt(add(line, 2))), s)))
                }
                mstore(regAt(add(at_, 1)), product)
                next := add(lines, mul(4, n))
            }
            // d + sum a_i b_i over pairs of registers at `p`.
            function dotFrom(acc, p, n) -> r, next {
                for { let end := add(p, mul(4, n)) } lt(p, end) { p := add(p, 4) } {
                    acc := xor(acc, fmul(mload(regAt(p)), mload(regAt(add(p, 2)))))
                }
                r := acc
                next := p
            }
            function dotWordFrom(acc, p, n) -> r, next {
                for { let end := add(p, mul(10, n)) } lt(p, end) { p := add(p, 10) } {
                    acc := xor(acc, fmulw(mload(regAt(p)), shr(192, mload(add(p, 2)))))
                }
                r := acc
                next := p
            }
            function dotKFrom(acc, p, n) -> r, next {
                for { let end := add(p, mul(4, n)) } lt(p, end) { p := add(p, 4) } {
                    acc := xor(acc, fmulw(mload(regAt(p)), mload(regAt(add(p, 2)))))
                }
                r := acc
                next := p
            }
            function opDot(at_, word, withD) -> next {
                let acc := 0
                let p := add(at_, 3)
                if withD {
                    acc := mload(regAt(p))
                    p := add(p, 2)
                }
                let n := shr(240, mload(p))
                let r, q := dotFrom(acc, add(p, 2), n)
                mstore(regAt(add(at_, 1)), r)
                next := q
            }
            function opDotWord(at_, word, withD) -> next {
                let acc := 0
                let p := add(at_, 3)
                if withD {
                    acc := mload(regAt(p))
                    p := add(p, 2)
                }
                let n := shr(240, mload(p))
                let r, q := dotWordFrom(acc, add(p, 2), n)
                mstore(regAt(add(at_, 1)), r)
                next := q
            }
            function opDotK(at_) -> next {
                let acc := mload(regAt(add(at_, 3)))
                let n := shr(240, mload(add(at_, 5)))
                let r, q := dotKFrom(acc, add(at_, 7), n)
                mstore(regAt(add(at_, 1)), r)
                next := q
            }
            // Horner's rule at an element: [out][x][start][n][coeffs].
            function opHornerE(at_) -> next {
                let x := mload(regAt(add(at_, 3)))
                let acc := mload(regAt(add(at_, 5)))
                let n := shr(240, mload(add(at_, 7)))
                let p := add(at_, 9)
                for { let end := add(p, mul(2, n)) } lt(p, end) { p := add(p, 2) } {
                    acc := xor(fmul(acc, x), mload(regAt(p)))
                }
                mstore(regAt(add(at_, 1)), acc)
                next := p
            }
            // Horner's rule at a word: [out][x 8][start][n][coeffs].
            function opHornerWord(at_) -> next {
                let x := shr(192, mload(add(at_, 3)))
                let acc := mload(regAt(add(at_, 11)))
                let n := shr(240, mload(add(at_, 13)))
                let p := add(at_, 15)
                for { let end := add(p, mul(2, n)) } lt(p, end) { p := add(p, 2) } {
                    acc := xor(fmulw(acc, x), mload(regAt(p)))
                }
                mstore(regAt(add(at_, 1)), acc)
                next := p
            }
            // A product of at least two factors: [out][n][factors].
            function opProduct(at_) -> next {
                let n := shr(240, mload(add(at_, 3)))
                let p := add(at_, 5)
                let acc := mload(regAt(p))
                p := add(p, 2)
                for { let end := add(add(at_, 5), mul(2, n)) } lt(p, end) { p := add(p, 2) } {
                    acc := fmul(acc, mload(regAt(p)))
                }
                mstore(regAt(add(at_, 1)), acc)
                next := p
            }

            // The registers and the transcript the last segment left: its snapshot, whose hash was checked.
            function opLoad(at_) -> next {
                let n := shr(240, mload(add(at_, 1)))
                let snap := mload(0x2a0)
                if iszero(eq(mload(0x2c0), mul(32, add(n, 6)))) {
                    fail(6)
                }
                let regs := add(at_, 3)
                for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                    mstore(regAt(add(regs, mul(2, i))), calldataload(add(snap, mul(32, i))))
                }
                let tail := add(snap, mul(32, n))
                mstore(0x80, calldataload(tail))
                mstore(0xa0, calldataload(add(tail, 32)))
                mstore(0xc0, calldataload(add(tail, 64)))
                mstore(0xe0, calldataload(add(tail, 96)))
                mstore(0x160, calldataload(add(tail, 128)))
                mstore(0x100, 0)
                next := add(regs, mul(2, n))
            }
            // The snapshot this segment leaves, hashed: its registers, then the transcript.
            function opSave(at_) -> next {
                let n := shr(240, mload(add(at_, 1)))
                if mload(0x100) {
                    fail(7)
                }
                let buf := mload(0x3a0)
                let regs := add(at_, 3)
                for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                    mstore(add(buf, mul(32, i)), mload(regAt(add(regs, mul(2, i)))))
                }
                let tail := add(buf, mul(32, n))
                mstore(tail, mload(0x80))
                mstore(add(tail, 32), mload(0xa0))
                mstore(add(tail, 64), mload(0xc0))
                mstore(add(tail, 96), mload(0xe0))
                mstore(add(tail, 128), mload(0x160))
                mstore(add(tail, 160), 0)
                mstore(0x300, keccak256(buf, mul(32, add(n, 6))))
                next := add(regs, mul(2, n))
            }

            // ---- The call's inputs, on registers and a transcript of zeros as the Rust code's, whatever Solidity left in
            // that memory when it hashed the call's words.
            mstore(0x80, 0)
            mstore(0xa0, 0)
            mstore(0xc0, 0)
            mstore(0xe0, 0)
            calldatacopy(0x2000, calldatasize(), shl(5, nRegs))
            mstore(0x120, messages.offset)
            mstore(0x140, add(messages.offset, messages.length))
            mstore(0x160, 0)
            mstore(0x180, sums.offset)
            mstore(0x1a0, add(sums.offset, sums.length))
            mstore(0x200, isFirst)
            if isFirst {
                let n := w64(first.offset)
                mstore(0x260, add(first.offset, 8))
                mstore(0x280, n)
                mstore(0x1e0, add(add(first.offset, 8), mul(32, n)))
                mstore(0x220, add(mload(0x1e0), mul(24, nStatement)))
            }
            mstore(0x2a0, snapshot.offset)
            mstore(0x2c0, snapshot.length)
            mstore(0x2e0, session)
            mstore(0x300, 0)
            mstore(0x100, 0)
            mstore(0, session)
            mstore(32, 4)
            mstore(0x1c0, sload(keccak256(0, 64)))

            // ---- The segment's code, from the contracts holding it, then the absorb run, a batch's words, scratch.
            {
                let code := reg(nRegs)
                mstore(0x340, code)
                mstore(0x3e0, sub(codeTo, codeFrom))
                let n := sload(chunksSlot)
                mstore(0, chunksSlot)
                let base := keccak256(0, 32)
                let offset := 0
                for { let i := 0 } lt(i, n) { i := add(i, 1) } {
                    let chunk := sload(add(base, i))
                    let size := sub(extcodesize(chunk), 1)
                    // The part of this chunk inside [codeFrom, codeTo).
                    let lo := codeFrom
                    if lt(lo, offset) {
                        lo := offset
                    }
                    let hi := codeTo
                    if gt(hi, add(offset, size)) {
                        hi := add(offset, size)
                    }
                    if lt(lo, hi) {
                        extcodecopy(chunk, add(code, sub(lo, codeFrom)), add(1, sub(lo, offset)), sub(hi, lo))
                    }
                    offset := add(offset, size)
                }
                if lt(offset, codeTo) {
                    fail(9)
                }
                let runBase := add(code, and(add(sub(codeTo, codeFrom), 63), not(31)))
                mstore(0x360, runBase)
                mstore(0x380, add(runBase, 0x10000))
                mstore(0x3a0, add(runBase, 0x18000))
            }

            // ---- The ops, the most frequent first. Only ops that may refuse note their offset.
            let codeStart := mload(0x340)
            for { let at_ := codeStart } lt(at_, add(codeStart, mload(0x3e0))) {} {
                let word := mload(at_)
                switch byte(0, word)
                case 0x02 {
                    // a b + d
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        xor(
                            fmul(mload(reg(and(shr(216, word), 0xffff))), mload(reg(and(shr(200, word), 0xffff)))),
                            mload(reg(and(shr(184, word), 0xffff)))
                        )
                    )
                    at_ := add(at_, 9)
                }
                case 0x01 {
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        xor(mload(reg(and(shr(216, word), 0xffff))), mload(reg(and(shr(200, word), 0xffff))))
                    )
                    at_ := add(at_, 7)
                }
                case 0x04 {
                    mstore(reg(and(shr(232, word), 0xffff)), fsq(mload(reg(and(shr(216, word), 0xffff)))))
                    at_ := add(at_, 5)
                }
                case 0x03 {
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        fmul(mload(reg(and(shr(216, word), 0xffff))), mload(reg(and(shr(200, word), 0xffff))))
                    )
                    at_ := add(at_, 7)
                }
                case 0x13 {
                    mstore(0x320, sub(at_, codeStart))
                    mstore(reg(and(shr(232, word), 0xffff)), eAt(message(3)))
                    at_ := add(at_, 3)
                }
                case 0x0b {
                    mstore(reg(and(shr(232, word), 0xffff)), shr(64, mload(add(at_, 3))))
                    at_ := add(at_, 27)
                }
                case 0x11 {
                    at_ := opSubspace(at_, word)
                }
                case 0x25 {
                    at_ := opProduct(at_)
                }
                case 0x16 {
                    let c0 := squeeze()
                    let c1 := squeeze()
                    mstore(reg(and(shr(232, word), 0xffff)), or(or(c0, shl(64, c1)), shl(128, squeeze())))
                    at_ := add(at_, 3)
                }
                case 0x1e {
                    if iszero(mload(0x200)) {
                        mstore(0x320, sub(at_, codeStart))
                        fail(1)
                    }
                    let i := and(shr(216, word), 0xffff)
                    let limb := byte(5, word)
                    let v := 0
                    if lt(limb, 3) {
                        v := w64(add(mload(0x1e0), mul(8, add(mul(3, i), limb))))
                    }
                    mstore(reg(and(shr(232, word), 0xffff)), v)
                    at_ := add(at_, 6)
                }
                case 0x05 {
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        xor(fsq(mload(reg(and(shr(216, word), 0xffff)))), mload(reg(and(shr(200, word), 0xffff))))
                    )
                    at_ := add(at_, 7)
                }
                case 0x24 {
                    at_ := opHornerE(at_)
                }
                case 0x28 {
                    at_ := opHornerWord(at_)
                }
                case 0x07 {
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        fmulw(mload(reg(and(shr(216, word), 0xffff))), shr(192, mload(add(at_, 5))))
                    )
                    at_ := add(at_, 13)
                }
                case 0x26 {
                    at_ := opDotWord(at_, word, 1)
                }
                case 0x27 {
                    at_ := opDotWord(at_, word, 0)
                }
                case 0x22 {
                    at_ := opDot(at_, word, 1)
                }
                case 0x23 {
                    at_ := opDot(at_, word, 0)
                }
                case 0x29 {
                    at_ := opDotK(at_)
                }
                case 0x06 {
                    // a word + d
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        xor(
                            fmulw(mload(reg(and(shr(216, word), 0xffff))), shr(192, mload(add(at_, 7)))),
                            mload(reg(and(shr(200, word), 0xffff)))
                        )
                    )
                    at_ := add(at_, 15)
                }
                case 0x0a {
                    // a k + d
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        xor(
                            fmulw(mload(reg(and(shr(216, word), 0xffff))), mload(reg(and(shr(200, word), 0xffff)))),
                            mload(reg(and(shr(184, word), 0xffff)))
                        )
                    )
                    at_ := add(at_, 9)
                }
                case 0x10 {
                    // A query as an element.
                    mstore(reg(and(shr(232, word), 0xffff)), mload(reg(and(shr(216, word), 0xffff))))
                    at_ := add(at_, 5)
                }
                case 0x08 {
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        xor(
                            fmul(mload(reg(and(shr(216, word), 0xffff))), shr(64, mload(add(at_, 7)))),
                            mload(reg(and(shr(200, word), 0xffff)))
                        )
                    )
                    at_ := add(at_, 31)
                }
                case 0x09 {
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        fmul(mload(reg(and(shr(216, word), 0xffff))), shr(64, mload(add(at_, 5))))
                    )
                    at_ := add(at_, 29)
                }
                case 0x0c {
                    mstore(reg(and(shr(232, word), 0xffff)), finv(mload(reg(and(shr(216, word), 0xffff)))))
                    at_ := add(at_, 5)
                }
                case 0x0d {
                    at_ := opInverses(at_)
                }
                case 0x0e {
                    mstore(reg(and(shr(232, word), 0xffff)), frob2(mload(reg(and(shr(216, word), 0xffff)))))
                    at_ := add(at_, 5)
                }
                case 0x0f {
                    mstore(
                        reg(and(shr(232, word), 0xffff)),
                        or(
                            or(mload(reg(and(shr(216, word), 0xffff))), shl(64, mload(reg(and(shr(200, word), 0xffff))))),
                            shl(128, mload(reg(and(shr(184, word), 0xffff))))
                        )
                    )
                    at_ := add(at_, 9)
                }
                case 0x14 {
                    mstore(0x320, sub(at_, codeStart))
                    mstore(reg(and(shr(232, word), 0xffff)), rootAt(message(4)))
                    at_ := add(at_, 3)
                }
                case 0x15 {
                    mstore(reg(and(shr(232, word), 0xffff)), mload(add(at_, 3)))
                    at_ := add(at_, 35)
                }
                case 0x17 {
                    mstore(0x320, sub(at_, codeStart))
                    opPow(byte(1, word))
                    at_ := add(at_, 2)
                }
                case 0x18 {
                    at_ := opQueries(at_, word)
                }
                case 0x19 {
                    // The stream's every message read.
                    mstore(0x320, sub(at_, codeStart))
                    if mload(0x160) {
                        fail(1)
                    }
                    at_ := add(at_, 1)
                }
                case 0x1a {
                    // The sums are each segment's exactly, which its end checks.
                    at_ := add(at_, 1)
                }
                case 0x1b {
                    mstore(0x320, sub(at_, codeStart))
                    at_ := opBatch(at_, word)
                }
                case 0x1c {
                    mstore(0x320, sub(at_, codeStart))
                    if iszero(eq(mload(reg(and(shr(232, word), 0xffff))), mload(reg(and(shr(216, word), 0xffff))))) {
                        fail(2)
                    }
                    at_ := add(at_, 5)
                }
                case 0x1d {
                    mstore(0x320, sub(at_, codeStart))
                    if iszero(mload(0x200)) {
                        fail(1)
                    }
                    let i := and(shr(216, word), 0xffff)
                    mstore(reg(and(shr(232, word), 0xffff)), eAt(add(mload(0x1e0), mul(24, i))))
                    at_ := add(at_, 5)
                }
                case 0x1f {
                    mstore(0x320, sub(at_, codeStart))
                    if iszero(mload(0x200)) {
                        fail(1)
                    }
                    let i := and(shr(216, word), 0xffff)
                    mstore(reg(and(shr(232, word), 0xffff)), eAt(add(mload(0x220), mul(24, i))))
                    at_ := add(at_, 5)
                }
                case 0x20 {
                    mstore(0x320, sub(at_, codeStart))
                    if iszero(mload(0x200)) {
                        fail(1)
                    }
                    opOutputs(word)
                    at_ := add(at_, 5)
                }
                case 0x21 {
                    mstore(0x320, sub(at_, codeStart))
                    at_ := opStart(at_, word)
                }
                case 0x30 {
                    mstore(0x320, sub(at_, codeStart))
                    at_ := opLoad(at_)
                }
                case 0x31 {
                    mstore(0x320, sub(at_, codeStart))
                    at_ := opSave(at_)
                }
                default {
                    mstore(0x320, sub(at_, codeStart))
                    fail(8)
                }
            }

            // ---- Exact inputs, then the run's state.
            if or(iszero(eq(mload(0x120), mload(0x140))), iszero(eq(mload(0x180), mload(0x1a0)))) {
                mstore(0x320, 0)
                fail(1)
            }
            mstore(0, session)
            mstore(32, 4)
            sstore(keccak256(0, 64), mload(0x1c0))
            mstore(0, session)
            mstore(32, 3)
            sstore(keccak256(0, 64), add(index, 1))
            mstore(0, session)
            mstore(32, 2)
            sstore(keccak256(0, 64), mload(0x300))
            if lt(add(index, 1), segments) {
                if iszero(mload(0x300)) {
                    mstore(0x320, 0)
                    fail(7)
                }
            }
            mstore(0, session)
            return(0, 32)
        }
    }
}
