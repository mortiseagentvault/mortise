"""Tenny's Raeto account: model calls within a daily budget, each one written to a ledger with its cost."""
import json
import math
import os
import urllib.error
import urllib.request

from common import SECRETS, Stop, mask, now, private_file, say, utc_day

def ledger_spent(path, cfg, day=None):
    """USD spent on `day` (today) by the calls in one Raeto ledger; a call of unknown cost counts raetoUnknownCostUsd.
    A ledger that exists but cannot be read stops the caller: spending must never be counted as zero by mistake."""
    day = day or utc_day()
    if not os.path.exists(path):
        d = os.path.dirname(path) or "."
        try:
            os.stat(d)
        except FileNotFoundError:
            return 0.0
        except OSError as e:
            raise Stop(f"cannot look for the Raeto ledger in {d}: {e}")
        if not os.access(d, os.R_OK | os.X_OK):
            raise Stop(f"cannot look for the Raeto ledger in {d}")
        return 0.0
    try:
        with open(path) as f:
            rows = [json.loads(x) for x in f if x.strip()]
        return sum(cfg["raetoUnknownCostUsd"] if x.get("costUsd") is None else float(x["costUsd"]) for x in rows
                   if x.get("day") == day)
    except (OSError, ValueError, AttributeError, TypeError, KeyError) as e:
        raise Stop(f"cannot read the Raeto ledger {path}: {e}")


class Raeto:
    def __init__(self, cfg, store):
        self.c, self.s = cfg, store
        self.key = private_file(cfg["raetoKeyFile"])
        SECRETS.append(self.key)

    def timeout(self):
        return 120

    def http(self, method, path, body=None):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.c["raetoApi"].rstrip("/") + path, data, method=method)
        req.add_header("authorization", "Bearer " + self.key)
        req.add_header("user-agent", "tenny/1")
        if data is not None:
            req.add_header("content-type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout()) as r:
                raw, status, headers = r.read(), r.status, dict(r.headers)
        except urllib.error.HTTPError as e:
            raise Stop(f"Raeto {path} answered HTTP {e.code}: {mask(e.read()[:400])}")
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            raise Stop(f"Raeto {path} failed: {mask(e)}")
        try:
            return status, json.loads(raw or b"null"), headers
        except ValueError:
            raise Stop(f"Raeto {path} answered HTTP {status} with no JSON")

    def me(self):
        return self.http("GET", "/v1/me")[1]

    def spent_today(self):
        """Today's spending on the key: the reports' ledger and the public API's (Ask) ledger together. A call whose
        cost is unknown (an error, or no usable x-raeto-cost) counts as raetoUnknownCostUsd."""
        root = self.c.get("stateDir", self.s.root)
        ask = os.path.realpath(os.path.join(root, "api", "raeto.jsonl"))
        paths = {os.path.realpath(p) for p in (os.path.join(self.s.root, "raeto.jsonl"),
                                               os.path.join(root, "raeto.jsonl"), ask)}
        # Ask's failed calls count at askUnknownCostUsd in both processes, so the reports and Ask agree on the total.
        ask_cfg = dict(self.c, raetoUnknownCostUsd=self.c.get("askUnknownCostUsd", self.c["raetoUnknownCostUsd"]))
        return sum(ledger_spent(p, ask_cfg if p == ask else self.c) for p in sorted(paths))

    def chat(self, messages, purpose):
        """Asks raetoModel; when that call fails (HTTP error, timeout), asks raetoFallbackModel once."""
        models = [self.c["raetoModel"]] + [m for m in [self.c.get("raetoFallbackModel")] if m]
        for i, model in enumerate(models):
            try:
                return self._chat(messages, purpose, model)
            except Stop as e:
                if i == len(models) - 1 or str(e).startswith("Raeto budget"):
                    raise
                say(f"Raeto {model} failed ({mask(e)}); asking {models[i + 1]}")

    def _chat(self, messages, purpose, model):
        spent = self.spent_today()
        if spent + self.c["raetoReserveUsd"] > self.c["raetoDailyUsd"]:
            raise Stop(f"Raeto budget: spent {spent:.6f} of {self.c['raetoDailyUsd']} USD today")
        body = {"model": model, "messages": messages, "temperature": 0, "max_tokens": self.c["raetoMaxTokens"]}
        row = {"day": utc_day(), "ts": now(), "purpose": purpose, "requestedModel": model, "costUsd": None}
        try:
            status, j, headers = self.http("POST", "/v1/chat/completions", body)
        except Stop as e:  # the server may have charged: the cost is unknown
            self.s.append("raeto.jsonl", dict(row, status="error", error=str(e)[:300]))
            raise
        h = {k.lower(): v for k, v in headers.items()}
        try:
            cost = float(h.get("x-raeto-cost", ""))
            cost = cost if math.isfinite(cost) and cost >= 0 else None
        except ValueError:
            cost = None
        j = j if isinstance(j, dict) else {}
        choice = (j.get("choices") or [{}])[0]
        text = str((choice.get("message") or {}).get("content") or "").strip()
        err = None if text else mask(j.get("error") or "no text in the answer")[:300]
        if text and choice.get("finish_reason") == "length":
            err = "the answer was cut off at raetoMaxTokens"
        self.s.append("raeto.jsonl", dict(row, status=status, model=j.get("model"), costUsd=cost, usage=j.get("usage"),
                                          **({"error": err} if err else {})))
        if err:
            raise Stop(f"Raeto {model} answered HTTP {status} without text: {err}")
        return text, cost, j.get("model"), model
