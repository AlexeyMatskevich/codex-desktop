"""Local opt-in for specific installed NixOS applications. Unknowns require consent."""

import os
from pathlib import Path
import pwd
import re
import stat
import tomllib


_STORE = Path("/nix/store")
_APPS = frozenset({"obsidian", "chrome"})


def rules() -> frozenset[str]:
    """Reload on every request so revocation takes effect immediately."""
    try:
        uid = os.getuid()
        base = Path(pwd.getpwuid(uid).pw_dir) / ".config" / "codex-desktop"
        for directory in (base.parent, base):
            info = directory.lstat()
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != uid or info.st_mode & 0o022:
                return frozenset()
        fd = os.open(base / "native-apps.toml", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != uid
                    or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
                return frozenset()
            raw = stream.read(8193)
        if len(raw) > 8192:
            return frozenset()
        cfg = tomllib.loads(raw.decode("utf-8"))
        if set(cfg) != {"permissions"} or not isinstance(cfg["permissions"], dict):
            return frozenset()
        allowed = set()
        for app, entry in cfg["permissions"].items():
            if app not in _APPS | {"default"}:
                return frozenset()
            if entry == {"mode": "allow"} and app in _APPS:
                allowed.add(app)
            elif entry != {"mode": "ask"}:
                return frozenset()
        return frozenset(allowed)
    except (OSError, ValueError, KeyError, RecursionError):
        return frozenset()


def _package(path, package, suffix):
    """Only accept the expected regular file in an immutable store output."""
    root = path.parents[len(Path(suffix).parts) - 1]
    if (root.parent != _STORE or path != root / suffix
            or not re.fullmatch(r"[0-9a-z]{32}-" + package + r"-[0-9][\w.+~-]*", root.name)
            or path.resolve(strict=True) != path):
        raise ValueError("Unknown package")
    info = path.stat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != _STORE.stat().st_uid
            or info.st_mode & 0o222):
        raise ValueError("Unknown package file")
    return root


def _exec(path):
    # Read a packaged wrapper as data. Never run or evaluate shell syntax.
    if path.stat().st_size > 16384:
        raise ValueError("Unknown launcher")
    matches = re.findall(r'^exec "([^"]+)"\s+([^\s]+)', path.read_text(), re.MULTILINE)
    if len(matches) != 1:
        raise ValueError("Unknown launcher")
    return Path(matches[0][0]), matches[0][1]


def _matches(profile, app, exe, args):
    if app == "chrome":
        launcher = (profile / "bin/google-chrome").resolve(strict=True)
        if launcher.name not in {"google-chrome", "google-chrome-stable"}:
            return False
        root = _package(launcher, "google-chrome", "bin/" + launcher.name)
        return (exe == root / "share/google/chrome/chrome"
                and _package(exe, "google-chrome", "share/google/chrome/chrome") == root)

    launcher = (profile / "bin/obsidian").resolve(strict=True)
    root = _package(launcher, "obsidian", "bin/obsidian")
    electron, resource = _exec(launcher)
    _package(electron, "electron", "bin/electron")
    binary, forwarded = _exec(electron)
    _package(binary, "electron-unwrapped", "libexec/electron/electron")
    if (exe != binary or forwarded != '"$@"'
            or _package(Path(resource), "obsidian", "share/obsidian/app.asar") != root):
        return False
    # Electron may move flags before the application. The first positional
    # argument must identify Obsidian, never a later argument of another app.
    for arg in args:
        if arg in (b"--force-renderer-accessibility", b"--ozone-platform=wayland",
                   b"--enable-wayland-ime=true", b"--wayland-text-input-version=3"):
            continue
        if re.fullmatch(rb"--user-data-dir=/[^\s]+", arg):
            continue
        return arg == os.fsencode(resource)
    return False


def _snapshot(proc):
    if proc.stat().st_uid != os.getuid():
        raise ValueError("Unexpected owner")
    # stat field 22, following the parenthesized process name (field 2).
    fields = (proc / "stat").read_bytes().rsplit(b")", 1)[1].split()
    return Path(os.readlink(proc / "exe")), int(fields[19])


def identity(pid: int, enabled: frozenset[str]) -> tuple[str, int] | None:
    """Return a trusted application and process start time, or require consent."""
    if type(pid) is not int or pid <= 0 or not enabled:
        return None
    try:
        proc = Path("/proc") / str(pid)
        exe, started = _snapshot(proc)
        app = {"chrome": "chrome", "electron": "obsidian"}.get(exe.name)
        if app is None or app not in enabled:
            return None
        with (proc / "cmdline").open("rb") as stream:
            raw = stream.read(65537)
        if len(raw) > 65536 or not raw.endswith(b"\0"):
            return None
        # Some Chromium builds replace argv separators with spaces.
        body = raw.rstrip(b"\0")
        argv = body.split(b"\0") if b"\0" in body else body.split()
        if not argv or argv[0] != os.fsencode(exe) or any(
                x == b"--type" or x.startswith(b"--type=") for x in argv):
            return None
        user = pwd.getpwuid(os.getuid()).pw_name
        for profile in (Path("/etc/profiles/per-user") / user, Path("/run/current-system/sw")):
            try:
                matches = _matches(profile, app, exe, argv[1:])
            except (OSError, ValueError, IndexError, RuntimeError):
                continue
            if matches and _snapshot(proc) == (exe, started):
                return app, started
    except (OSError, ValueError, KeyError, IndexError, RuntimeError):
        pass
    return None
