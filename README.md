# codex-desktop

A Nix flake for the **official** ChatGPT desktop app on Linux (formerly the
Codex app), and for the **Codex CLI** it ships, kept on the same version.

OpenAI publishes the Linux app as a signed `.deb` in an apt repository at
`persistent.oaistatic.com`, for amd64 and arm64, and the Codex CLI as signed
GitHub releases. This flake repackages both for NixOS, keeps the pins current
automatically, and moves them together: the `codex` here is byte for byte the
CLI inside the app, so you can drop nixpkgs' `codex`.

```nix
{
  inputs.codex-desktop.url = "github:AlexeyMatskevich/codex-desktop";
}
```

It follows the design of
[AlexeyMatskevich/claude-desktop](https://github.com/AlexeyMatskevich/claude-desktop):
the vendor's own Linux build, patched against nixpkgs, run in an FHS
environment, with the CLI pinned to the app.

## What you get

| Package | What it is |
| --- | --- |
| `codex-desktop` (default) | The app, started inside an FHS environment (`chatgpt`, also `codex-desktop`) |
| `codex-desktop-unwrapped` | The same app as a bare store path, for those who would rather provide `/usr` themselves |
| `codex` | The Codex CLI at the build the app ships, in OpenAI's own package layout |

The NixOS module installs the first and the last, plus the system pieces a
package cannot do on its own (see [System integration](#system-integration)).

### Why an FHS environment, and not nix-ld

The app itself does not need one: Chromium, its Node helpers and every native
module are patched with `autoPatchelfHook`. What needs it is what the app runs
that never went through Nix:

- fixed paths in its JavaScript: `/bin/cp` copies the git index for diffs,
  staging and patch application, `/usr/bin/python3` checks worktree snapshots,
  and `/bin/sh`, `/bin/bash` and `/bin/zsh` start login shells;
- the login-shell environment it captures at startup, which falls back to
  `/bin/bash` when your shell is not POSIX (nushell, fish);
- what it downloads into your home directory and executes: the "Workspace
  Dependencies" runtime (Python, Node, git, LibreOffice, poppler, pnpm, about
  1.4 GiB), language servers for code navigation, a TeX Live on request. All of
  it is linked against `/lib64/ld-linux-*.so`.

`codex-desktop` starts the app under `buildFHSEnv` (bubblewrap), where those
paths and a loader exist, so all of that works without nix-ld and without
patching the app. nix-ld would put a loader at `/lib64` for every program on
the machine; this keeps it inside the app's own mount namespace.

Inside the environment your own `PATH` comes first and the environment's
`/usr/bin` after it, as a fallback, so your `python3`, `git` or toolchains win
in the app's terminal and in agent commands. What the app starts runs inside
the environment too, so `sudo`, `pkexec` and other setuid wrappers do not work
there (bubblewrap sets `no_new_privs`): use an outside terminal for privileged
commands.

## Install

### NixOS

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    codex-desktop.url = "github:AlexeyMatskevich/codex-desktop";
  };

  outputs = { nixpkgs, codex-desktop, ... }: {
    nixosConfigurations.yourhost = nixpkgs.lib.nixosSystem {
      modules = [
        codex-desktop.nixosModules.default
        {
          programs.codex-desktop = {
            enable = true;
            # Optional, see below.
            remoteControl.users = [ "yourusername" ];
          };
        }
      ];
    };
  };
}
```

This puts `chatgpt` and `codex` on `PATH`, the desktop entry in your launcher,
and writes `/etc/codex/config.toml`. If you had `codex` from nixpkgs in
`environment.systemPackages` or `home.packages`, remove it; it would shadow or
be shadowed by this one depending on `PATH` order. `bubblewrap` no longer has
to be installed for Codex: both the app's environment and the `codex` wrapper
bring their own.

### Home Manager, or any other profile

```nix
home.packages = [
  inputs.codex-desktop.packages.${pkgs.stdenv.hostPlatform.system}.codex-desktop
  inputs.codex-desktop.packages.${pkgs.stdenv.hostPlatform.system}.codex
];
```

Without the module, add the two settings it writes to your own
`~/.codex/config.toml` (see [Codex configuration](#codex-configuration)).

The app is unfree, so `nixpkgs.config.allowUnfree` has to permit it when you
use the overlay; this flake's own `packages` set that for themselves.

### Overlay

`overlays.default` adds `codex-desktop`, `codex-desktop-unwrapped` and `codex`,
the last one in place of nixpkgs' `codex`, so anything in your configuration
that refers to `pkgs.codex` gets the pinned build.

### Try it without installing

```bash
nix run github:AlexeyMatskevich/codex-desktop          # the app
nix run github:AlexeyMatskevich/codex-desktop#codex    # the CLI
```

## Native app control (experimental)

Set `programs.codex-desktop.nativeComputerUse.enable = true;` and rebuild.
Quit ChatGPT completely once, then start it as usual from the menu, with
`chatgpt` or by opening a `codex://` link. Each uses the same desktop entry
or executable. Opening another link forwards it to the running instance.

