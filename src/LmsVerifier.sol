// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title LmsVerifier
/// @notice Verifies HSS and LMS signatures (RFC 8554, NIST SP 800-208) with SHA-256 and n = m = 32. They are
/// hash-based: forging one means breaking SHA-256, which a quantum computer does not do.
/// @dev Malformed input returns false and never reverts. SHA-256 runs on the 0x02 precompile.
library LmsVerifier {
    uint256 private constant N = 32;

    /// @notice An LMS public key: its LMS and LM-OTS types, identifier I and root T[1].
    struct Key {
        uint256 lmsType;
        uint256 otsType;
        bytes16 id;
        bytes32 root;
    }

    struct Walk {
        uint256 at;
        uint256 index;
    }

    /// @notice Verifies `sig`, an HSS signature on `message`, under an HSS public key with `levels` levels.
    /// @param key The top level's LMS public key; overwritten while the levels are checked.
    /// @return ok True when every level verifies and `sig` has no extra bytes.
    /// @return index The leaf index of every level joined, top level first. A signer that never repeats an
    /// index never signs two messages with one one-time key; a caller can require it to grow.
    function verifyHss(uint256 levels, Key memory key, bytes memory message, bytes calldata sig)
        internal
        view
        returns (bool ok, uint256 index)
    {
        if (levels == 0 || levels > 8 || sig.length < 4 || uint256(uint32(bytes4(sig[:4]))) + 1 != levels) {
            return (ok, index);
        }
        Walk memory walk = Walk(4, 0);
        for (uint256 level; level < levels; ++level) {
            if (!_level(key, walk, message, sig, level + 1 == levels)) return (ok, index);
        }
        ok = true;
        index = walk.index;
    }

    /// @notice Verifies `sig`, an LMS signature of exactly its own length, on `message` (RFC 8554 algorithm 6a).
    function verifyLms(Key memory key, bytes memory message, bytes calldata sig) internal view returns (bool) {
        uint256 h = lmsHeight(key.lmsType);
        uint256 typeAt;
        {
            (, uint256 p,) = otsParams(key.otsType);
            if (h == 0 || p == 0 || sig.length != 44 + N * (p + h)) return false;
            typeAt = 40 + N * p;
        }
        uint256 q = uint32(bytes4(sig[:4]));
        if (
            q >> h != 0 || uint32(bytes4(sig[4:8])) != key.otsType
                || uint32(bytes4(sig[typeAt:typeAt + 4])) != key.lmsType
        ) return false;
        bytes32 node = _otsCandidate(key.id, q, key.otsType, message, sig[8:typeAt]);
        node = _leaf(key.id, q, h, node);
        return _climb(key.id, (1 << h) + q, node, sig[typeAt + 4:]) == key.root;
    }

    /// @dev Hashes `node`, at tree position `r`, up its authentication path to the root.
    function _climb(bytes16 id, uint256 r, bytes32 node, bytes calldata path) private view returns (bytes32) {
        for (uint256 i = 0; r > 1; ++i) {
            bytes32 sibling = bytes32(path[N * i:N * (i + 1)]);
            node = r & 1 == 1 ? _inner(id, r >> 1, sibling, node) : _inner(id, r >> 1, node, sibling);
            r >>= 1;
        }
        return node;
    }

    /// @dev One HSS level at `walk.at`: an LMS signature, then (except on the last level) the next level's public
    /// key, which that signature signs and which replaces `key`. Moves `walk` past it and appends its leaf index.
    function _level(Key memory key, Walk memory walk, bytes memory message, bytes calldata sig, bool last)
        private
        view
        returns (bool ok)
    {
        uint256 h = lmsHeight(key.lmsType);
        (, uint256 p,) = otsParams(key.otsType);
        if (h == 0 || p == 0) return false;
        uint256 next = walk.at + 44 + N * (p + h);
        if (sig.length < next) return false;
        bytes calldata lsig = sig[walk.at:next];
        walk.index = (walk.index << h) | uint32(bytes4(lsig[:4]));
        if (last) return next == sig.length && verifyLms(key, message, lsig);
        if (sig.length < next + 56) return false;
        bytes calldata pub = sig[next:next + 56];
        walk.at = next + 56;
        ok = verifyLms(key, pub, lsig);
        key.lmsType = uint32(bytes4(pub[0:4]));
        key.otsType = uint32(bytes4(pub[4:8]));
        key.id = bytes16(pub[8:24]);
        key.root = bytes32(pub[24:56]);
    }

    /// @dev Winternitz width, chain count and checksum shift of an LM-OTS type; zeros when the type is unknown.
    function otsParams(uint256 otsType) internal pure returns (uint256 w, uint256 p, uint256 ls) {
        if (otsType == 1) return (1, 265, 7);
        if (otsType == 2) return (2, 133, 6);
        if (otsType == 3) return (4, 67, 4);
        if (otsType == 4) return (8, 34, 0);
    }

    /// @dev Tree height of an LMS type (5, 10, 15, 20 or 25); zero when the type is unknown.
    function lmsHeight(uint256 lmsType) internal pure returns (uint256) {
        return lmsType >= 5 && lmsType <= 9 ? (lmsType - 4) * 5 : 0;
    }

    /// @dev RFC 8554 algorithm 4b. `ots` is C followed by the p chain values (the type was checked by the caller).
    function _otsCandidate(bytes16 id, uint256 q, uint256 otsType, bytes memory message, bytes calldata ots)
        private
        view
        returns (bytes32)
    {
        (uint256 w, uint256 p, uint256 ls) = otsParams(otsType);
        uint256[] memory a = _coefs(uint256(_messageHash(id, q, bytes32(ots[:N]), message)), w, p, ls);
        bytes memory pre = new bytes(22 + N * p);
        bytes memory step = new bytes(55);
        assembly ("memory-safe") {
            let b := add(pre, 32)
            mstore(b, id)
            mstore(add(b, 16), shl(224, q))
            mstore8(add(b, 20), 0x80)
            mstore8(add(b, 21), 0x80)
            let s := add(step, 32)
            mstore(s, id)
            mstore(add(s, 16), shl(224, q))
        }
        for (uint256 i; i < p; ++i) {
            bytes32 z = _chainEnd(step, i, a[i], w, bytes32(ots[N * (i + 1):N * (i + 2)]));
            assembly ("memory-safe") {
                mstore(add(add(pre, 54), mul(i, 32)), z)
            }
        }
        return _sha256(pre);
    }

    /// @dev coef(Q || Cksm(Q), i, w) for i < p: the digits of Q, most significant bits first, then the digits of
    /// the checksum, the sum of (2^w - 1 - digit) over Q's digits shifted left by ls into 16 bits.
    function _coefs(uint256 digest, uint256 w, uint256 p, uint256 ls) private pure returns (uint256[] memory a) {
        uint256 mask = (1 << w) - 1;
        uint256 digits = 256 / w;
        a = new uint256[](p);
        uint256 sum = 0;
        for (uint256 i; i < digits; ++i) {
            a[i] = (digest >> (256 - w * (i + 1))) & mask;
            sum += mask - a[i];
        }
        uint256 checksum = (sum << ls) & 0xffff;
        for (uint256 i = digits; i < p; ++i) {
            a[i] = (checksum >> (16 - w * (i - digits + 1))) & mask;
        }
    }

    /// @dev Runs chain i from step a to the end: 2^w - 1 - a hashes.
    function _chainEnd(bytes memory step, uint256 i, uint256 a, uint256 w, bytes32 tmp) private view returns (bytes32) {
        uint256 end = (1 << w) - 1;
        for (uint256 j = a; j < end; ++j) {
            tmp = _chainStep(step, i, j, tmp);
        }
        return tmp;
    }

    /// @dev H(I || u32str(q) || u16str(i) || u8str(j) || tmp), reusing `step`, whose first 20 bytes hold I and q.
    function _chainStep(bytes memory step, uint256 i, uint256 j, bytes32 tmp) private view returns (bytes32 out) {
        assembly ("memory-safe") {
            let s := add(step, 32)
            mstore(add(s, 23), tmp)
            mstore8(add(s, 20), shr(8, i))
            mstore8(add(s, 21), and(i, 0xff))
            mstore8(add(s, 22), j)
            if iszero(staticcall(gas(), 0x02, s, 55, 0x00, 0x20)) { revert(0, 0) }
            out := mload(0x00)
        }
    }

    /// @dev H(I || u32str(q) || u16str(D_MESG) || C || message).
    function _messageHash(bytes16 id, uint256 q, bytes32 c, bytes memory message) private view returns (bytes32) {
        // q < 2^h <= 2^25, checked by the caller.
        // forge-lint: disable-next-line(unsafe-typecast)
        return _sha256(abi.encodePacked(id, uint32(q), bytes2(0x8181), c, message));
    }

    /// @dev H(I || u32str(2^h + q) || u16str(D_LEAF) || K).
    function _leaf(bytes16 id, uint256 q, uint256 h, bytes32 key) private view returns (bytes32) {
        // 2^h + q < 2^26.
        // forge-lint: disable-next-line(unsafe-typecast)
        return _sha256(abi.encodePacked(id, uint32((1 << h) + q), bytes2(0x8282), key));
    }

    /// @dev H(I || u32str(r) || u16str(D_INTR) || left || right).
    function _inner(bytes16 id, uint256 r, bytes32 left, bytes32 right) private view returns (bytes32) {
        // r < 2^25: a parent position in a tree of height at most 25.
        // forge-lint: disable-next-line(unsafe-typecast)
        return _sha256(abi.encodePacked(id, uint32(r), bytes2(0x8383), left, right));
    }

    function _sha256(bytes memory data) private view returns (bytes32 out) {
        assembly ("memory-safe") {
            if iszero(staticcall(gas(), 0x02, add(data, 32), mload(data), 0x00, 0x20)) { revert(0, 0) }
            out := mload(0x00)
        }
    }
}
