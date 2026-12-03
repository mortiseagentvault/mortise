"""LMS / HSS (RFC 8554) reference: key derivation, signing and verification.

Written from RFC 8554 to cross-check the Solidity verifier. SHA-256, n = m = 32 only.
"""
import hashlib
import struct

D_PBLC = b"\x80\x80"
D_MESG = b"\x81\x81"
D_LEAF = b"\x82\x82"
D_INTR = b"\x83\x83"

# LM-OTS type -> (w, p, ls)
OTS = {1: (1, 265, 7), 2: (2, 133, 6), 3: (4, 67, 4), 4: (8, 34, 0)}
# LMS type -> h
LMS = {5: 5, 6: 10, 7: 15, 8: 20, 9: 25}
N = 32


def H(*parts):
    return hashlib.sha256(b"".join(parts)).digest()


def u32(x):
    return struct.pack(">I", x)


def u16(x):
    return struct.pack(">H", x)


def u8(x):
    return struct.pack(">B", x)


def coef(s, i, w):
    return ((1 << w) - 1) & (s[(i * w) // 8] >> (8 - (w * (i % (8 // w)) + w)))


def cksm(q, w, ls):
    total = sum((1 << w) - 1 - coef(q, i, w) for i in range(N * 8 // w))
    return u16((total << ls) & 0xFFFF)


def ots_private(ident, q, seed, ots_type):
    _, p, _ = OTS[ots_type]
    return [H(ident, u32(q), u16(i), b"\xff", seed) for i in range(p)]


def ots_public_hash(ident, q, x, ots_type):
    w, p, _ = OTS[ots_type]
    ys = []
    for i in range(p):
        tmp = x[i]
        for j in range((1 << w) - 1):
            tmp = H(ident, u32(q), u16(i), u8(j), tmp)
        ys.append(tmp)
    return H(ident, u32(q), D_PBLC, *ys)


def ots_sign(ident, q, x, ots_type, message, c):
    w, p, ls = OTS[ots_type]
    qh = H(ident, u32(q), D_MESG, c, message)
    qc = qh + cksm(qh, w, ls)
    ys = []
    for i in range(p):
        tmp = x[i]
        for j in range(coef(qc, i, w)):
            tmp = H(ident, u32(q), u16(i), u8(j), tmp)
        ys.append(tmp)
    return u32(ots_type) + c + b"".join(ys)


def ots_candidate(ident, q, sig, ots_type, message):
    """Algorithm 4b. Returns the candidate public key hash, or None on a malformed signature."""
    w, p, ls = OTS[ots_type]
    if len(sig) != 4 + N * (p + 1) or struct.unpack(">I", sig[:4])[0] != ots_type:
        return None
    c = sig[4:4 + N]
    qh = H(ident, u32(q), D_MESG, c, message)
    qc = qh + cksm(qh, w, ls)
    zs = []
    for i in range(p):
        tmp = sig[4 + N * (i + 1):4 + N * (i + 2)]
        for j in range(coef(qc, i, w), (1 << w) - 1):
            tmp = H(ident, u32(q), u16(i), u8(j), tmp)
        zs.append(tmp)
    return H(ident, u32(q), D_PBLC, *zs)


class LmsKey:
    """An LMS private key derived from (I, SEED) as in RFC 8554 Appendix A."""

    def __init__(self, lms_type, ots_type, ident, seed):
        self.lms_type, self.ots_type, self.ident, self.seed = lms_type, ots_type, ident, seed
        self.h = LMS[lms_type]
        leaves = 1 << self.h
        self.tree = [b""] * (2 * leaves)
        for q in range(leaves):
            k = ots_public_hash(ident, q, ots_private(ident, q, seed, ots_type), ots_type)
            r = leaves + q
            self.tree[r] = H(ident, u32(r), D_LEAF, k)
        for r in range(leaves - 1, 0, -1):
            self.tree[r] = H(ident, u32(r), D_INTR, self.tree[2 * r], self.tree[2 * r + 1])

    def public(self):
        return u32(self.lms_type) + u32(self.ots_type) + self.ident + self.tree[1]

    def sign(self, q, message, c):
        ots = ots_sign(self.ident, q, ots_private(self.ident, q, self.seed, self.ots_type), self.ots_type, message, c)
        r = (1 << self.h) + q
        path = []
        while r > 1:
            path.append(self.tree[r ^ 1])
            r //= 2
        return u32(q) + ots + u32(self.lms_type) + b"".join(path)


def lms_sig_len(sig):
    """Length of the LMS signature at the start of `sig`, from its own type fields, or None."""
    if len(sig) < 8:
        return None
    ots_type = struct.unpack(">I", sig[4:8])[0]
    if ots_type not in OTS:
        return None
    p = OTS[ots_type][1]
    at = 4 + 4 + N * (p + 1)
    if len(sig) < at + 4:
        return None
    lms_type = struct.unpack(">I", sig[at:at + 4])[0]
    if lms_type not in LMS:
        return None
    return at + 4 + N * LMS[lms_type]


def lms_verify(pub, message, sig):
    """Algorithm 6a: verifies an LMS signature exactly (no trailing bytes)."""
    if len(pub) != 56:
        return False
    lms_type, ots_type = struct.unpack(">II", pub[:8])
    if lms_type not in LMS or ots_type not in OTS:
        return False
    ident, key = pub[8:24], pub[24:56]
    h = LMS[lms_type]
    p = OTS[ots_type][1]
    ots_len = 4 + N * (p + 1)
    if len(sig) != 4 + ots_len + 4 + N * h:
        return False
    q = struct.unpack(">I", sig[:4])[0]
    if q >= (1 << h) or struct.unpack(">I", sig[4 + ots_len:8 + ots_len])[0] != lms_type:
        return False
    kc = ots_candidate(ident, q, sig[4:4 + ots_len], ots_type, message)
    if kc is None:
        return False
    node = (1 << h) + q
    tmp = H(ident, u32(node), D_LEAF, kc)
    path = sig[8 + ots_len:]
    i = 0
    while node > 1:
        sib = path[N * i:N * (i + 1)]
        if node & 1:
            tmp = H(ident, u32(node // 2), D_INTR, sib, tmp)
        else:
            tmp = H(ident, u32(node // 2), D_INTR, tmp, sib)
        node //= 2
        i += 1
    return tmp == key


def hss_verify(pub, message, sig):
    """Section 6.3: HSS verification."""
    if len(pub) != 60 or len(sig) < 4:
        return False
    levels = struct.unpack(">I", pub[:4])[0]
    nspk = struct.unpack(">I", sig[:4])[0]
    if nspk + 1 != levels:
        return False
    key = pub[4:]
    rest = sig[4:]
    for _ in range(nspk):
        n = lms_sig_len(rest)
        if n is None or len(rest) < n + 56:
            return False
        lsig, next_pub, rest = rest[:n], rest[n:n + 56], rest[n + 56:]
        if not lms_verify(key, next_pub, lsig):
            return False
        key = next_pub
    return lms_verify(key, message, rest)