In a new local Codex chat, ask it to list windows with `cua.listWindows()`,
open a disposable test window with `cua.getApp({windowId})` and read its
buttons. Cancel or let the dialog time out to deny access.

- **Wayland** uses AT-SPI even if XWayland is also available. By default the first
  request asks to list application names and window titles.
  Reading a window's contents or operating it requires permission for that
  window in this worker. A title change requires a new selection and approval.
  Each action needs a visible element from a fresh
  `getAXState()`. Use `click(index)` for a primary action or
  `typeText(text, index)` for an editable field. The app must publish an
  accessibility tree. Check desktop accessibility settings if the list is
  empty. Controls marked as password fields are skipped, but apps may
  expose other sensitive data. This mode has no screenshots, coordinate
  input, global shortcuts or automatic X11 fallback.
- **X11** uses the bundled Linux Sky binary. The permission prompt covers
  the **whole X display** for the worker, including screenshots, pointer,
  keyboard and clipboard. Only approve on a display you are willing to
  share. Native Wayland windows are outside that display.

The launcher uses Desktop's `CODEX_NODE_REPL_PATH` setting and the bundled
`@oai/sky/service` in the existing Computer Use worker. It requires Desktop's
local unified browser tool to be available. It leaves the app archive, CLI
and installed plugins intact and opens no network port. A
private file in `/run/user/$UID` conveys display locations while the launcher
holds a lock. Only workers descended from this launch can opt in, including
those started from its integrated terminal. A CLI started outside Desktop
remains unaffected by the cached worker path. The launcher depends on
the upstream worker configuration and may need updates for new builds.

This feature is independent of `nativeWayland`, which selects how Desktop
itself draws its windows.

### Optional trust for specific Wayland apps

On NixOS, the graphical user can opt into persistent native access to
Google Chrome and Obsidian. This applies to **every accessible window and
profile** of the selected application, including future windows. It allows
reading visible text, clicking controls and typing without a driver prompt.
Use it only when all the contents and actions in that application are
appropriate for the agent. The setting applies to the local desktop worker
and clients using the packaged AT-SPI helper. Separate browser extensions,
client tool permissions and the whole-display X11 prompt are unaffected.

Create `~/.config/codex-desktop/native-apps.toml` as a private regular
file owned by the graphical user (mode `0600`). Keep both configuration
directories owned by that user and free of group or other write permission.
Include only the applications you want to trust.

```toml
[permissions.obsidian]
mode = "allow"

[permissions.chrome]
mode = "allow"

[permissions.default]
mode = "ask"
```

Remove an entry or change its mode to `ask` to revoke automatic access.
The helper reloads the policy on every request. Missing, malformed and
unsafe configuration files grant nothing. Restart ChatGPT after enabling
this feature and start a fresh client job. The desktop worker pairs with
one driver using private pipes in the user runtime directory. The driver
runs as a transient service of the systemd user manager with a fixed
command and inherits the graphical login session. Only the five native
accessibility operations are accepted.

The helper checks process ownership, start time and the actual executable
against the current NixOS user or system profile. Obsidian also requires
the packaged Electron launcher and the exact application resource. A title
or an application label cannot grant access. Restart an old application
after switching package generations. If an application does not publish
accessible controls, enable desktop accessibility before starting it.
Chromium-based apps may require `--force-renderer-accessibility`.

When trust is configured, an unqualified window list initially contains
only verified windows and a **Desktop permissions** entry. Select that entry
with `cua.getApp({windowId})` to request the usual inventory permission,
then refresh `cua.listWindows()`. Other windows retain their individual
prompts. Clients can pass `requested_app` and optionally `requested_title`
to `list_windows` to request a particular target. A verified window can
change its title without a new grant, but any previous element IDs expire.

## Provenance

Neither chain has an unauthenticated link in it.

**The app.** `scripts/update.sh` writes `sources.json`:

