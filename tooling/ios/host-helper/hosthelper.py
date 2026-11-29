#!/usr/bin/env python3
"""Root Unix-socket helper for DSH Go full access.

Runs as a LaunchDaemon outside the App sandbox. The App connects to a socket
inside its own container, so no TCP port is opened and no other process can
reach it without read access to that container.

Design points that used to bite:
  * the container is re-scanned while running, so reinstalling the App (new
    container UUID) only needs the helper to notice the old path is gone --
    no manual `launchctl kickstart`;
  * the exec allow-list is enforced here, not only in the App plugin. A socket
    client that is not the App still cannot run arbitrary binaries;
  * the environment is rebuilt instead of inherited, so a NameError in one op
    cannot leak into the next.
"""
import json
import os
import plistlib
import select
import signal
import socket
import stat
import tempfile
import time

VERSION = "1.0.1"
SOCKET_NAME = "dshgo-helper.sock"
MAX_READ = 8 * 1024 * 1024
MAX_WRITE = 16 * 1024 * 1024
LOG = "/tmp/dshgo-helper-unix.log"
BUNDLE_ID = "io.github.ccch1mneyyy.dshgo"
RESCAN_SECONDS = 3

# Keep in step with runtime/ios/hostfs/plugin.mjs.
EXEC_DIRECTORIES = (
    "/bin/",
    "/usr/bin/",
    "/usr/sbin/",
    "/sbin/",
    "/usr/local/bin/",
    "/var/jb/usr/bin/",
    "/var/jb/bin/",
    "/var/jb/usr/sbin/",
)


def jbroot_exec_directories():
    """RootHide keeps the bootstrap under a random `.jbroot-*` directory."""
    roots = []
    try:
        for name in os.listdir("/var/containers/Bundle/Application"):
            if name.startswith(".jbroot-"):
                root = os.path.join("/var/containers/Bundle/Application", name)
                roots.append(root + "/usr/bin/")
                roots.append(root + "/bin/")
                roots.append(root + "/usr/sbin/")
    except OSError:
        pass
    return roots


