"""Renting a GPU from Texel over x402, paid from Tenny's vault.

Texel takes a payment to its credits contract and starts the machine; the instance id is the key to it, so no
API key is stored. Minutes are bought in small blocks and extended from the same payer key, because unused
credits stay with the wallet that paid. Every answer Texel sends is written to the job log as it came, so a
field this code does not know about is visible rather than guessed at.
"""
import json
import os
import re
import shlex
import subprocess
import time

from common import Stop, mask
from x402pay import request


class Texel:
    def __init__(self, cfg, payer, log):
        self.api = cfg["texelApi"].rstrip("/")
        self.gpu = cfg["texelGpu"]
        self.c = cfg
        self.payer = payer
        self.log = log

    def _note(self, what, value):
        """Whatever the seller sent, masked: an answer of its may carry a credential this job never asked for."""
        self.log.append({"at": int(time.time()), "what": what, "value": json.loads(mask(json.dumps(value)))})

    def rent(self, minutes, ssh_public_key):
        """Buys `minutes` of the GPU. Returns the instance as Texel describes it."""
        body = {"gpu": self.gpu, "minutes": int(minutes), "sshKey": ssh_public_key}
        r = self.payer.pay(f"{self.api}/instances", "POST", body, max_value=self.c["x402MaxPaymentUsdg"])
        self._note("rent", {"status": r["status"], "body": r["body"][:2000], "collected": r["collected"],
                            "value": r["payment"]["value"], "fundingTx": r["fundingTx"]})
        took = "the payment was collected" if r["collected"] else "the payment was not collected"
        if r["status"] == 503:
            raise Stop(f"Texel has no free GPU of this kind right now; {took}")
        if r["status"] not in (200, 201):
            raise Stop(f"Texel refused the rental ({r['status']}), {took}: {mask(r['body'][:300])}")
        try:
            inst = json.loads(r["body"])
        except ValueError:
            raise Stop(f"Texel's answer is not json: {mask(r['body'][:300])}")
        inst = inst.get("instance", inst)
        if not inst.get("id"):
            raise Stop(f"Texel's answer names no instance id: {mask(r['body'][:300])}")
        return inst, r

    def get(self, instance_id):
        status, _, text = request(f"{self.api}/instances/{instance_id}")
        if status != 200:
            raise Stop(f"Texel answered {status} for instance {instance_id}: {mask(text[:300])}")
        try:
            out = json.loads(text)
        except ValueError:
            raise Stop(f"Texel's answer is not json: {mask(text[:300])}")
        return out.get("instance", out)

    def wait_ssh(self, instance_id, seconds=420):
        """Waits for the instance to carry ssh details. Returns (host, port, user) and the whole answer."""
        until = time.time() + seconds
        last = None
        while time.time() < until:
            last = self.get(instance_id)
            if last.get("ssh"):
                self._note("ready", last)
                return ssh_target(last["ssh"]), last
            time.sleep(5)
        self._note("not ready", last)
        raise Stop(f"instance {instance_id} carried no ssh details within {seconds} seconds")

    def add_minutes(self, instance_id, minutes, max_value=None):
        """More minutes on a running instance. `max_value` is what the caller will pay for them; the owner's own
        per-payment limit still applies above it."""
        r = self.payer.pay(f"{self.api}/instances/{instance_id}/minutes", "POST", {"minutes": int(minutes)},
                           max_value=min(max_value or self.c["x402MaxPaymentUsdg"], self.c["x402MaxPaymentUsdg"]))
        self._note("minutes", {"status": r["status"], "body": r["body"][:1000], "value": r["payment"]["value"],
                               "fundingTx": r["fundingTx"]})
        if r["status"] not in (200, 201):
            raise Stop(f"Texel refused more minutes ({r['status']}): {mask(r['body'][:300])}")
        return r

    def terminate(self, instance_id):
        status, _, text = request(f"{self.api}/instances/{instance_id}/terminate", "POST", {})
        self._note("terminate", {"status": status, "body": text[:500]})
        return status, text