| Step | Verified by |
| --- | --- |
| `openai-codex-archive-keyring.asc` in this repository | Fingerprint `3BFA0E4AE8B8CC16A2D9BA684A3B4A566C4660E4`, asserted by `scripts/update.sh` |
| `dists/stable/InRelease`, or `Release` + `Release.gpg` | PGP signature, checked with `gpgv` against that key |
| `main/binary-$arch/Packages` | SHA256 listed in the signed `Release` |
| `pool/main/c/chatgpt/chatgpt_*.deb` | SHA256 listed in `Packages`, recorded in `sources.json` |
| The bytes Nix downloads | The hash in `sources.json`, checked by `fetchurl` |

The updater never downloads the `.deb`; it records the hash OpenAI signed, and
Nix checks the download against it. The key is the one OpenAI's `.deb`
installs for its own apt source and the one its Arch installer pins.

**The CLI.** `scripts/update-codex.sh` writes `codex/sources.json`:

| Step | Verified by |
| --- | --- |
| The app's `.deb` for the runner's architecture | The signed hash in `sources.json` |
| `resources/codex` inside it | Run with `--version`: that is the version to package |
| GitHub release `rust-v<version>` of `openai/codex` | Must exist and not be a draft |
| `codex-package-<target>.tar.zst` | SHA256 GitHub computed on upload (the asset `digest`), and a Sigstore signature checked with `cosign` against the identity `openai/codex/.github/workflows/rust-release.yml@refs/tags/rust-v<version>` |
| `bin/codex` in that tarball | Byte-identical to the app's `resources/codex` |

The `codex-matches-desktop` flake check repeats the last comparison on every
architecture, so the CLI is always the build the app runs, not just one with
the same version string.

Continuous integration re-derives both files on every pull request and fails
if a hand-edited one disagrees with its signed source at the same version.

## How updates work

An hourly job (`upstream.yml`) checks OpenAI's apt index. When it finds a newer
app it regenerates `sources.json` and, from the CLI inside that release,
`codex/sources.json`; then builds and runs both packages on `x86_64-linux` and
`aarch64-linux` runners. Only if both succeed do the two files reach `main`,
in one commit, followed by a `v<app version>` tag and a GitHub release.

If OpenAI publishes the app before the matching CLI release is on GitHub,
nothing lands and the next run tries again. The app and the CLI never move
apart.

This pushes to `main` rather than opening a pull request on purpose: a pull
request raised with the default token does not trigger workflows, so an
auto-merged one would land without ever having been built.

Once a week, Sunday 21:23 UTC, the Weekly update (`update.yml`) moves
`flake.lock` (nixpkgs, on nixos-26.11), built and run the same way. That is
not a release, so it gets no tag.

