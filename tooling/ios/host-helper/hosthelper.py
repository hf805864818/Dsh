#!/usr/bin/env python3
import json, os, signal, socket, stat, tempfile, time

SOCKET_NAME = "dshgo-helper.sock"
TOKEN = "dshgo-unix-2026-11-29"
MAX_READ = 8 * 1024 * 1024
MAX_WRITE = 16 * 1024 * 1024
LOG = "/tmp/dshgo-helper-unix.log"


def log(line):
    try:
        with open(LOG, "a") as f:
            f.write(line + "\n")
    except OSError:
        pass


def find_container():
    base = "/var/mobile/Containers/Data/Application"
    for name in os.listdir(base):
        meta = os.path.join(base, name, ".com.apple.mobile_container_manager.metadata.plist")
        try:
            import plistlib
            with open(meta, "rb") as f:
                d = plistlib.load(f)
            if d.get("MCMMetadataIdentifier") == "io.github.ccch1mneyyy.dshgo":
                return os.path.join(base, name)
        except Exception:
            continue
    return None


def kind(mode):
    if stat.S_ISDIR(mode):
        return "directory"
    if stat.S_ISLNK(mode):
        return "symlink"
    if stat.S_ISREG(mode):
        return "file"
    return "other"


def do_list(path):
    items = []
    with os.scandir(path) as it:
        for entry in it:
            try:
                st = entry.stat(follow_symlinks=False)
            except OSError:
                continue
            items.append({"name": entry.name, "kind": kind(st.st_mode), "size": st.st_size})
    items.sort(key=lambda e: (e["kind"] != "directory", e["name"]))
    return items


def do_stat(path):
    st = os.stat(path)
    return {"kind": kind(st.st_mode), "size": st.st_size, "mode": stat.S_IMODE(st.st_mode),
            "mtimeMs": st.st_mtime * 1000.0, "uid": st.st_uid, "gid": st.st_gid}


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
    return {"code": code, "signal": 0 if code >= 0 else -code, "timedOut": False,
            "stdout": stdout, "stderr": stderr, "truncated": False}


def handle(req):
    op = req.get("op")
    if op == "fs.list":
        return do_list(req["path"])
    if op == "fs.stat":
        return do_stat(req["path"])
    if op == "fs.read":
        return do_read(req["path"], req.get("maxBytes"))
    if op == "fs.write":
        return do_write(req["path"], req.get("data", ""))
    if op == "fs.exec":
        return do_exec(req["path"], req.get("argv", []), req.get("timeoutMs"))
    if op == "crash.list":
        return do_list("/var/mobile/Library/Logs/CrashReporter")
    if op == "crash.read":
        return do_read(req["path"], 2 * 1024 * 1024)
    if op == "sys.info":
        return {"uid": os.getuid(), "euid": os.geteuid(), "pid": os.getpid()}
    raise ValueError("unknown op: %r" % (op,))


def main():
    container = find_container()
    if not container:
        log("container not found")
        raise SystemExit(1)
    path = os.path.join(container, SOCKET_NAME)
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    os.chmod(path, 0o600)
    os.chown(path, 501, 501)
    server.listen(16)
    log("listening %s uid=%d" % (path, os.getuid()))
    while True:
        client, _ = server.accept()
        try:
            data = b""
            while b"\n" not in data and len(data) < 1024 * 1024:
                chunk = client.recv(4096)
                if not chunk:
                    break
                data += chunk
            line = data.split(b"\n", 1)[0].decode("utf-8", "replace")
            req = json.loads(line) if line else {}
            try:
                value = handle(req)
                response = {"ok": True, "value": value}
            except Exception as exc:
                response = {"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)}
            client.sendall((json.dumps(response, ensure_ascii=False) + "\n").encode("utf-8"))
        finally:
            client.close()


if __name__ == "__main__":
    main()
