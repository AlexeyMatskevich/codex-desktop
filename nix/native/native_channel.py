"""Per-worker transport for the packaged, consent-checking Wayland provider.

The desktop worker owns the provider. Its Sky client gets only a pair of
private, single-client pipes, never a display connection or a D-Bus handle.
"""

import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import shutil
import stat
import subprocess
import sys
import tempfile


COMMANDS = {"list_apps", "list_windows", "get_window_state", "click", "type_text"}
MAX_REQUEST = 64 * 1024
MAX_RESPONSE = 4 * 1024 * 1024


def _read(stream, size):
    line = stream.readline(size + 1)
    if len(line) > size or not line.endswith(b"\n"):
        raise EOFError
    return line


def _send(stream, message):
    stream.write(message)
    stream.flush()


def _serve(folder, owner, key, driver, dialog, display, notify):
    # The worker chooses the executable and dialog. A client can never
    # supply a command line, a path to a program, or environment variables.
    with contextlib.ExitStack() as stack:
        for name in ("requests", "responses"):
            os.mkfifo(folder / name, 0o600)
        rx = stack.enter_context(open(folder / "requests", "r+b", buffering=0))
        tx = stack.enter_context(open(folder / "responses", "r+b", buffering=0))
        os.write(notify, b"1")
        os.close(notify)
        # Wait without starting a GUI process for browser-only jobs.
        if owner in select.select([owner, rx], [], [])[0]:
            return
        signal.alarm(10)
        if not secrets.compare_digest(_read(rx, 128), key.encode() + b"\n"):
            return
        signal.alarm(0)
        # Once paired, the endpoints have no directory entries.
        (folder / "requests").unlink()
        (folder / "responses").unlink()
        provider = stack.enter_context(subprocess.Popen(
            [driver, "--zenity", dialog, "server"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=display))
        try:
            while owner not in select.select([owner, rx], [], [])[0]:
                signal.alarm(90)
                raw = _read(rx, MAX_REQUEST)
                request = json.loads(raw)
                if (not isinstance(request, dict) or request.get("command") not in COMMANDS
                        or not isinstance(request.get("input", {}), dict)):
                    raise ValueError("Invalid native request")
                _send(provider.stdin, raw)
                answer = _read(provider.stdout, MAX_RESPONSE)
                # FileIO can short-write a large accessibility tree.
                view = memoryview(answer)
                while view:
                    view = view[tx.write(view):]
                signal.alarm(0)
        finally:
            provider.stdin.close()


def start(directory, driver, dialog, display):
    # Some launchers close stdin. Never let a channel descriptor occupy a
    # standard stream that we replace in the provider process.
    for fd in (0, 1, 2):
        try:
            os.fstat(fd)
        except OSError:
            null = os.open(os.devnull, os.O_RDWR)
            if null != fd:
                os.dup2(null, fd)
                os.close(null)
    owner = os.pidfd_open(os.getpid())
    key = secrets.token_hex(32)
    # Keep the actual worker as the exec target. The helper tracks its
    # lifetime with a pidfd, including crashes and forced exits.
    folder = Path(tempfile.mkdtemp(prefix="codex-ui-", dir=directory))
    ready, notify = os.pipe()
    if os.fork():
        os.close(notify)
        os.close(owner)
        try:
            if not select.select([ready], [], [], 5)[0] or os.read(ready, 1) != b"1":
                raise RuntimeError("Native provider did not start")
            return folder.name + ":" + key
        finally:
            os.close(ready)
    try:
        os.close(ready)
        with open(os.devnull, "r+b") as null:
            for fd in (0, 1, 2):
                os.dup2(null.fileno(), fd)
        _serve(folder, owner, key, driver, dialog, display, notify)
    finally:
        shutil.rmtree(folder, ignore_errors=True)
        os._exit(0)


def _endpoint(folder, name, mode):
    access = os.O_WRONLY if mode == "wb" else os.O_RDONLY
    fd = os.open(folder / name, access | os.O_NOFOLLOW)
    info = os.fstat(fd)
    if not stat.S_ISFIFO(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        os.close(fd)
        raise PermissionError("Expected a private native pipe")
    return os.fdopen(fd, mode)


def client(directory, channel):
    name, key = channel.split(":", 1)
    if not re.fullmatch(r"codex-ui-[a-z0-9_]+", name) or not re.fullmatch("[0-9a-f]{64}", key):
        sys.exit("Invalid native provider")
    folder = Path(directory) / name
    line = sys.stdin.buffer.readline(MAX_REQUEST + 1)
    if not line:
        return
    signal.alarm(10)
    with _endpoint(folder, "responses", "rb") as rx, _endpoint(folder, "requests", "wb") as tx:
        fcntl.flock(tx, fcntl.LOCK_EX | fcntl.LOCK_NB)
        _send(tx, key.encode() + b"\n")
        signal.alarm(0)
        while line:
            if len(line) > MAX_REQUEST or not line.endswith(b"\n"):
                sys.exit("Invalid native request size")
            signal.alarm(95)
            _send(tx, line)
            _send(sys.stdout.buffer, _read(rx, MAX_RESPONSE))
            signal.alarm(0)
            line = sys.stdin.buffer.readline(MAX_REQUEST + 1)
