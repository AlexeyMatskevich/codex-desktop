#!/usr/bin/env python3
"""Exercise the shipped Linux Sky provider on a throwaway X11 display."""

import ctypes as C
import os
from pathlib import Path
import subprocess
import sys
import tempfile


PROBE = """
import {handleRpc} from "@oai/sky/service";
import assert from "node:assert/strict";

const meta = await handleRpc({type:"setup"});
assert.equal(meta.target, "linux");
const run = (method, ...args) => handleRpc({type:"execute", method, args});
const windows = await run("list_windows");
const window = windows.find(w => w.id === Number(process.argv[1]));
assert.ok(window, "missing test window in " + JSON.stringify(windows));
const state = await run("get_window_state", {window, include_screenshot:true});
assert.equal(state.window.id, window.id);
assert.ok(state.screenshots[0].data_url.startsWith("data:image/"));
await run("click", {window, x:32, y:48});
await run("press_key", {window, key:"a"});
"""


def test_window(runtime, env):
    os.environ["XAUTHORITY"] = env["XAUTHORITY"]
    x = C.CDLL(os.environ.get("LIBX11", "libX11.so.6"))
    x.XOpenDisplay.restype = C.c_void_p
    display = C.c_void_p(x.XOpenDisplay(env["DISPLAY"].encode()))
    if not display:
        raise RuntimeError("Could not open isolated Xvfb display")
    root = x.XDefaultRootWindow(display)
    window = x.XCreateSimpleWindow(display, root, 20, 20, 160, 100, 0, 0, 0)

    def atom(name):
        return x.XInternAtom(display, name.encode(), 0)

    def property32(target, name, kind, value):
        x.XChangeProperty(display, target, atom(name), atom(kind), 32, 0,
                          C.byref(C.c_ulong(value)), 1)

    # Publish the few EWMH properties normally set by a window manager.
    property32(root, "_NET_CLIENT_LIST", "WINDOW", window)
    property32(root, "_NET_CLIENT_LIST_STACKING", "WINDOW", window)
    property32(root, "_NET_ACTIVE_WINDOW", "WINDOW", window)
    property32(window, "_NET_WM_PID", "CARDINAL", os.getpid())
    x.XStoreName(display, window, b"Sky test")
    x.XSelectInput(display, window, 0b1111)
    x.XMapWindow(display, window)
    x.XSetInputFocus(display, window, 1, 0)
    x.XSync(display, 0)
    subprocess.run([runtime / "bin/node", "--input-type=module", "-e", PROBE, str(window)],
                   env=env, cwd=runtime / "lib", timeout=15, check=True)
    # Check ButtonPress, ButtonRelease, KeyPress and KeyRelease.
    event = (C.c_long * 24)()
    for kind in (4, 5, 2, 3):
        if not x.XCheckTypedWindowEvent(display, window, kind, C.byref(event)):
            raise AssertionError(f"Missing X11 event {kind}")
    x.XCloseDisplay(display)


def run(runtime):
    with tempfile.TemporaryDirectory() as tmp:
        auth = Path(tmp) / "Xauthority"
        # Xauthority FamilyWild record for the dynamic display, private cookie.
        auth.write_bytes(b"\xff\xff\0\0\0\0\0\x12MIT-MAGIC-COOKIE-1\0\x10" + os.urandom(16))
        env = dict(PATH=os.environ["PATH"], HOME=tmp, XAUTHORITY=str(auth),
                   XDG_RUNTIME_DIR=tmp, TMPDIR=tmp, DBUS_SESSION_BUS_ADDRESS="disabled:")
        with subprocess.Popen(["Xvfb", "-displayfd", "1", "-nolisten", "tcp",
                               "-auth", auth, "-screen", "0", "640x480x24"],
                              env=env, stdout=subprocess.PIPE) as server:
            try:
                env["DISPLAY"] = ":" + str(int(server.stdout.readline()))
                test_window(runtime, env)
            finally:
                server.terminate()
    print("Isolated display test passed")


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve())
