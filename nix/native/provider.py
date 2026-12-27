"""Run the packaged AT-SPI provider in the graphical user's session."""

import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import app_trust


def main():
    lib = Path(__file__).resolve().parent
    driver = lib / "atspi-driver"
    args = sys.argv[1:]
    # Direct mode remains available for interactive consent, help and
    # environments without a user manager. The driver always checks identity.
    if app_trust.rules() and args[-1:] == ["server"]:
        # Nix FHS namespaces cannot reliably inspect the process behind an
        # accessibility object. Resolve it in the user's normal login session.
        # No requested paths, environment or options are forwarded to the unit.
        manager = "/run/current-system/sw/bin/systemd-run"
        os.execv(manager, [manager, "--user", "--quiet", "--collect", "--wait",
                           "--pipe", "--service-type=exec", "--", str(driver),
                           "--zenity", "@dialog@", "server"])
    os.execv(driver, [str(driver), *args])


if __name__ == "__main__":
    main()
