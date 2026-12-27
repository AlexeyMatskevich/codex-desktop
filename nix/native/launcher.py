"""Opt-in native app support for the Linux Desktop CUA runtime."""

import fcntl
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import app_trust
import native_channel

# Desktop starts the workers with a small, filtered environment. Pass display
# locations only, never the app's full environment or session credentials.
DISPLAY_KEYS = (
    "DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR",
    "XDG_SESSION_TYPE", "DBUS_SESSION_BUS_ADDRESS",
)
DISABLED = "Native computer APIs are disabled."
GUIDANCE = {
    "atspi": (
        "Use cua.listWindows() and cua.getApp({windowId}) for accessible Linux windows. "
        "Use getAXState() before each action, click(elementIndex) or typeText(text, elementIndex). "
        "When only trusted apps are listed, select Desktop permissions with getApp() "
        "only to request other windows, then refresh listWindows(). "
        "Only AT-SPI elements are supported. Screenshots, coordinates and raw keys are unavailable."
    ),
    "x11": (
        "Use cua.listWindows() and cua.getApp({windowId}) for X11/XWayland windows. "
        "Native Wayland windows are unavailable. Check getAXState() after each action."
    ),
}


def native_env(env, runtime, helper, backend):
    # Keep ordinary Node workers, disabled providers and unknown/newer layouts
    # intact. The existing browser service, policy, sandbox and arguments stay
    # under Desktop's control.
    modules = runtime / "lib/node_modules"
    if (env.get("CUA_REPL_ENABLED_SURFACES") != "browser"
            or env.get("NODE_REPL_NODE_MODULE_DIRS") != str(modules)
            or env.get("NODE_REPL_NODE_PATH") != str(runtime / "bin/node")
            or env.get("OAI_SKY_CONFIG_PATH") or env.get("OAI_SKY_LINUX_BIN")):
        return env
    try:
        services = json.loads(env["NODE_REPL_TRUSTED_SERVICES"])
        if services != {"browser": "@oai/browser-desktop/service"}:
            return env
        overrides = json.loads(env["NODE_REPL_TOOL_OVERRIDES"])
        js = overrides["tools"]["js"]
        if js["description"].count(DISABLED) != 1:
            return env
        guidance = GUIDANCE[backend] + " If access is denied, stop and report that to the user."
        js["description"] = js["description"].replace(DISABLED, guidance)
        for section in js.get("description_sections") or []:
            section["text"] = section["text"].replace(DISABLED, guidance)
    except (AttributeError, KeyError, TypeError, ValueError):
        # Upstream worker schemas can change independently of this launcher.
        return env
    services["sky"] = "@oai/sky/service"
    return dict(env, CUA_REPL_ENABLED_SURFACES="browser,computer",
                NODE_REPL_TRUSTED_SERVICES=json.dumps(services),
                NODE_REPL_TOOL_OVERRIDES=json.dumps(overrides),
                OAI_SKY_LINUX_BIN=str(helper))


def launched_here(launcher_pid):
    # Desktop caches the worker command in a plugin shared with the CLI.
    # Only descendants of this invocation may opt in, even while it is live.
    pid = os.getppid()
    try:
        while pid > 1:
            if pid == launcher_pid:
                return True
            # comm in /proc/PID/stat can contain spaces and parentheses.
            status = Path(f"/proc/{pid}/stat").read_bytes().rsplit(b") ", 1)[1]
            pid = int(status.split()[1])
    except (OSError, ValueError, IndexError):
        return False
    return False


def read_session(path):
    # A cached worker path may outlive the launcher. A file without a live
    # exclusive lock (even after a crash) cannot enable native tools.
    try:
        with path.open() as state:
            try:
                fcntl.flock(state, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return json.load(state)
    except (OSError, json.JSONDecodeError):
        pass
    return None


def launch(path, app, worker, args):
    wayland = os.getenv("WAYLAND_DISPLAY") or os.getenv("XDG_SESSION_TYPE") == "wayland"
    if not (wayland or os.getenv("DISPLAY")):
        return subprocess.call([app, *args])
    backend = "atspi" if wayland else "x11"
    display = {k: os.environ[k] for k in DISPLAY_KEYS if k in os.environ}
    try:
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    except OSError:
        # A missing runtime directory should only disable native tools.
        return subprocess.call([app, *args])
    with os.fdopen(fd, "r+") as state:
        try:
            fcntl.flock(state, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            # Electron forwards subsequent launches (including codex:// URLs)
            # to its primary instance. Leave that instance's session untouched.
            return subprocess.call([app, *args])
        state.truncate(0)
        json.dump(dict(pid=os.getpid(), backend=backend, display=display, run=secrets.token_hex(16)), state)
        state.flush()
        try:
            return subprocess.call([app, *args], env=dict(os.environ, CODEX_NODE_REPL_PATH=str(worker)))
        finally:
            state.truncate(0)


def main():
    mode, prefix, runtime, app, zenity, *args = sys.argv[1:]
    lib = Path(prefix) / "libexec"
    runtime = Path(runtime)
    # NixOS logind runtime directory, also available in the FHS namespace.
    path = Path(f"/run/user/{os.getuid()}") / (Path(prefix).name + ".json")
    if mode == "launch":
        sys.exit(launch(path, app, lib / "node_repl", args))

    session = read_session(path)
    if mode == "worker":
        env = os.environ.copy()
        if session and "--require-browser-access" in args and launched_here(session["pid"]):
            updated = native_env(env, runtime, lib / "native-apps", session["backend"])
            if updated is not env:
                updated["CODEX_NATIVE_RUN"] = session["run"]
                if session["backend"] == "atspi" and app_trust.rules():
                    updated["CODEX_NATIVE_CHANNEL"] = native_channel.start(
                        path.parent, lib / "atspi", zenity, session["display"])
            env = updated
        binary = runtime / "bin/node_repl"
        os.execve(binary, [binary, *args], env)

    if not session or session["run"] != os.getenv("CODEX_NATIVE_RUN"):
        sys.exit("Native Desktop session is no longer active")
    for key in DISPLAY_KEYS:
        os.environ.pop(key, None)
    os.environ.update(session["display"])
    if session["backend"] == "atspi":
        if os.environ.get("CODEX_NATIVE_CHANNEL"):
            native_channel.client(path.parent, os.environ["CODEX_NATIVE_CHANNEL"])
            return
        os.execv(lib / "atspi", [lib / "atspi", "--zenity", zenity, *args])

    # XTEST can address the whole X server, so consent applies to this
    # worker, unlike the per-window prompts in the AT-SPI backend.
    if subprocess.call([
        zenity, "--question", "--default-cancel", "--timeout=60", "--no-markup",
        "--title=Codex Desktop access",
        "--text=Allow Codex to read, capture and control ALL windows on this X11 display "
        "for this worker? This includes keyboard, pointer and clipboard access.",
    ], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL):
        sys.exit("User denied X11 desktop access")
    binary = runtime / "lib/node_modules/@oai/sky/bin/linux/@skyBinary@"
    os.execv(binary, [binary, *args])


if __name__ == "__main__":
    main()
