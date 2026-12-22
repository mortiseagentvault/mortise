#!/usr/bin/env python3
"""Tenny's public API and page, for people and for other agents.

  tenny_api.py serve    listen on apiHost:apiPort (127.0.0.1 only; Cloudflare Tunnel brings the public traffic)

  GET  /api/v1                       what this API serves
  GET  /api/v1/status                Bellwether, today's speed tests, Tenny's gas, lease, pause and Raeto credit
  GET  /api/v1/reports               days with a report;  /api/v1/reports/latest, /api/v1/reports/<day>
  GET  /api/v1/exposure              days with a map;     /api/v1/exposure/latest, /api/v1/exposure/<day>
  GET  /api/v1/vault/<address>       is this address a vault locked with post-quantum keys, its Bellwether level, paused
  POST /api/v1/ask {"question": "..."}  a model picks topics and docs pages; Tenny writes the answer from the data
  GET  /llms.txt                     the same list for language models; GET / the page

Every number comes from the chain or from Tenny's own files. The exposure map is served as totals only, as it is
written; this API never names who holds a right. Ask has its own daily budget inside Tenny's Raeto budget.
"""
import ipaddress
import json
import os
from collections import OrderedDict
import re
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # python3 -I leaves the script's folder out
from api_data import ApiRpc, Busy, Files, Live, now, public_exposure, public_report  # noqa: E402
from ask import Asker, AskRaeto  # noqa: E402
from common import Stop, Store, load_config, mask, say  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))


# ---------------------------------------------------------------- rate limits

def client_key(ip, v6_prefix=64):
    """One key per IPv4 address, and per IPv6 block: a /64 is what one subscriber usually holds, a /48 what one site
    can get for free, so questions, which cost money, count per /48."""
    try:
        a = ipaddress.ip_address(ip.strip())
    except ValueError:
        return "bad"
    if a.version == 6:
        if a.ipv4_mapped:
            return str(a.ipv4_mapped)
        return str(ipaddress.ip_network(f"{a}/{v6_prefix}", strict=False))
    return str(a)


class Limits:
    """Sliding windows per key. Each kind of key (the part before the colon) keeps at most `cap` senders; past that
    the sender seen longest ago is forgotten, so a flood of new senders never locks anyone out."""

    def __init__(self, cap=50000):
        self.lock = threading.Lock()
        self.cap = cap
        self.kinds = {}

    def allow(self, key, n, seconds):
        t = now()
        kind = key.split(":", 1)[0]
        with self.lock:
            hits = self.kinds.setdefault(kind, OrderedDict())
            q = [x for x in hits.get(key, ()) if t - x < seconds]
            if len(q) >= n:
                hits[key] = q
                hits.move_to_end(key)
                return False
            q.append(t)
            hits[key] = q
            hits.move_to_end(key)
            while len(hits) > self.cap:
                hits.popitem(last=False)
            return True

    def undo(self, key):
        """Gives back the last use of `key`, for a request that got no answer."""
        with self.lock:
            q = self.kinds.get(key.split(":", 1)[0], {}).get(key)
            if q:
                q.pop()


# ---------------------------------------------------------------- HTTP

INDEX = {
    "name": "Tenny, the agent of Mortise on Robinhood Chain",
    "endpoints": {
        "GET /api/v1/status": "Bellwether signal, Tenny's gas, lease, vault pause and Raeto credit, live; the latest report",
        "GET /api/v1/reports": "days with a daily report",
        "GET /api/v1/reports/latest": "the latest daily report",
        "GET /api/v1/reports/{YYYY-MM-DD}": "the daily report of that day (UTC)",
        "GET /api/v1/exposure": "days with a quantum exposure map",
        "GET /api/v1/exposure/latest": "the latest exposure map of Robinhood Chain (totals only, a lower bound)",
        "GET /api/v1/exposure/{YYYY-MM-DD}": "the exposure map of that day",
        "GET /api/v1/vault/{address}": "whether an address is a vault locked with post-quantum keys, its Bellwether "
                                       "level and pause state, read live",
        "POST /api/v1/ask": "{\"question\": \"...\"} an answer Tenny writes from its data and the docs index, with "
                            "its sources; a question naming other addresses is answered from their vault checks alone",
    },
    "limits": "120 requests a minute per sender; Ask: 5 an hour and 20 a day per sender, a limit for everyone "
              "together, and a daily budget",
    "sdk": "npm @mortiseagentvault/sdk", "mcp": "npm @mortiseagentvault/mcp",
    "docs": "https://docs.mortiseagentvault.xyz/",
}


