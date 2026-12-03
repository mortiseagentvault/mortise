"""Writes test/fixtures/quantum-keys.json: HSS test keys (L=2, LMS_SHA256_M32_H10, LMOTS_SHA256_N32_W4) for the
Solidity test signer. For each key it stores the top public key and, for a few top leaves q0, the bottom key
(I, SEED, the 1024 leaf hashes of its tree) with the top-level signature on that bottom public key. A sample full
signature lets the Solidity signer be checked byte for byte against tools/lms/lms.py.

Run from the repository root: python3 tools/lms/make_quantum_keys.py
"""
import hashlib, json, os, struct, sys
sys.path.insert(0, os.path.dirname(__file__))
import lms

LMS_TYPE, OTS_TYPE = 6, 3

def det(label):
    return hashlib.sha256(label.encode()).digest()

def child(top, q0):
    # Bottom key for top leaf q0, derived from the top key: never reused across top leaves or keys.
    ident = lms.H(top.ident, lms.u32(q0), b"\xff\xfe", b"\xff", top.seed)[:16]
    seed = lms.H(top.ident, lms.u32(q0), b"\xff\xff", b"\xff", top.seed)
    return lms.LmsKey(LMS_TYPE, OTS_TYPE, ident, seed)

def key_entry(name, q0s):
    top = lms.LmsKey(LMS_TYPE, OTS_TYPE, det(f"{name}/id")[:16], det(f"{name}/seed"))
    entry = {"name": name, "id": "0x" + top.ident.hex(), "root": "0x" + top.tree[1].hex(), "bottoms": []}
    for q0 in q0s:
        b = child(top, q0)
        pub = b.public()
        top_sig = top.sign(q0, pub, det(f"{name}/c/{q0}"))
        assert lms.lms_verify(top.public(), pub, top_sig)
        entry["bottoms"].append({
            "q0": q0,
            "id": "0x" + b.ident.hex(),
            "seed": "0x" + b.seed.hex(),
            "leaves": ["0x" + b.tree[1024 + i].hex() for i in range(1024)],
            "top": "0x" + (struct.pack(">I", 1) + top_sig + pub).hex(),
        })
    return entry, top

keys = []
a, top_a = key_entry("owner", [0, 1, 1023])
keys.append(a)
keys.append(key_entry("rotated", [0])[0])
keys.append(key_entry("recovered", [0])[0])
keys.append(key_entry("agent", [0, 1023])[0])
keys.append(key_entry("agent-rotated", [0])[0])

# Sample: owner key, q0 = 1, q1 = 7, message 32 bytes, C as the Solidity signer derives it.
q0, q1 = 1, 7
msg = det("sample message")
b = child(top_a, q0)
c = lms.H(b.seed, lms.u32(q1), msg)
sample = struct.pack(">I", 1) + top_a.sign(q0, b.public(), det(f"owner/c/{q0}")) + b.public() + b.sign(q1, msg, c)
pub = struct.pack(">I", 2) + top_a.public()
assert lms.hss_verify(pub, msg, sample) and len(sample) == 5076
out = {"keys": keys, "sample": {"key": "owner", "q0": q0, "q1": q1, "message": "0x" + msg.hex(),
                                 "signature": "0x" + sample.hex()}}
json.dump(out, open("test/fixtures/quantum-keys.json", "w"))

