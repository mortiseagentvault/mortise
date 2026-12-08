"""Regenerate the 'Brace for impact' (arXiv 2508.14011) challenge curves into paper_curves.json and compare them
with the values printed in the paper. Needs PARI/GP through cypari2 (pip install cypari2)."""
import hashlib, json, sys
from pathlib import Path
import cypari2

pari = cypari2.Pari()
pari.allocatemem(2 * 10**9)
HERE = Path(__file__).resolve().parent

SIZES = [6, 8, 12, 16, 24, 32] + list(range(48, 257, 16))
SECP256K1_P = 2**256 - 2**32 - 977


def order(p):
    return int(pari(f"ellcard(ellinit([0,7],{p}))"))


def is_prime(x):
    return bool(pari(f"isprime({x})"))


def first_curve(k):
    if k == 256:
        p = SECP256K1_P
        return p, order(p)
    if k in (6, 8, 12, 16):
        p = 2 ** (k - 1)
        step = 1
    else:
        p = 2 ** k - 1
        step = -1
    while 2 ** (k - 1) <= p < 2 ** k:
        if is_prime(p):
            n = order(p)
            if n != p and is_prime(n):
                return p, n
        p += step
    raise RuntimeError(f"no curve for {k}")


def sqrt_mod(a, p):
    return int(pari(f"lift(sqrt(Mod({a},{p})))"))


def nums_point(label, p):
    h = int.from_bytes(hashlib.sha256(label.encode()).digest(), "big") % p
    d = 0
    while True:
        x = (h + d) % p
        rhs = (x ** 3 + 7) % p
        if rhs == 0 or pow(rhs, (p - 1) // 2, p) == 1:
            y = sqrt_mod(rhs, p)
            if y > (p - 1) // 2:
                y = p - y
            return x, y, d
        d += 1


def compressed(x, y, p):
    size = (p.bit_length() + 7) // 8
    return ("02" if y % 2 == 0 else "03") + x.to_bytes(size, "big").hex().upper()


def embedding_degree_ok(p, n, bound=1000):
    v = 1
    for k in range(1, bound + 1):
        v = v * p % n
        if v == 1:
            return False, k
    return True, None


def main():
    rows = []
    for k in SIZES:
        p, n = first_curve(k)
        P = nums_point("Quantum", p)
        Q = nums_point("Challenge", p)
        on_curve = all((y * y - x ** 3 - 7) % p == 0 for x, y, _ in (P, Q))
        emb_ok, emb_k = embedding_degree_ok(p, n)
        rows.append({
            "bits": k, "p": str(p), "n": str(n),
            "P": compressed(P[0], P[1], p), "Q": compressed(Q[0], Q[1], p),
            "p_mod_3": p % 3, "n_prime": is_prime(n), "n_ne_p": n != p,
            "on_curve": on_curve, "embedding_degree_gt_1000": emb_ok, "small_embedding_k": emb_k,
        })
        print(k, "done", file=sys.stderr, flush=True)

    json.dump(rows, open(HERE / "paper_curves.json", "w"), indent=1)

    from paper_rendered import RENDERED as paper  # read from the rendered PDF, Appendix A
    for r in rows:
        flags = all([r["p_mod_3"] == 1, r["n_prime"], r["n_ne_p"], r["on_curve"], r["embedding_degree_gt_1000"]])
        match = ""
        if r["bits"] in paper:
            match = " paper_match=" + str((r["p"], r["n"], r["P"], r["Q"]) == paper[r["bits"]])
        print(f'{r["bits"]:4d} checks_ok={flags}{match} P={r["P"]}')


if __name__ == "__main__":
    main()
