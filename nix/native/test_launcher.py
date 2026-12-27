"""Check the launch boundary without starting the real desktop."""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import launcher


class LaunchTests(unittest.TestCase):
    def test_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state"

            def desktop(cmd, env):
                self.assertEqual(cmd, ["app", "--arg"])
                self.assertEqual(env["CODEX_NODE_REPL_PATH"], "worker")
                current = launcher.read_session(state)
                self.assertEqual(current["backend"], "x11")
                self.assertEqual(current["display"], {"DISPLAY": ":33"})
                self.assertEqual(state.stat().st_mode & 0o777, 0o600)
                with self.assertRaises(SystemExit):
                    launcher.launch(state, "app", "worker", [])
                return 0

            with patch.dict(os.environ, {"DISPLAY": ":33", "EXTRA": "private"}, clear=True):
                with patch("subprocess.call", side_effect=desktop):
                    launcher.launch(state, "app", "worker", ["--x11", "--arg"])
            self.assertEqual(state.read_bytes(), b"")
            state.write_text('{"pid":1}')
            self.assertIsNone(launcher.read_session(state))

    def test_environment(self):
        runtime = Path("/runtime")
        env = dict(CUA_REPL_ENABLED_SURFACES="browser",
                   NODE_REPL_NODE_MODULE_DIRS="/runtime/lib/node_modules",
                   NODE_REPL_NODE_PATH="/runtime/bin/node",
                   NODE_REPL_TRUSTED_SERVICES=json.dumps({"browser": "@oai/browser-desktop/service"}),
                   NODE_REPL_TOOL_OVERRIDES=json.dumps({"tools": {"js": {"description": launcher.DISABLED}}}),
                   CUA_REPL_CONFIRMATION_POLICY_CONFIG="unchanged")
        for change in ({"CUA_REPL_ENABLED_SURFACES": ""}, {"OAI_SKY_LINUX_BIN": "custom"},
                       {"NODE_REPL_NODE_MODULE_DIRS": "/other"}, {"NODE_REPL_TRUSTED_SERVICES": "{}"},
                       {"NODE_REPL_TRUSTED_SERVICES": "invalid"},
                       {"NODE_REPL_TOOL_OVERRIDES": '{"tools":{"js":null}}'},
                       {"NODE_REPL_TOOL_OVERRIDES": "{}"}):
            previous = dict(env, **change)
            self.assertIs(launcher.native_env(previous, runtime, "helper", "atspi"), previous)
        native = launcher.native_env(env, runtime, "helper", "atspi")
        self.assertEqual(native["CUA_REPL_ENABLED_SURFACES"], "browser,computer")
        self.assertEqual(native["CUA_REPL_CONFIRMATION_POLICY_CONFIG"], "unchanged")
        self.assertNotIn(launcher.DISABLED, native["NODE_REPL_TOOL_OVERRIDES"])
        self.assertEqual(json.loads(native["NODE_REPL_TRUSTED_SERVICES"]),
                         {"browser": "@oai/browser-desktop/service", "sky": "@oai/sky/service"})

    def test_ancestry(self):
        with patch("os.getppid", return_value=345):
            self.assertTrue(launcher.launched_here(345))
        self.assertFalse(launcher.launched_here(os.getpid()))


if __name__ == "__main__":
    unittest.main()
