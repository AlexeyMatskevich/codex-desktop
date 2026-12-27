"""Synthetic Nix packages and process metadata for the native consent policy."""

from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import app_trust as policy


ALLOWED = frozenset({"chrome", "obsidian"})


class AppTrustTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        user = SimpleNamespace(pw_name="tester", pw_dir=str(root))
        self.enterContext(patch.object(policy.pwd, "getpwuid", return_value=user))
        self.store = root / "store"
        self.enterContext(patch.object(policy, "_STORE", self.store))
        roots = {"/proc": root / "proc", "/etc/profiles/per-user": root / "profiles",
                 "/run/current-system/sw": root / "system"}
        self.enterContext(patch.object(policy, "Path", side_effect=lambda p: roots.get(p, Path(p))))
        self.profile = root / "profiles" / "tester" / "bin"
        self.profile.mkdir(parents=True)
        self.proc = root / "proc" / "37"
        self.proc.mkdir(parents=True)
        (self.proc / "stat").write_text("37 (test) name) R " + "0 " * 18 + "123\n")
        self.config = root / ".config" / "codex-desktop" / "native-apps.toml"
        self.config.parent.mkdir(parents=True, mode=0o700)
        self.config.parent.parent.chmod(0o700)

    def package(self, name, suffix, body="", generation="a"):
        path = self.store / (generation * 32 + "-" + name + "-1.0") / suffix
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body)
        path.chmod(0o555)
        return path

    def process(self, exe, *args, separator="\0"):
        link = self.proc / "exe"
        link.unlink(missing_ok=True)
        link.symlink_to(exe)
        (self.proc / "cmdline").write_bytes((separator.join(map(str, args)) + "\0").encode())

    def test_rules_reload_and_fail_closed(self):
        self.assertFalse(policy.rules())
        self.config.write_text('[permissions.obsidian]\nmode="allow"\n[permissions.chrome]\nmode="allow"')
        self.config.chmod(0o600)
        self.assertEqual(policy.rules(), ALLOWED)
        self.config.write_text('[permissions.chrome]\nmode="allow"\n[permissions.default]\nmode="ask"')
        self.assertEqual(policy.rules(), {"chrome"})
        for invalid in ('[permissions.default]\nmode="allow"', '[permissions.fake]\nmode="allow"',
                        '[permissions.obsidian]\nmode="always"', '[invalid'):
            self.config.write_text('[permissions.chrome]\nmode="allow"\n' + invalid)
            self.assertFalse(policy.rules())

    def test_unsafe_file_and_symlink(self):
        self.config.write_text('[permissions.chrome]\nmode="allow"')
        self.config.chmod(0o644)
        self.assertFalse(policy.rules())
        self.config.chmod(0o600)
        target = self.config.rename(self.config.with_name("other.toml"))
        self.config.symlink_to(target)
        self.assertFalse(policy.rules())

    def test_chrome_generation_and_process_identity(self):
        def chrome(generation):
            launcher = self.package("google-chrome", "bin/google-chrome-stable", generation=generation)
            link = self.profile / "google-chrome"
            link.unlink(missing_ok=True)
            link.symlink_to(launcher)
            return self.package("google-chrome", "share/google/chrome/chrome", generation=generation)

        old = chrome("a")
        self.process(old, old)
        self.assertEqual(policy.identity(37, ALLOWED), ("chrome", 123))
        self.assertIsNone(policy.identity(37, frozenset({"obsidian"})))
        new = chrome("b")
        self.assertIsNone(policy.identity(37, ALLOWED))
        self.process(old, new)
        self.assertIsNone(policy.identity(37, ALLOWED))
        self.process(new, new, "--type=renderer")
        self.assertIsNone(policy.identity(37, ALLOWED))
        self.process(new, new, "--no-first-run", separator=" ")
        self.assertEqual(policy.identity(37, ALLOWED), ("chrome", 123))
        with patch.object(policy, "_snapshot", side_effect=[(new, 123), (new, 124)]):
            self.assertIsNone(policy.identity(37, ALLOWED))
        with patch.object(policy, "_snapshot", side_effect=PermissionError):
            self.assertIsNone(policy.identity(37, ALLOWED))

    def test_obsidian_requires_exact_electron_and_first_app_resource(self):
        exe = self.package("electron-unwrapped", "libexec/electron/electron")
        wrapper = self.package("electron", "bin/electron", f'exec "{exe}" "$@"\n')
        resource = self.package("obsidian", "share/obsidian/app.asar")
        launcher = self.package("obsidian", "bin/obsidian", f'exec "{wrapper}" {resource} "$@"\n')
        (self.profile / "obsidian").symlink_to(launcher)
        for separator in (" ", "\0"):
            self.process(exe, exe, "--user-data-dir=/profile", "--force-renderer-accessibility",
                         resource, separator=separator)
            self.assertEqual(policy.identity(37, ALLOWED), ("obsidian", 123))
            self.process(exe, exe, "/other/app.asar", resource, separator=separator)
            self.assertIsNone(policy.identity(37, ALLOWED))
        other = self.package("electron-unwrapped", "libexec/electron/electron", generation="b")
        self.process(other, other, resource)
        self.assertIsNone(policy.identity(37, ALLOWED))
        self.process(exe, other, resource)
        self.assertIsNone(policy.identity(37, ALLOWED))


if __name__ == "__main__":
    unittest.main()
