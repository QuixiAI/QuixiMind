"""One serialized connection per provider. Keep host credentials out of child environments."""

import json
import os
import subprocess
import threading
import urllib.request
from urllib.parse import urlsplit

from agent.secret_scope import get_secret


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


class Bridge:
    def __init__(self, directory, owner, config):
        self.directory = directory
        self.owner = owner
        self.config = config
        self.url = config.get("http_url", "").rstrip("/")
        self.token = get_secret("QUIXIMIND_TOKEN") if self.url else None
        if self.url:
            u = urlsplit(self.url)
            if (
                u.username
                or u.password
                or u.query
                or u.fragment
                or not u.hostname
                or not (
                    u.scheme == "https"
                    or (
                        u.scheme == "http"
                        and u.hostname in ("localhost", "127.0.0.1", "::1")
                    )
                )
            ):
                raise ValueError("Require HTTPS or loopback")
        self.proc = None
        self.lock = threading.Lock()
        self.serial = 0
        self.closed = False

    def _send(self, method, params, notify=False):
        self.serial += 1
        data = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notify:
            data["id"] = self.serial
        self.proc.stdin.write(json.dumps(data) + "\n")
        self.proc.stdin.flush()
        if notify:
            return
        while line := self.proc.stdout.readline():
            reply = json.loads(line)
            if reply.get("id") == self.serial:
                if "error" in reply or reply["result"].get("isError"):
                    raise RuntimeError("QuixiMind request failed")
                return reply["result"]
        raise EOFError("QuixiMind stopped")

    def call(self, name, **args):
        args["namespace"] = "hermes-" + self.owner
        if self.config.get("project"):
            args["project_id"] = self.config["project"]
        with self.lock:
            if self.closed:
                raise RuntimeError("Closed")
            if self.url:
                token = self.token
                req = urllib.request.Request(
                    self.url + "/" + name,
                    json.dumps(args).encode(),
                    {
                        "Content-Type": "application/json",
                        "Authorization": "Bearer " + token,
                    },
                )
                with urllib.request.build_opener(NoRedirect).open(req, timeout=10) as r:
                    return json.load(r)
            if self.proc is None or self.proc.poll() is not None:
                env = {
                    k: v
                    for k, v in os.environ.items()
                    if k
                    in (
                        "PATH",
                        "HOME",
                        "TMPDIR",
                        "USERPROFILE",
                        "SYSTEMROOT",
                        "TEMP",
                        "TMP",
                        "QUIXIMIND_EMBEDDING_HOME",
                        "QUIXIMIND_EMBEDDING_URL",
                        "QUIXIMIND_EMBEDDING_SERVER",
                    )
                }
                self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
                env.update(
                    QUIXIMIND_HOST="1",
                    QUIXIMIND_OWNER_ID=self.owner,
                    QUIXIMIND_ENGINE="pglite",
                    QUIXIMIND_DATA_DIR=str(self.directory / "brain.pglite"),
                )
                self.proc = subprocess.Popen(
                    [self.config.get("command", "qm"), "mcp"],
                    env=env,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    encoding="utf-8",
                )
                self._send(
                    "initialize",
                    {
                        "protocolVersion": "2025-03-26",
                        "capabilities": {},
                        "clientInfo": {"name": "hermes-quiximind", "version": "0.1.0"},
                    },
                )
                self._send("notifications/initialized", {}, True)
            result = self._send("tools/call", {"name": name, "arguments": args})
            return json.loads(result["content"][0]["text"])

    def close(self):
        self.closed = True
        proc = self.proc
        if proc:
            if proc.poll() is None:
                try:
                    proc.stdin.close()
                    proc.wait(timeout=1)
                except (OSError, subprocess.TimeoutExpired):
                    proc.kill()
                    proc.wait(timeout=1)
            proc.stdout.close()
