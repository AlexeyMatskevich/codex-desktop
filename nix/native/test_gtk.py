"""Exercise the built-in CUA API on an isolated native Wayland window."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from launcher import native_env
import native_channel

# Use the same browser-only launch environment as stock Linux Desktop.
CONFIG = """
import {create_launch_environment} from "@oai/cua-repl/environment";
import {pathToFileURL} from "node:url";
const modules = process.cwd() + "/node_modules";
const env = create_launch_environment({
  env: { NODE_REPL_NODE_MODULE_DIRS: modules, NODE_REPL_NODE_PATH: process.execPath,
         NODE_REPL_TRUSTED_CODE_PATHS: modules, CUA_REPL_ENABLED_SURFACES: "browser",
         BROWSER_USE_AVAILABLE_BACKENDS: "iab", BROWSER_USE_TINYSKY_ENABLED: "1" },
  instructions_directory: pathToFileURL(modules + "/@oai/cua-repl/instructions/"),
  platform: "linux"
});
console.log(JSON.stringify(env));
"""

PROBE = r"""
const windows = await cua.listWindows({emit:false});
const fixture = windows.find(w => w.title === "Sky fixture");
if (!fixture) throw Error("Wayland fixture missing");
const app = await cua.getApp({windowId:fixture.id});
const observe = () => app.getAXState({emit:false});
const tree = await observe();
if (/password|omitted/i.test(tree)) throw Error("Protected field disclosed");
const find = (ax, pattern) => {
  const line = ax.split("\n").find(s => pattern.test(s));
  if (!line) throw Error("Control missing: " + ax);
  return parseInt(line.trim(), 10);
};
await app.typeText("Привет!", find(tree, /settable/));
const typed = await observe();
if (!typed.includes("Привет!")) throw Error("Text not entered: " + typed);
await app.click(find(typed, /Run/));
const final = await observe();
if (!final.includes("Done Привет!")) throw Error("Button did not fire: " + final);
nodeRepl.write("wayland-ok");
"""


def probe(runtime, helper):
    env = json.loads(subprocess.check_output(
        [runtime / "bin/node", "--input-type=module", "-e", CONFIG], cwd=runtime / "lib"))
    env = native_env(dict(os.environ, **env), runtime, helper, "atspi")
    with subprocess.Popen([runtime / "bin/node_repl", "--require-browser-access"], env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as worker:
        def request(method, params, rid=None):
            message = dict(jsonrpc="2.0", method=method, params=params)
            if rid:
                message["id"] = rid
            print(json.dumps(message), file=worker.stdin, flush=True)
            if rid:
                for line in worker.stdout:
                    response = json.loads(line)
                    if response.get("id") == rid:
                        assert "result" in response, response
                        return response["result"]
                raise AssertionError("Worker exited early")
        try:
            request("initialize", dict(protocolVersion="2025-06-18", capabilities={},
                                       clientInfo=dict(name="native-test", version="1")), 1)
            request("notifications/initialized", {})
            result = request("tools/call", dict(name="js", arguments=dict(code=PROBE, title="GTK fixture")), 2)
            assert not result.get("isError"), [str(x.get("text", ""))[:1200] for x in result["content"][:1]]
            assert any("wayland-ok" == part.get("text") for part in result["content"]), str(result)[-600:]
        finally:
            worker.stdin.close()


def fixture():
    import gi
    gi.require_version("Gtk", "3.0")
    from gi.repository import Gtk, Gdk

    assert "Wayland" in type(Gdk.Display.get_default()).__name__
    win = Gtk.Window(title="Sky fixture")
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
    win.add(box)
    entry, secret = Gtk.Entry(), Gtk.Entry()
    secret.set_visibility(False)
    secret.set_text("omitted")
    button = Gtk.Button(label="Run")
    button.connect("clicked", lambda *_: button.set_label("Done " + entry.get_text()))
    for child in (entry, secret, button):
        box.add(child)
    win.show_all()
    print("ready", flush=True)
    Gtk.main()


def session(runtime, channel):
    os.environ["AT_SPI_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]
    # Only the consent UI is substituted, inside the isolated display and bus.
    wrapper = Path(os.environ["TMPDIR"]) / "test-provider"
    wrapper.write_text(f"#!{sys.executable}\nimport sys\nsys.path.insert(0, {str(Path(__file__).parent)!r})\n"
                       f"import sky_wayland\nsys.argv[1:1] = ['--zenity', {shutil.which('true')!r}]\n"
                       "sky_wayland.main()\n")
    wrapper.chmod(0o700)
    with subprocess.Popen(["at-spi2-registryd"]) as registry:
        try:
            subprocess.run(["gdbus", "wait", "--session", "--timeout", "5", "org.a11y.atspi.Registry"], check=True)
            helper = wrapper
            if channel:
                client = Path(os.environ["TMPDIR"]) / "test-client"
                client.write_text(f"#!{sys.executable}\nimport sys, os\nsys.path.insert(0, {str(Path(__file__).parent)!r})\n"
                                  f"import native_channel\nnative_channel.client({os.environ['TMPDIR']!r}, "
                                  "os.environ['CODEX_NATIVE_CHANNEL'])\n")
                client.chmod(0o700)
                os.environ["CODEX_NATIVE_CHANNEL"] = native_channel.start(
                    os.environ["TMPDIR"], wrapper, shutil.which("true"), os.environ.copy())
                helper = client
            with subprocess.Popen([sys.executable, "-B", __file__, "fixture"], stdout=subprocess.PIPE) as app:
                try:
                    assert app.stdout.readline().strip() == b"ready"
                    probe(runtime, helper)
                finally:
                    app.terminate()
            Path("passed").touch()
        finally:
            registry.terminate()


def isolated(runtime, mode):
    with tempfile.TemporaryDirectory() as tmp:
        env = {k: os.environ[k] for k in ("PATH", "PYTHONPATH", "GI_TYPELIB_PATH", "XDG_DATA_DIRS",
                                         "NIX_PYTHONPATH", "FONTCONFIG_FILE", "SSL_CERT_FILE") if k in os.environ}
        env.update(XDG_RUNTIME_DIR=tmp, TMPDIR=tmp, HOME=tmp, GDK_BACKEND="wayland",
                   LANG="C.UTF-8", GSETTINGS_BACKEND="memory")
        subprocess.run(["dbus-run-session", "--config-file=" + os.environ["DBUS_CONFIG"], "--",
                        "weston", "--no-config", "--backend=headless", "--renderer=pixman",
                        "--shell=kiosk", "--", sys.executable, "-B", __file__, mode, runtime],
                       env=env, cwd=tmp, check=True, timeout=30)
        assert (Path(tmp) / "passed").exists(), "Wayland test did not finish"


if __name__ == "__main__":
    if sys.argv[1] == "fixture":
        fixture()
    elif sys.argv[1] in ("session", "channel"):
        session(Path(sys.argv[2]), sys.argv[1] == "channel")
    else:
        for mode in ("channel", "session"):
            isolated(Path(sys.argv[1]).resolve(), mode)
