"""Speed-test curves into speed_curves.json: the next 8 qualifying primes below each paper prime, same rules as the
paper, base point from the label "Bellwether base". Needs cypari2, like derive_curves.py."""
import json
from pathlib import Path
from derive_curves import order, is_prime, nums_point, compressed, embedding_degree_ok

HERE = Path(__file__).resolve().parent

PER_SIZE = 8
paper = {r["bits"]: int(r["p"]) for r in json.load(open(HERE / "paper_curves.json"))}
out = []
for k in (144, 160, 176):
    p = paper[k] - 1
    found = 0
    while found < PER_SIZE:
        if p % 3 == 1 and is_prime(p):
            n = order(p)
            if n != p and is_prime(n):
                ok, _ = embedding_degree_ok(p, n)
                if ok:
                    G = nums_point("Bellwether base", p)
                    out.append({"bits": k, "index": found, "p": str(p), "n": str(n),
                                "G": compressed(G[0], G[1], p)})
                    found += 1
        p -= 1
    print(k, "done", flush=True)
json.dump(out, open(HERE / "speed_curves.json", "w"), indent=1)
print(len(out), "curves")
