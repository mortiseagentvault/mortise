#!/usr/bin/env python3
"""Serves Tenny's API on 127.0.0.1 from a state folder, for the SDK and MCP tests. With --canned, Ask answers with
a fixed text through the real answer checks instead of calling Raeto.

  serve_local.py --state DIR --port N [--rpc-url URL] [--canned]
"""
import argparse
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import common  # noqa: E402
import tenny_api as A  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--state", required=True)
ap.add_argument("--port", type=int, required=True)
ap.add_argument("--rpc-url")
ap.add_argument("--canned", action="store_true")
a = ap.parse_args()
cfg = common.load_config()
cfg["stateDir"] = a.state
if a.rpc_url:
    cfg["apiRpcUrl"] = a.rpc_url
if a.canned:
    kf = os.path.join(tempfile.mkdtemp(), "k")
    with open(kf, "w") as f:
        f.write("rk_test_not_a_key")
    os.chmod(kf, 0o600)
    cfg["raetoKeyFile"] = kf
app = A.build(cfg)
if a.canned:
    app.asker.raeto.http = lambda method, path, body=None: (200, {"model": "canned", "choices": [{"finish_reason": "stop",
        "message": {"content": json.dumps({"topics": ["tenny"], "pages": ["https://docs.mortiseagentvault.xyz/agents/tenny/"]})}}]},
        {"x-raeto-cost": "0"})
    app.live.credit = lambda: {"balanceUsd": 39.9}
srv = A.Server(("127.0.0.1", a.port), A.handler(app), 32)
print(f"serving on {a.port}", flush=True)
srv.serve_forever()
