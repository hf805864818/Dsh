#!/usr/bin/env python3
"""Root-side host filesystem helper for DSH Go.

Listens on 127.0.0.1:47821 and performs list/stat/read/write/exec outside the
App container sandbox. The App plugin falls back to this when its own opendir
or posix_spawn returns EPERM.
"""
import json
import os
import signal
import stat as statmod
import tempfile
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = "dsh-helper-2026-11-29"
HOST = "127.0.0.1"
PORT = 47821
MAX_READ = 8 * 1024 * 1024
MAX_WRITE = 16 * 1024 * 1024


def kind(mode):
    if statmod.S_ISDIR(mode):
        return "directory"
    if statmod.S_ISLNK(mode):
        return "symlink"
    if statmod.S_ISREG(mode):
        return "file"
    return "other"


def do_list(path):
    entries = []
    with os.scandir(path) as it:
        for entry in it:
            try:
                st = entry.stat(follow_symlinks=False)
            except OSError:
                continue
            entries.append({"name": entry.name, "kind": kind(st.st_mode), "size": st.st_size})
    entries.sort(key=lambda e: (e["kind"] != "directory", e["name"]))
    return entries


def do_stat(path):
    st = os.stat(path)
    return {
        "kind": kind(st.st_mode),
        "size": st.st_size,
        "mode": statmod.S_IMODE(st.st_mode),
        "mtimeMs": st.st_mtime * 1000.0,
        "uid": st.st_uid,
        "gid": st.st_gid,
    }


def do_read(path, max_bytes):
    limit = min(int(max_bytes or MAX_READ), MAX_READ)
    with open(path, "rb") as f:
        data = f.read(limit + 1)
    truncated = len(data) > limit
    data = data[:limit]
    return {"data": data.decode("utf-8", "replace"), "bytes": len(data), "truncated": truncated}


def do_write(path, data):
    raw = data.encode("utf-8")
    if len(raw) > MAX_WRITE:
        raise ValueError("write exceeds limit")
    temp = path + ".dsh-helper.tmp"
    with open(temp, "wb") as f:
        f.write(raw)
    os.replace(temp, path)
    return {"bytes": len(raw)}


def do_exec(path, argv, timeout_ms):
    timeout = max(100, min(int(timeout_ms or 30000), 300000)) / 1000.0
    out = tempfile.mktemp(prefix="dsh-helper-out-")
    err = tempfile.mktemp(prefix="dsh-helper-err-")
    actions = [
        (os.POSIX_SPAWN_OPEN, 1, out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600),
        (os.POSIX_SPAWN_OPEN, 2, err, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600),
    ]
    pid = os.posix_spawn(path, [path] + list(argv), os.environ, file_actions=actions)
    deadline = time.time() + timeout
    status = None
    while time.time() < deadline:
        done, st = os.waitpid(pid, os.WNOHANG)
        if done == pid:
            status = st
            break
        time.sleep(0.02)
    if status is None:
        os.kill(pid, signal.SIGKILL)
        status = os.waitpid(pid, 0)[1]
    with open(out, "rb") as f:
        stdout = f.read(1024 * 1024).decode("utf-8", "replace")
    with open(err, "rb") as f:
        stderr = f.read(1024 * 1024).decode("utf-8", "replace")
    for p in (out, err):
        try:
            os.remove(p)
        except OSError:
            pass
    code = os.waitstatus_to_exitcode(status)
    return {"code": code, "signal": 0 if code >= 0 else -code,
            "timedOut": False, "stdout": stdout, "stderr": stderr, "truncated": False}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        with open("/tmp/hosthelper.log", "a") as log:
            log.write("%s %s\n" % (self.address_string(), fmt % args))

    def reply(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.headers.get("X-DSH-Token") != TOKEN:
            self.reply(403, {"error": "bad token"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
            op = urllib.parse.urlparse(self.path).path
            if op == "/list":
                result = do_list(payload["path"])
            elif op == "/stat":
                result = do_stat(payload["path"])
            elif op == "/read":
                result = do_read(payload["path"], payload.get("maxBytes"))
            elif op == "/write":
                result = do_write(payload["path"], payload.get("data", ""))
            elif op == "/exec":
                result = do_exec(payload["path"], payload.get("argv", []), payload.get("timeoutMs"))
            else:
                self.reply(404, {"error": "unknown op"})
                return
            self.reply(200, result)
        except Exception as exc:
            self.reply(500, {"error": "%s: %s" % (type(exc).__name__, exc)})


if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    with open("/tmp/hosthelper.log", "a") as log:
        log.write("listening %s:%s\n" % (HOST, PORT))
    server.serve_forever()
