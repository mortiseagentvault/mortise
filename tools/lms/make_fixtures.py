"""Writes test/fixtures/lms.json: the RFC 8554 Appendix F cases and HSS vectors at candidate Mortise parameters.

Run from the repository root: python3 tools/lms/make_fixtures.py
"""
import hashlib, json, os, struct, sys
sys.path.insert(0, os.path.dirname(__file__))
import lms

def det(label):
    return hashlib.sha256(label.encode()).digest()

def hss_vector(name, specs, q_list, message):
    keys = [lms.LmsKey(t, o, det(f"{name}/id/{d}")[:16], det(f"{name}/seed/{d}")) for d, (t, o) in enumerate(specs)]
    sig = struct.pack(">I", len(keys) - 1)
    for depth, key in enumerate(keys):
        c = det(f"{name}/c/{depth}/{q_list[depth]}")
        if depth + 1 < len(keys):
            nxt = keys[depth + 1].public()
            sig += key.sign(q_list[depth], nxt, c) + nxt
        else:
            sig += key.sign(q_list[depth], message, c)
    pub = struct.pack(">I", len(keys)) + keys[0].public()
    assert lms.hss_verify(pub, message, sig)
    return {"name": name, "public_key": pub.hex(), "message": message.hex(), "signature": sig.hex(), "q": q_list}

rfc = json.load(open(os.path.join(os.path.dirname(__file__), "rfc8554.json")))["cases"]
out = []
for c in rfc:
    pub, msg, sig = (bytes.fromhex(c[k]) for k in ("public_key", "message", "signature"))
    assert lms.hss_verify(pub, msg, sig), f"RFC 8554 case {c['case']}"
    out.append({"name": f"rfc8554-case{c['case']}", "public_key": c["public_key"], "message": c["message"],
                "signature": c["signature"], "q": []})
msg = det("mortise userOpHash")
out.append(hss_vector("l2-h10w4-h10w4", [(6, 3), (6, 3)], [5, 1023], msg))
out.append(hss_vector("l2-h10w2-h10w2", [(6, 2), (6, 2)], [5, 1023], msg))
out.append(hss_vector("l1-h10w4", [(6, 3)], [700], msg))
out.append(hss_vector("l1-h15w4", [(7, 3)], [32767], msg))
json.dump(out, open("test/fixtures/lms.json", "w"), indent=1)