def llms_txt():
    lines = ["# Tenny", "", "> " + INDEX["name"] + ". Every number comes from the chain; the exposure map is "
             "published as totals only.", "", "## API (base https://tenny.mortiseagentvault.xyz)", ""]
    lines += [f"- {k}: {v}" for k, v in INDEX["endpoints"].items()]
    lines += ["", "Limits: " + INDEX["limits"], "", "SDK and MCP: " + INDEX["sdk"] + ", " + INDEX["mcp"],
              "Docs: " + INDEX["docs"], ""]
    return "\n".join(lines)


class App:
    def __init__(self, cfg, files, live, asker, web_dir):
        self.c, self.f, self.live, self.asker, self.web = cfg, files, live, asker, web_dir
        self.limits = Limits()

    def route(self, method, path, body, client):
        """(status, content type, bytes, cache seconds)."""
        path = path.split("?", 1)[0]
        sender = client_key(client)
        if method in ("GET", "OPTIONS") and not self.limits.allow("g:" + sender, 120, 60):
            return err(429, "too many requests")
        if method == "GET":
            if path in ("/api/v1", "/api/v1/"):
                return ok(INDEX, 3600)
            if path == "/api/v1/status":
                rep = self.f.latest_report()
                exp = self.f.exposure()
                s = dict(self.live.status(), raetoCredit=self.live.credit(),
                         askBudget={"dailyUsd": self.c["askDailyUsd"],
                                    "spentTodayUsd": round(self.asker.raeto.ask_spent_today(), 6)},
                         latestReport=public_report(rep, self.c["explorer"]) if rep else None,
                         exposureMapDay=exp.get("day") if exp else None)
                if s["latestReport"]:
                    s["latestReport"].pop("text", None)
                return ok(s, 30)
            m = re.fullmatch(r"/api/v1/(reports|exposure)(?:/(latest|\d{4}-\d{2}-\d{2}))?/?", path)
            if m:
                kind, which = m.groups()
                if kind == "reports":
                    if which is None:
                        return ok({"days": self.f.days("reports", "report.txt")}, 300)
                    r = self.f.latest_report() if which == "latest" else self.f.report(which)
                    return ok(public_report(r, self.c["explorer"]), 300) if r else err(404, "no report for that day")
                if which is None:
                    return ok({"days": self.f.days("exposure", None)}, 300)
                x = self.f.exposure(None if which == "latest" else which)
                return ok(public_exposure(x), 300) if x else err(404, "no exposure map for that day")
            m = re.fullmatch(r"/api/v1/vault/(0x[0-9a-fA-F]{40})/?", path)
            if m:
                if not self.live.fresh("vault:" + m.group(1).lower()) and not self.limits.allow("v:" + sender, 20, 60):
                    return err(429, "too many new addresses from this sender; try again in a minute")
                return ok(self.live.vault(m.group(1)), 60)
            if path == "/llms.txt":
                return 200, "text/plain; charset=utf-8", llms_txt().encode(), 3600
            if path in ("/", "/index.html"):
                return static(self.web, "index.html", "text/html; charset=utf-8")
            m = re.fullmatch(r"/([a-z0-9-]+\.(?:css|js|svg|png|webp|ico|woff2))", path)
            if m:
                return static(self.web, m.group(1), None)
            return err(404, "not found")
        if method == "POST" and path == "/api/v1/ask":
            try:
                q = json.loads(body.decode("utf-8")).get("question")
            except (ValueError, AttributeError, UnicodeDecodeError):
                return err(400, "send JSON: {\"question\": \"...\"}")
            if not isinstance(q, str) or not q.strip():
                return err(400, "the question is empty")
            q = re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", " ", q).strip()
            if len(q) > self.c["askMaxChars"]:
                return err(400, f"the question is longer than {self.c['askMaxChars']} characters")
            asker = client_key(client, 48)
            everyone = "a:all" if self.asker.uses_model(q) else "b:all"  # address questions cost no model call
            if not self.limits.allow(everyone, self.c["askPerHour"] * (1 if everyone == "a:all" else 10), 3600):
                return err(503, "Tenny has had many questions this hour; try again later")
            used = [everyone]
            for key, n, seconds in (("ah:" + asker, 5, 3600), ("ad:" + asker, 20, 86400)):
                if not self.limits.allow(key, n, seconds):
                    for k in used:
                        self.limits.undo(k)
                    return err(429, "too many questions from this sender; try again later")
                used.append(key)
            try:
                return ok(self.asker.ask(q), 0)
            except (Busy, Stop):
                if self.asker.raeto.calls() == 0:  # no answer and nothing paid: the question does not count
                    for k in used:
                        self.limits.undo(k)
                raise
        if method == "OPTIONS":
            return 204, "text/plain", b"", 86400
        return err(405, "method not allowed")