`nix flake update` is still the only thing that moves your version. To pin a
release exactly, use its tag, `github:AlexeyMatskevich/codex-desktop/v<app version>`;
the [releases](https://github.com/AlexeyMatskevich/codex-desktop/releases) list
them with the CLI version each one ships.

## What is packaged

### The app

The `.deb` contents at their original layout under `lib/chatgpt` (the app
resolves its CLI, Node, ripgrep, plugins and skills relative to its own
executable), and on top of that:

- `autoPatchelfHook` over every ELF in the tree: the runtime, the crashpad
  handler, both Node builds, the native Node modules (terminal, file watcher,
  SQLite, HID, serial, TPM device key, image processing) and the Chrome
  extension's native messaging host. Static ones, such as ripgrep and
  `node_repl` on x86_64, are left byte-identical.
- The app's Codex CLI and code-mode host, compared byte for byte with the
  `codex` package at build time and then replaced by links into it. The app
  and the CLI cannot drift apart, the CLI is stored once, and the app's agent
  runs inside the CLI's package layout, with its digest-checked bubblewrap and
  its ripgrep.
- The libraries the runtime loads with `dlopen` in its RUNPATH: libglvnd,
  Vulkan, libnotify, PulseAudio, a PipeWire client library (screen capture on
  Wayland), libpci, libXcursor and VA-API. No `LD_LIBRARY_PATH`, which would
  leak into the app's terminal and every agent command.
- nixpkgs' Vulkan loader in place of the bundled one, which only looks for
  drivers under `/usr` and `/etc`.
- Tectonic at `resources/tectonic/tectonic`, where the app looks for it for
  LaTeX preview and the LaTeX plugin. OpenAI's arm64 package ships one there,
  its amd64 package does not, so on x86_64 nixpkgs' goes in its place.
  `codex-desktop-unwrapped.override { withTectonic = false; }` leaves that
  out.
- A writable copy of the bundled plugins, made once per build in
  `~/.cache/codex-desktop-nix` and handed to the app through its own
  `CODEX_ELECTRON_BUNDLED_PLUGINS_RESOURCES_PATH`. The app installs plugins by
  copying them with their permissions, which from the store are read-only, and
  then writes into the copies. The app reads that directory as its whole
  resources directory, so everything else in it links back to the store. A
  build's copy is removed once the build itself is garbage-collected.
- The Chrome native messaging host kept working across nixpkgs updates: Chrome
  starts the app's copy of it in `~/.codex/plugins/cache` outside the FHS
  environment, so it is patched against the store's glibc, and the launcher
  replaces that copy when a rebuild moved the glibc.
- `gio`, `ps` and GIO-based `xdg-open`/`xdg-mime`/`xdg-settings`/`xdg-email`
  at the end of `PATH` (Debian `Depends: libglib2.0-bin, xdg-utils`), so your
  own versions still win.
- The desktop entry under its upstream name, `chatgpt.desktop`, which is the
  ID the app registers the `codex://` handler and its Wayland `app_id` under,
  pointed at the FHS launcher. Icons scaled from the shipped 1024 px one.
- Wayland: as upstream, the app uses XWayland in a Wayland session, and
  `NIXOS_OZONE_WL` does not change that: OpenAI calls native Wayland
  experimental (floating windows, window positioning, focus and keyboard
  shortcuts may not fully work). With `CODEX_DESKTOP_NATIVE_WAYLAND=1` in the
  environment, which the module's `nativeWayland` option sets for the
  session, the launcher starts it with `--ozone-platform=wayland
  --enable-wayland-ime=true` and the `GlobalShortcutsPortal` feature, so the
  dictation and voice hotkeys register through the portal where the desktop's
  portal implements GlobalShortcuts (KDE Plasma's does; COSMIC's does not
  yet). It is a run-time switch, so the package stays the cached one.
  `chatgpt --ozone-platform=wayland` tries it once, and
  `chatgpt --ozone-platform=x11` overrides it.
- Dropped: Chromium's Qt 5 and Qt 6 theme shims (they link Qt; GTK is used
  instead) and the Debian launcher script. Shebangs are left as shipped.

The FHS environment adds Python 3, `gio`, procps, `which`, `getent`,
bubblewrap, perl, and the libraries the downloaded runtime links but does not
bundle. It also binds the host's `/etc/codex`, `/etc/opt`, `/etc/gitconfig`,
`/etc/ssh`, `/etc/terminfo` and `/etc/xdg`, which `buildFHSEnv` would
otherwise hide, and drops the compiler flags its `/etc/profile` exports, which
would leak into builds the agent runs.

### The CLI

OpenAI's `codex-package` release, unpacked as shipped into `lib/codex`:
`bin/codex`, `bin/codex-code-mode-host`, `bin/codex-exec-server`, the bundled
ripgrep and bubblewrap, and the voice runtime. Codex finds those from its own
resolved path, verifies the bundled bubblewrap against a digest compiled into
it, and refuses to stage a package with symlinks leaving it, so nothing in
there is stripped, rewritten or linked elsewhere. All of it is static except
the voice helper and, on aarch64, ripgrep, which are patched in place against
glibc; Codex checks neither by digest.

`bin/codex` is a small wrapper outside that directory, which only appends
nixpkgs' bubblewrap to `PATH` (Codex prefers a system `bwrap` and warns at every
start without one). Shell completions for bash, zsh and fish are installed.

## System integration

The module's options, under `programs.codex-desktop`:

