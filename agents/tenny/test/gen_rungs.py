#!/usr/bin/env python3
"""Reads the ladder's rung curves from its own library source and checks every one of them.

usage: gen_rungs.py BellwetherCurves.sol [out.json]

Each rung must have p of the length rungBits says, P and Q on y^2 = x^3 + 7, and n * P the point at infinity.
The result, with the source's sha256, is printed as json and written to out.json when one is given.
"""
import hashlib
import json
import re
import sys


def bits_of(i):
    if i < 4:
        return [6, 8, 12, 16][i]
    if i < 6:
        return 8 * (i - 1)
    return 16 * (i - 3)


def add(p, A, B):
    if A is None:
        return B
    if B is None:
        return A
    if A[0] == B[0]:
        if (A[1] + B[1]) % p == 0:
            return None
        l = 3 * A[0] * A[0] * pow(2 * A[1], -1, p) % p
    else:
        l = (B[1] - A[1]) * pow(B[0] - A[0], -1, p) % p
    x = (l * l - A[0] - B[0]) % p
    return x, (l * (A[0] - x) - A[1]) % p


def mul(p, k, P):
    R = None
    while k:
        if k & 1:
            R = add(p, R, P)
        P = add(p, P, P)
        k >>= 1
    return R


def read(path):
    text = open(path).read()
    digest = hashlib.sha256(text.encode()).hexdigest()
    body = text.split("function rung(uint256 i)", 1)[1].split("function speedCurve", 1)[0]
    curves = {}
    for m in re.finditer(r"if \(i == (\d+)\)[^(]*\(\s*((?:0x[0-9a-fA-F]+\s*,?\s*)+)\)", body):
        idx = int(m.group(1))
        vals = [int(v, 16) for v in re.findall(r"0x[0-9a-fA-F]+", m.group(2))]
        if len(vals) != 6:
            sys.exit(f"rung {idx}: {len(vals)} values, expected 6")
        p, n, px, py, qx, qy = vals
        bits = bits_of(idx)
        if p.bit_length() != bits:
            sys.exit(f"rung {idx}: p is {p.bit_length()} bits, the library says {bits}")
        for name, (x, y) in (("P", (px, py)), ("Q", (qx, qy))):
            if (y * y - x * x * x - 7) % p != 0:
                sys.exit(f"rung {idx}: {name} is not on y^2 = x^3 + 7")
        if mul(p, n, (px, py)) is not None:
            sys.exit(f"rung {idx}: n * P is not the point at infinity")
        curves[str(idx)] = {"bits": bits, "p": str(p), "n": str(n), "P": [str(px), str(py)],
                            "Q": [str(qx), str(qy)]}
    if len(curves) < 20:
        sys.exit(f"only {len(curves)} rungs found in {path}")
    return {"source": "src/BellwetherCurves.sol", "sourceSha256": digest, "rungs": curves}


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    out = read(sys.argv[1])
    text = json.dumps(out, indent=1)
    if len(sys.argv) > 2:
        open(sys.argv[2], "w").write(text)
    print(text)


if __name__ == "__main__":
    main()
