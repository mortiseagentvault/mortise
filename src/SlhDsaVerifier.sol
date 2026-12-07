// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPqVerifier} from "./interfaces/IPqVerifier.sol";

/// @title SlhDsaVerifier
/// @notice Verifies SLH-DSA signatures (FIPS 205) for SHA2 parameter sets of security category 1 (n = 16), including
/// the limited-signature sets of NIST SP 800-230, which run the same algorithms with other parameters. It reads no
/// storage, so a validator may call it while validating a userOp.
/// @dev Tweakable hashes are Trunc_16(SHA-256(PK.seed || 0^48 || ADRSc || M)) through the SHA-256 precompile.
/// Scratch memory: [buf, buf + 64) is PK.seed padded to a block, [buf + 64, buf + 86) the compressed address and
/// the hashed message starts at buf + 86; [buf + PARTS, ...) collects the values a T hash takes. A 16-byte value
/// lives in the high half of a word.
contract SlhDsaVerifier is IPqVerifier {
    uint256 private constant N = 16;
    uint256 private constant MASK16 = 0xffffffffffffffffffffffffffffffff00000000000000000000000000000000;
    uint256 private constant PARTS = 1280;
    uint256 private constant CSUM = 2432;
    uint256 private constant SCRATCH = 2496;

    uint256 private constant WOTS_HASH = 0;
    uint256 private constant WOTS_PK = 1;
    uint256 private constant TREE = 2;
    uint256 private constant FORS_TREE = 3;
    uint256 private constant FORS_ROOTS = 4;

    uint256 public immutable H;
    uint256 public immutable D;
    uint256 public immutable HP;
    uint256 public immutable A;
    uint256 public immutable K;
    uint256 public immutable LG_W;
    uint256 public immutable M;
    uint256 public immutable LEN1;
    uint256 public immutable LEN2;
    uint256 public immutable SIGNATURE_BYTES;
    uint256 private immutable MD_BYTES;
    uint256 private immutable TREE_BYTES;
    uint256 private immutable LEAF_BYTES;
    // The checksum's left shift to whole bytes, and the shift that left-aligns those bytes in a word.
    uint256 private immutable CSUM_SHIFT;
    uint256 private immutable CSUM_ALIGN;

    error BadParameters();

    constructor(uint256 h, uint256 d, uint256 a, uint256 k, uint256 lgW, uint256 m) {
        if (d == 0 || h % d != 0 || h / d > 32 || h - h / d > 64 || a == 0 || a > 32 || k == 0 || k * a > 256) {
            revert BadParameters();
        }
        // n = 16: lg_w 4 gives len1 32 and len2 3 (a 12-bit checksum), lg_w 2 gives len1 64 and len2 4 (8 bits).
        uint256 len1;
        uint256 len2;
        if (lgW == 4) {
            (len1, len2) = (32, 3);
        } else if (lgW == 2) {
            (len1, len2) = (64, 4);
        } else {
            revert BadParameters();
        }
        // FORS tree indices (up to k * 2^a) must fit the 32-bit ADRS field.
        if (k > 72 || (k << a) > 1 << 32) revert BadParameters();
        uint256 hp = h / d;
        uint256 mdBytes = (k * a + 7) >> 3;
        uint256 treeBytes = (h - hp + 7) >> 3;
        uint256 leafBytes = (hp + 7) >> 3;
        if (m != mdBytes + treeBytes + leafBytes) revert BadParameters();
        uint256 csumBits = len2 * lgW;
        H = h;
        D = d;
        HP = hp;
        A = a;
        K = k;
        LG_W = lgW;
        M = m;
        LEN1 = len1;
        LEN2 = len2;
        MD_BYTES = mdBytes;
        TREE_BYTES = treeBytes;
        LEAF_BYTES = leafBytes;
        CSUM_SHIFT = (8 - (csumBits & 7)) & 7;
        CSUM_ALIGN = 256 - (((csumBits + 7) >> 3) << 3);
        SIGNATURE_BYTES = N + k * (a + 1) * N + d * (len1 + len2 + hp) * N;
    }

    /// @notice slh_verify for pure signatures: M' = 0x00 || len(ctx) || ctx || message.
    function verify(bytes calldata pk, bytes calldata ctx, bytes calldata message, bytes calldata signature)
        external
        view
        returns (bool)
    {
        if (ctx.length > 255) return false;
        // The context's length comes first, so the two dynamic parts cannot be read another way; it fits a byte.
        // forge-lint: disable-next-line(encode-packed-collision, unsafe-typecast)
        return _verify(pk, abi.encodePacked(uint8(0), uint8(ctx.length), ctx, message), signature);
    }

    /// @notice slh_verify_internal.
    function verifyInternal(bytes calldata pk, bytes calldata message, bytes calldata signature)
        external
        view
        returns (bool)
    {
        return _verify(pk, message, signature);
    }

    struct Run {
        uint256 buf;
        uint256 s; // calldata pointer into the signature
        uint256 layer;
        uint256 tree;
    }

    function _verify(bytes calldata pk, bytes memory message, bytes calldata signature) private view returns (bool) {
        if (pk.length != 2 * N || signature.length != SIGNATURE_BYTES) return false;
        uint256 seed;
        uint256 root;
        uint256 r;
        Run memory run;
        assembly ("memory-safe") {
            seed := and(calldataload(pk.offset), MASK16)
            root := and(calldataload(add(pk.offset, 16)), MASK16)
            r := and(calldataload(signature.offset), MASK16)
        }
        (uint256 md, uint256 idxTree, uint256 idxLeaf) = _digest(r, seed, root, message);
        assembly ("memory-safe") {
            let buf := mload(0x40)
            mstore(0x40, add(buf, SCRATCH))
            mstore(buf, seed)
            mstore(add(buf, 32), 0)
            mstore(run, buf)
            mstore(add(run, 0x20), add(signature.offset, N))
        }
        run.tree = idxTree;
        uint256 node = _forsPk(run, md, idxLeaf);
        uint256 hp = HP;
        uint256 d = D;
        for (uint256 j; j < d; ++j) {
            if (j != 0) {
                idxLeaf = idxTree & ((1 << hp) - 1);
                idxTree >>= hp;
            }
            run.layer = j;
            run.tree = idxTree;
            node = _xmssPk(run, idxLeaf, node);
        }
        return node == root;
    }

    /// @dev H_msg = MGF1-SHA-256(R || PK.seed || SHA-256(R || PK.seed || PK.root || M), m), split into the FORS
    /// message (left-aligned in md), the tree index and the leaf index.
    function _digest(uint256 r, uint256 seed, uint256 root, bytes memory message)
        private
        view
        returns (uint256 md, uint256 idxTree, uint256 idxLeaf)
    {
        bytes32 inner =
            sha256(abi.encodePacked(bytes16(bytes32(r)), bytes16(bytes32(seed)), bytes16(bytes32(root)), message));
        bytes32 b0 = sha256(abi.encodePacked(bytes16(bytes32(r)), bytes16(bytes32(seed)), inner, uint32(0)));
        bytes32 b1 = bytes32(0);
        if (M > 32) b1 = sha256(abi.encodePacked(bytes16(bytes32(r)), bytes16(bytes32(seed)), inner, uint32(1)));
        uint256 mdBytes = MD_BYTES;
        uint256 treeBytes = TREE_BYTES;
        uint256 treeBits = H - HP;
        uint256 leafBytes = LEAF_BYTES;
        uint256 leafBits = HP;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, b0)
            mstore(add(p, 32), b1)
            mstore(add(p, 64), 0)
            // The FORS message keeps all of its bytes: base_2b reads exactly k * a bits of it.
            md := mload(p)
            if lt(mdBytes, 32) { md := and(md, not(sub(shl(sub(256, shl(3, mdBytes)), 1), 1))) }
            if treeBytes {
                idxTree := shr(sub(256, shl(3, treeBytes)), mload(add(p, mdBytes)))
                idxTree := and(idxTree, sub(shl(treeBits, 1), 1))
            }
            idxLeaf := shr(sub(256, shl(3, leafBytes)), mload(add(p, add(mdBytes, treeBytes))))
            idxLeaf := and(idxLeaf, sub(shl(leafBits, 1), 1))
        }
    }

    function _adrs(uint256 layer, uint256 tree, uint256 typ, uint256 keyPair, uint256 w6, uint256 w7)
        private
        pure
        returns (uint256)
    {
        return (layer << 248) | (tree << 184) | (typ << 176) | (keyPair << 144) | (w6 << 112) | (w7 << 80);
    }

    /// @dev F: one 16-byte input.
    function _f(uint256 buf, uint256 adrs, uint256 x) private view returns (uint256 out) {
        assembly ("memory-safe") {
            mstore(add(buf, 64), adrs)
            mstore(add(buf, 86), x)
            if iszero(staticcall(gas(), 2, buf, 102, 0, 32)) { revert(0, 0) }
            out := and(mload(0), MASK16)
        }
    }

    /// @dev H: two 16-byte inputs.
    function _h(uint256 buf, uint256 adrs, uint256 left, uint256 right) private view returns (uint256 out) {
        assembly ("memory-safe") {
            mstore(add(buf, 64), adrs)
            mstore(add(buf, 86), left)
            mstore(add(buf, 102), right)
            if iszero(staticcall(gas(), 2, buf, 118, 0, 32)) { revert(0, 0) }
            out := and(mload(0), MASK16)
        }
    }

    /// @dev T_l over the l values collected at buf + PARTS.
    function _t(uint256 buf, uint256 adrs, uint256 l) private view returns (uint256 out) {
        assembly ("memory-safe") {
            mstore(add(buf, 64), adrs)
            mcopy(add(buf, 86), add(buf, PARTS), mul(l, 16))
            if iszero(staticcall(gas(), 2, buf, add(86, mul(l, 16)), 0, 32)) { revert(0, 0) }
            out := and(mload(0), MASK16)
        }
    }

    function _forsPk(Run memory run, uint256 md, uint256 idxLeaf) private view returns (uint256) {
        uint256 buf = run.buf;
        uint256 s = run.s;
        uint256 a = A;
        uint256 k = K;
        uint256 base = _adrs(0, run.tree, FORS_TREE, idxLeaf, 0, 0);
        for (uint256 i; i < k; ++i) {
            uint256 idx = (md << (i * a)) >> (256 - a);
            uint256 index = (i << a) + idx;
            uint256 node;
            assembly ("memory-safe") {
                node := and(calldataload(s), MASK16)
            }
            node = _f(buf, base | (index << 80), node);
            for (uint256 j; j < a; ++j) {
                uint256 au;
                assembly ("memory-safe") {
                    au := and(calldataload(add(s, mul(add(j, 1), 16))), MASK16)
                }
                index >>= 1;
                uint256 adrs = base | ((j + 1) << 112) | (index << 80);
                node = ((idx >> j) & 1) == 0 ? _h(buf, adrs, node, au) : _h(buf, adrs, au, node);
            }
            assembly ("memory-safe") {
                mstore(add(add(buf, PARTS), mul(i, 16)), node)
            }
            s += (a + 1) * N;
        }
        run.s = s;
        return _t(buf, _adrs(0, run.tree, FORS_ROOTS, idxLeaf, 0, 0), k);
    }

    function _xmssPk(Run memory run, uint256 idxLeaf, uint256 message) private view returns (uint256 node) {
        uint256 buf = run.buf;
        uint256 s = run.s;
        uint256 len = LEN1 + LEN2;
        node = _wotsPk(buf, s, _adrs(run.layer, run.tree, WOTS_HASH, idxLeaf, 0, 0), message);
        s += len * N;
        uint256 base = _adrs(run.layer, run.tree, TREE, 0, 0, 0);
        uint256 hp = HP;
        uint256 index = idxLeaf;
        for (uint256 j; j < hp; ++j) {
            uint256 au;
            assembly ("memory-safe") {
                au := and(calldataload(add(s, mul(j, 16))), MASK16)
            }
            index >>= 1;
            uint256 adrs = base | ((j + 1) << 112) | (index << 80);
            node = ((idxLeaf >> j) & 1) == 0 ? _h(buf, adrs, node, au) : _h(buf, adrs, au, node);
        }
        run.s = s + hp * N;
    }

    /// @dev wots_pkFromSig: base is the WOTS_HASH address with the key pair set. With lg_w of 2 or 4, len1 * lg_w is
    /// exactly 128 bits, so the base-w digits are one stream: the message's 16 bytes, then the checksum's bytes.
    function _wotsPk(uint256 buf, uint256 s, uint256 base, uint256 message) private view returns (uint256) {
        uint256 packed = LG_W | (LEN1 << 8) | (LEN2 << 16) | (CSUM_SHIFT << 24) | (CSUM_ALIGN << 32);
        assembly ("memory-safe") {
            let lgW := and(packed, 0xff)
            let w1 := sub(shl(lgW, 1), 1)
            {
                let len1 := and(shr(8, packed), 0xff)
                let csum := 0
                for { let i := 0 } lt(i, len1) { i := add(i, 1) } {
                    csum := add(csum, sub(w1, shr(sub(256, lgW), shl(mul(i, lgW), message))))
                }
                csum := shl(and(shr(24, packed), 0xff), csum)
                mstore(add(buf, CSUM), message)
                mstore(add(buf, add(CSUM, 16)), shl(and(shr(32, packed), 0xff), csum))
            }
            let len := add(and(shr(8, packed), 0xff), and(shr(16, packed), 0xff))
            for { let i := 0 } lt(i, len) { i := add(i, 1) } {
                let x := mload(add(add(buf, CSUM), shr(3, mul(i, lgW))))
                let j := and(shr(sub(256, add(mod(mul(i, lgW), 8), lgW)), x), w1)
                x := and(calldataload(add(s, mul(i, 16))), MASK16)
                for {} lt(j, w1) { j := add(j, 1) } {
                    mstore(add(buf, 64), or(or(base, shl(112, i)), shl(80, j)))
                    mstore(add(buf, 86), x)
                    if iszero(staticcall(gas(), 2, buf, 102, 0, 32)) { revert(0, 0) }
                    x := and(mload(0), MASK16)
                }
                mstore(add(add(buf, PARTS), mul(i, 16)), x)
            }
        }
        // WOTS_PK keeps the key pair and clears the rest: flip the type byte from WOTS_HASH (0) to WOTS_PK (1).
        return _t(buf, base | (WOTS_PK << 176), LEN1 + LEN2);
    }
}