| Option | Default | Effect |
| --- | --- | --- |
| `enable` | `false` | Install the app |
| `fhs` | `true` | Run it in the FHS environment; `false` installs `codex-desktop-unwrapped` |
| `nativeComputerUse.enable` | `false` | Enable [native app control in ChatGPT](#native-app-control-experimental) |
| `nativeWayland` | `false` | Start on native Wayland in a Wayland session (experimental upstream), from the next login; sets `CODEX_DESKTOP_NATIVE_WAYLAND` |
| `package` | this flake's | The app package |
| `codex.enable` | `true` | Install the CLI at the app's build |
| `codex.package` | this flake's | The CLI package |
| `codex.settings` | see below | `/etc/codex/config.toml` |
| `remoteControl.users` | `[ ]` | Users who may enroll the machine for Remote control: turns on `security.tpm2` and adds them to `tss` |
| `codexMicro.enable` | `true` | A `uaccess` udev rule for the Codex Micro and Creator Micro V2 keypads |

It also sets, with `mkDefault`, GNOME Keyring as the Secret Service, except on
Plasma, which has KWallet: Chromium keeps the key it encrypts your session with
there.

### Codex configuration

`codex.settings` is written to `/etc/codex/config.toml`, which both the CLI
and the app's built-in Codex read beneath each user's `~/.codex/config.toml`.
Two defaults are set there, because this flake is what updates Codex:

```toml
check_for_update_on_startup = false   # no "Update available" for GitHub releases newer than the app's

[features]
daemon_auto_start = false             # no background service updating itself from chatgpt.com
```

By default the interactive CLI starts a background service that copies the
whole CLI into `~/.codex/packages` and then updates that copy from
`chatgpt.com` every hour, so the terminal would drift away from the app. If
you used Codex with that service before, stop it once with
`codex app-server daemon stop` and remove `~/.codex/packages/app-server-daemon`.

### Things the system has to provide

- A Secret Service (GNOME Keyring or KWallet) for the app to keep you signed
  in; otherwise start it with `--password-store=basic`.
- `xdg-desktop-portal` with a backend for screen sharing, the file chooser and
  global shortcuts on Wayland. Desktop environments enable one.
- A StatusNotifierItem host for the tray icon (GNOME needs the AppIndicator
  extension).
- An owner for `codex://` links. The desktop entry declares the scheme, and
  the app registers itself as its default at every start, which fails
  harmlessly when Home Manager owns `mimeapps.list`; declare it there instead:
  `xdg.mimeApps.defaultApplications."x-scheme-handler/codex" = "chatgpt.desktop";`
- Unprivileged user namespaces, for the FHS environment and both sandboxes
  (the NixOS default; the module asserts it).

## Closure

| Path | Closure |
| --- | --- |
| `codex-desktop-unwrapped` | 2.0 GiB: the app 1.2 GiB, the Codex CLI 476 MiB, dependencies 413 MiB |
| `codex-desktop` (FHS) | 2.5 GiB: the above, plus the environment's Python, perl and libraries |
| `codex` | 517 MiB, nearly all of it OpenAI's package |

The CLI is shared: the app links to the same store path that `codex`
installs. `nix flake check` fails if full PipeWire, systemd, perl, Python, Qt,
GStreamer, ffmpeg or xdg-utils appear in the app's closure, or if its
dependencies, everything but the app and the CLI, grow past 500 MiB. The PipeWire client library is the one
[claude-desktop](https://github.com/AlexeyMatskevich/claude-desktop) builds,
from the same file and the same nixpkgs, so with both installed it is one
store path.

## Not covered

- **Voice in the CLI (`/voice`)** starts, but finds no audio devices on NixOS:
  its helper has ALSA linked in statically, which reads
  `/usr/share/alsa/alsa.conf` and does not understand NixOS's ALSA
  configuration. Voice and dictation in the app are unaffected; they use
  Chromium's audio.
- **The TUI's terminal resume** relaunches the CLI's resolved store path, not
  the `codex` wrapper, so a resumed session runs without the wrapper's
  bubblewrap on `PATH` and falls back to the bundled one.

## Development

```bash
nix develop                    # asar, cosign, curl, dpkg, gnupg, jq, shellcheck, nixfmt, zstd
nix flake check                # builds everything, checks the pins and the module
./scripts/update.sh            # regenerate sources.json
./scripts/update.sh --check    # exit non-zero if a newer app exists
./scripts/update-codex.sh      # regenerate codex/sources.json for that app
./scripts/update-codex.sh --force   # rewrite it even when already current
```

## Binary cache

There is nothing to compile except the trimmed PipeWire client library; the
rest is OpenAI's binaries and cache.nixos.org. CI pushes the packages to the
Cachix cache named by the repository variable `CACHIX_NAME`, with the token in
the `CACHIX_AUTH_TOKEN` secret, when both are set. Add that cache's substituter
and key to `nix.settings` to use it.

## License

The packaging in this repository is MIT. The ChatGPT desktop app is
proprietary and covered by [OpenAI's Terms of Use](https://openai.com/policies/terms-of-use);
the Codex CLI is Apache-2.0. The repository itself contains no OpenAI
binaries; it records where to fetch them and what they should hash to. A
binary cache, when CI is given one, holds the built packages, and with them
OpenAI's app binaries as patched here.