def ssh_target(ssh):
    """Host, port and user, from the ssh field however Texel sends it: an object, or an ssh command line."""
    if isinstance(ssh, dict):
        host = ssh.get("host") or ssh.get("hostname") or ssh.get("ip") or ssh.get("address")
        port = int(ssh.get("port") or 22)
        user = ssh.get("user") or ssh.get("username") or "root"
        if host:
            return host, port, user
        ssh = ssh.get("command") or ssh.get("cmd") or ""
    if isinstance(ssh, str) and ssh.strip():
        parts = shlex.split(ssh)
        host, port, user = None, 22, "root"
        it = iter(range(len(parts)))
        for i in it:
            tok = parts[i]
            if tok == "-p" and i + 1 < len(parts):
                port = int(parts[i + 1])
            elif tok.startswith("-p") and tok[2:].isdigit():
                port = int(tok[2:])
            elif "@" in tok and not tok.startswith("-"):
                user, host = tok.split("@", 1)
            elif re.fullmatch(r"[A-Za-z0-9.\-]+\.[A-Za-z0-9.\-]+|\d+\.\d+\.\d+\.\d+", tok) and host is None \
                    and tok not in ("ssh",):
                host = tok
        if host:
            return host, port, user
    raise Stop(f"Texel's ssh details are in a shape this code does not know: {json.dumps(ssh)[:300]}")


class Remote:
    """One ssh session to the rented machine, with a key made for this rental alone."""

    def __init__(self, work, host, port, user, timeout=1800):
        self.key = os.path.join(work, "id_ed25519")
        self.known = os.path.join(work, "known_hosts")
        self.host, self.port, self.user, self.timeout = host, port, user, timeout

    @staticmethod
    def make_key(work):
        key = os.path.join(work, "id_ed25519")
        for p in (key, key + ".pub"):
            if os.path.exists(p):
                os.remove(p)
        r = subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-C", "tenny-rung", "-f", key],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise Stop(f"ssh-keygen failed: {r.stderr.strip()[:300]}")
        os.chmod(key, 0o600)
        return open(key + ".pub").read().strip()

    def _opts(self):
        return ["-i", self.key, "-o", "IdentitiesOnly=yes", "-o", "StrictHostKeyChecking=accept-new",
                "-o", f"UserKnownHostsFile={self.known}", "-o", "ConnectTimeout=15",
                "-o", "ServerAliveInterval=30", "-o", "BatchMode=yes"]

    def wait(self, seconds=300):
        until = time.time() + seconds
        while time.time() < until:
            try:
                r = subprocess.run(["ssh", *self._opts(), "-p", str(self.port), f"{self.user}@{self.host}",
                                    "true"], capture_output=True, text=True, timeout=60)
            except subprocess.TimeoutExpired:
                continue
            if r.returncode == 0:
                return
            time.sleep(5)
        raise Stop(f"no ssh to {self.user}@{self.host}:{self.port} within {seconds} seconds")

    def run(self, command, timeout=None):
        try:
            r = subprocess.run(["ssh", *self._opts(), "-p", str(self.port), f"{self.user}@{self.host}", command],
                               capture_output=True, text=True, timeout=timeout or self.timeout)
        except subprocess.TimeoutExpired as e:
            raise Stop(f"the rented machine did not answer within {timeout or self.timeout} seconds: "
                       f"{mask((e.stdout or b'').decode('utf-8', 'replace')[-200:])}")
        return r.returncode, r.stdout, r.stderr

    def put(self, paths, target="."):
        cmd = ["scp", *self._opts(), "-P", str(self.port), *paths, f"{self.user}@{self.host}:{target}"]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
        except subprocess.TimeoutExpired:
            raise Stop("copying the walk program to the rented machine timed out")
        if r.returncode != 0:
            raise Stop(f"scp failed: {r.stderr.strip()[:300]}")