def log(line):
    try:
        with open(LOG, "a") as handle:
            handle.write("%s pid=%d %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), os.getpid(), line))
    except OSError:
        pass


def find_container():
    base = "/var/mobile/Containers/Data/Application"
    try:
        names = os.listdir(base)
    except OSError:
        return None
    for name in names:
        directory = os.path.join(base, name)
        meta = os.path.join(directory, ".com.apple.mobile_container_manager.metadata.plist")
        try:
            with open(meta, "rb") as handle:
                data = plistlib.load(handle)
        except Exception:
            continue
        if data.get("MCMMetadataIdentifier") == BUNDLE_ID:
            return directory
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
    with os.scandir(path) as iterator:
        for entry in iterator:
            try:
                st = entry.stat(follow_symlinks=False)
            except OSError:
                continue
            items.append({"name": entry.name, "kind": kind(st.st_mode), "size": st.st_size})
    items.sort(key=lambda item: (item["kind"] != "directory", item["name"]))
    return items


def do_stat(path):
    st = os.stat(path)
    return {
        "kind": kind(st.st_mode),
        "size": st.st_size,
        "mode": stat.S_IMODE(st.st_mode),
        "mtimeMs": st.st_mtime * 1000.0,
        "uid": st.st_uid,
        "gid": st.st_gid,
    }


def do_read(path, max_bytes):
    limit = min(int(max_bytes or MAX_READ), MAX_READ)
    with open(path, "rb") as handle:
        data = handle.read(limit + 1)
    truncated = len(data) > limit
    data = data[:limit]
    return {"data": data.decode("utf-8", "replace"), "bytes": len(data), "truncated": truncated}


def do_write(path, data):
    raw = data.encode("utf-8")
    if len(raw) > MAX_WRITE:
        raise ValueError("write exceeds limit")
    temp = path + ".dsh-helper.tmp"
    with open(temp, "wb") as handle:
        handle.write(raw)
    os.replace(temp, path)
    return {"bytes": len(raw)}


def check_exec(path, argv):
    if not isinstance(path, str) or not path.startswith("/"):
        return "path must be absolute"
    directories = EXEC_DIRECTORIES + tuple(jbroot_exec_directories())
    if not any(path.startswith(directory) for directory in directories):
        return path + " is not in an executable directory"
    if not isinstance(argv, list) or not argv:
        return "argv must be a non-empty array"
    if any(not isinstance(item, str) for item in argv):
        return "argv entries must be strings"
    return None


def do_exec(path, argv, timeout_ms):
    problem = check_exec(path, argv)
    if problem:
        raise ValueError(problem)
    timeout = max(100, min(int(timeout_ms or 30000), 300000)) / 1000.0
    out = tempfile.mktemp(prefix="dsh-helper-out-")
    err = tempfile.mktemp(prefix="dsh-helper-err-")
    actions = [
        (os.POSIX_SPAWN_OPEN, 1, out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600),
        (os.POSIX_SPAWN_OPEN, 2, err, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600),
    ]
    # A root daemon should not hand its own environment to a child: DYLD_* and
    # friends would otherwise be inherited from whatever started launchd.
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": "/var/root",
        "LANG": "C",
        "LC_ALL": "C",
    }
    pid = os.posix_spawn(path, [path] + list(argv), env, file_actions=actions)
    deadline = time.time() + timeout
    status = None
    timed_out = False
    while time.time() < deadline:
        done, st = os.waitpid(pid, os.WNOHANG)
        if done == pid:
            status = st
            break
        time.sleep(0.02)
    if status is None:
        timed_out = True
        os.kill(pid, signal.SIGKILL)
        status = os.waitpid(pid, 0)[1]
    with open(out, "rb") as handle:
        stdout = handle.read(1024 * 1024).decode("utf-8", "replace")
    with open(err, "rb") as handle:
        stderr = handle.read(1024 * 1024).decode("utf-8", "replace")
    for name in (out, err):
        try:
            os.remove(name)
        except OSError:
            pass
    code = os.waitstatus_to_exitcode(status)
    return {
        "code": code,
        "signal": 0 if code >= 0 else -code,
        "timedOut": timed_out,
        "stdout": stdout,
        "stderr": stderr,
        "truncated": False,
    }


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
        return {"uid": os.getuid(), "euid": os.geteuid(), "pid": os.getpid(), "version": VERSION}
    raise ValueError("unknown op: %r" % (op,))


def bind_in(container):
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
    log("listening " + path + " uid=%d" % os.getuid())
    return server, path


def drop(server, path):
    try:
        server.close()
    except OSError:
        pass
    try:
        if path:
            os.unlink(path)
    except OSError:
        pass


def serve_one(server):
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
            response = {"ok": True, "value": handle(req)}
        except Exception as exc:
            response = {"ok": False, "error": "%s: %s" % (type(exc).__name__, exc)}
        client.sendall((json.dumps(response, ensure_ascii=False) + "\n").encode("utf-8"))
    finally:
        try:
            client.close()
        except OSError:
            pass


def main():
    container = None
    server = None
    path = None
    log("start version=" + VERSION)
    while True:
        current = find_container()
        # Rebind when the App was reinstalled (new container), when the old
        # container vanished, or on the first pass.
        if current != container or server is None or (container and not os.path.isdir(container)):
            drop(server, path)
            server, path = None, None
            container = current
            if container:
                try:
                    server, path = bind_in(container)
                except OSError as exc:
                    log("bind failed: %s" % exc)
                    container = None
            else:
                log("container not found; rescanning")
        if server is None:
            time.sleep(RESCAN_SECONDS)
            continue
        try:
            ready, _, _ = select.select([server], [], [], RESCAN_SECONDS)
        except OSError:
            continue
        if not ready:
            continue
        try:
            serve_one(server)
        except Exception as exc:
            log("client error: %s" % exc)


if __name__ == "__main__":
    main()
