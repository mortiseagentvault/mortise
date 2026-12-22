"""What every Tenny job shares: output that never shows a secret, the config, secret files, the state folder and
the run lock."""
import datetime
import fcntl
import json
import os
import re
import time

HERE = os.path.dirname(os.path.abspath(__file__))
DAY = 86400

SECRETS = []


def mask(s):
    s = str(s)
    for x in SECRETS:
        if x:
            s = s.replace(x, "<hidden>")
    return re.sub(r"(https?://[^/\s]+)/v2/[^\s)\"']*", r"\1/v2/<hidden>", s)


def say(s=""):
    print(mask(s), flush=True)


class Stop(Exception):
    pass


def now():
    return int(time.time())


def utc_day(ts=None):
    return datetime.datetime.fromtimestamp(now() if ts is None else ts, datetime.timezone.utc).strftime("%Y-%m-%d")


def eth(wei):
    return f"{wei / 10**18:.6f}"


def load_config():
    path = os.environ.get("TENNY_CONFIG", os.path.join(HERE, "tenny.json"))
    with open(path) as f:
        cfg = json.load(f)
    with open(os.path.join(HERE, "speed_curves.json")) as f:
        cfg["primes"] = json.load(f)["p"]
    return cfg


def private_file(path):
    """Reads a secret file that only its owner can read."""
    st = os.stat(path)
    if st.st_mode & 0o077:
        raise Stop(f"{path} is readable by group or others")
    if st.st_uid != os.getuid():
        raise Stop(f"{path} belongs to another user")
    with open(path) as f:
        return f.read().strip()


def rpc_url(cfg):
    """The Alchemy URL from the env file, without running it as a shell script."""
    if cfg.get("rpcUrl"):
        return cfg["rpcUrl"]
    for line in private_file(cfg["rpcEnvFile"]).splitlines():
        m = re.match(r"^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*\s*=\s*['\"]?(https://[^'\"\s]+)['\"]?\s*$", line)
        if m and cfg["rpcHost"] in m.group(1):
            return m.group(1)
    raise Stop(f"no {cfg['rpcHost']} URL in {cfg['rpcEnvFile']}")


class Store:
    """state.json written atomically; jsonl files appended and synced."""

    def __init__(self, root):
        self.root = root
        os.makedirs(root, mode=0o700, exist_ok=True)
        self.path = os.path.join(root, "state.json")

    def load(self):
        if not os.path.exists(self.path):
            return {}
        with open(self.path) as f:
            return json.load(f)

    def save(self, state):
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(state, f, indent=1, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.path)

    def append(self, name, rec):
        with open(os.path.join(self.root, name), "a") as f:
            f.write(json.dumps(rec, sort_keys=True) + "\n")
            f.flush()
            os.fsync(f.fileno())

    def lines(self, name):
        p = os.path.join(self.root, name)
        if not os.path.exists(p):
            return []
        with open(p) as f:
            return [json.loads(x) for x in f if x.strip()]


def lock(store, wait):
    f = open(os.path.join(store.root, "run.lock"), "w")
    deadline = time.time() + wait
    while True:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return f
        except BlockingIOError:
            if time.time() >= deadline:
                return None
            time.sleep(1)