def ok(obj, cache):
    return 200, "application/json", json.dumps(obj, indent=1, sort_keys=True, default=str).encode(), cache


def err(code, msg):
    return code, "application/json", json.dumps({"error": msg}).encode(), 0


TYPES = {"css": "text/css", "js": "text/javascript", "svg": "image/svg+xml", "png": "image/png",
         "webp": "image/webp", "ico": "image/x-icon",
         "woff2": "font/woff2"}


def static(root, name, ctype):
    p = os.path.join(root, name)
    try:
        with open(p, "rb") as f:
            data = f.read()
    except OSError:
        return err(404, "not found")
    return 200, ctype or TYPES[name.rsplit(".", 1)[1]], data, 300


class Server(ThreadingHTTPServer):
    """At most `slots` requests at once; one more is told the server is busy and closed at once."""
    daemon_threads = True
    BUSY = json.dumps({"error": "the server is busy; try again in a few seconds"}).encode()

    def __init__(self, addr, handler_class, slots):
        super().__init__(addr, handler_class)
        self.slots = threading.BoundedSemaphore(slots)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            try:
                request.sendall(b"HTTP/1.0 503 Service Unavailable\r\ncontent-type: application/json\r\n"
                                b"access-control-allow-origin: *\r\ncache-control: no-store\r\n"
                                b"content-length: " + str(len(self.BUSY)).encode() + b"\r\n\r\n" + self.BUSY)
            except OSError:
                pass
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()


def handler(app, read_seconds=15):
    class H(BaseHTTPRequestHandler):
        server_version = "tenny/1"
        sys_version = ""
        timeout = 10

        def setup(self):
            super().setup()
            # the request line, headers and body must arrive within read_seconds: a slow sender holds no thread
            self.armed = True
            self.arm_lock = threading.Lock()
            self.watchdog = threading.Timer(read_seconds, self.cut)
            self.watchdog.daemon = True
            self.watchdog.start()

        def cut(self):
            with self.arm_lock:
                if not self.armed:
                    return
                self.armed = False
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

        def disarm(self):
            """True when the request was read in time; from then on the watchdog never cuts it."""
            self.watchdog.cancel()
            with self.arm_lock:
                was, self.armed = self.armed, False
            return was

        def finish(self):
            self.disarm()
            try:
                super().finish()
            except OSError:
                pass

        def log_message(self, *args):  # no addresses or questions in the logs
            pass

        def client(self):
            return self.headers.get("CF-Connecting-IP") or self.client_address[0]

        def send(self, status, ctype, data, cache):
            self.send_response(status)
            self.send_header("content-type", ctype)
            self.send_header("content-length", str(len(data)))
            self.send_header("cache-control", f"public, max-age={cache}" if cache and status < 400 else "no-store")
            self.send_header("access-control-allow-origin", "*")
            self.send_header("access-control-allow-methods", "GET, POST, OPTIONS")
            self.send_header("access-control-allow-headers", "content-type")
            self.send_header("access-control-max-age", "86400")
            self.send_header("x-content-type-options", "nosniff")
            self.send_header("referrer-policy", "no-referrer")
            if ctype.startswith("text/html"):
                self.send_header("content-security-policy", "default-src 'self'; img-src 'self' data:; "
                                 "style-src 'self'; font-src 'self'; script-src 'self'; connect-src 'self'; "
                                 "base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(data)

        def run(self, method, body=b""):
            if not self.disarm():
                return  # cut off: the request came too late
            try:
                try:
                    out = app.route(method, self.path, body, self.client())
                except Busy as e:
                    out = err(503, str(e))
                except Stop as e:
                    say(f"request {method} {re.sub(r'0x[0-9a-fA-F]+', '0x..', self.path.split('?')[0])[:60]} stopped: "
                        f"{re.sub(r'0x[0-9a-fA-F]{40}', '0x..', mask(e))[:300]}")
                    out = err(502, "the chain or the model did not answer; try again later")
                except Exception as e:  # noqa: BLE001 - one bad request never stops the server
                    say(f"request failed: {type(e).__name__}: {mask(e)[:200]}")
                    out = err(500, "internal error")
                self.send(*out)
            except OSError:
                pass  # the client left or stalled

        def do_GET(self):
            self.run("GET")

        def do_HEAD(self):
            self.run("GET")

        def do_OPTIONS(self):
            self.run("OPTIONS")

        def refuse(self):
            if self.disarm():
                self.send(*err(405, "method not allowed"))

        do_PUT = do_DELETE = do_PATCH = refuse

        def do_POST(self):
            raw = self.headers.get("content-length")
            if raw is None or not re.fullmatch(r"[0-9]{1,7}", raw.strip()):
                if self.disarm():
                    self.send(*err(411 if raw is None else 400, "send a valid content-length"))
                return
            n = int(raw.strip())
            if n > 4096:
                if self.disarm():
                    self.send(*err(413, "the request is too large"))
                return
            try:
                body = self.rfile.read(n)
            except OSError:
                return
            if len(body) != n:
                return  # cut off or too slow
            self.run("POST", body)
    return H


def build(cfg):
    rpc = ApiRpc(cfg["apiRpcUrl"], cfg["apiRpcPerSecond"], cfg["apiRpcBurst"])
    vault_rpc = ApiRpc(cfg["apiRpcUrl"], cfg["apiVaultRpcPerSecond"], cfg["apiVaultRpcBurst"])
    raeto = AskRaeto(cfg, Store(os.path.join(cfg["stateDir"], "api")))
    raeto.spent_today()  # both ledgers must be readable: spending is never counted as zero by mistake
    files = Files(cfg)
    live = Live(cfg, rpc, raeto, vault_rpc)
    with open(os.path.join(HERE, "web", "docs-index.txt")) as f:
        docs = f.read()
    return App(cfg, files, live, Asker(cfg, files, live, raeto, docs), os.path.join(HERE, "web"))


def main():
    if len(sys.argv) != 2 or sys.argv[1] != "serve":
        sys.exit(__doc__)
    cfg = load_config()
    try:
        app = build(cfg)
    except (Stop, OSError) as e:
        say(f"STOPPED: {mask(e)}")
        sys.exit(1)
    srv = Server((cfg["apiHost"], cfg["apiPort"]), handler(app), cfg["apiMaxRequests"])
    say(f"Tenny API on http://{cfg['apiHost']}:{cfg['apiPort']}")
    srv.serve_forever()


if __name__ == "__main__":
    main()
