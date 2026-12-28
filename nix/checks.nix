# `nix flake check` builds these. The package builds are the first test:
# autoPatchelfHook fails a build on any shared library it cannot resolve, so
# a green check means every library the runtime and its native modules link
# is present.
{
  self,
  nixpkgs,
  system,
  pkgs,
}:

let
  inherit (self.packages.${system}) codex-desktop codex-desktop-unwrapped codex;
  native = self.lib.withNativeComputerUse system codex-desktop;
  appDir = "${codex-desktop-unwrapped}/lib/chatgpt";
in
{
  inherit codex-desktop codex-desktop-unwrapped codex;

  native-computer-use = import ./native/check.nix {
    inherit pkgs native;
  };

  # Verify the packaged desktop and its actual app-server interface both
  # at startup and after a new project arrives while the app is open.
  bridge-sidebar =
    pkgs.runCommand "codex-desktop-bridge-sidebar"
      {
        nativeBuildInputs = with pkgs; [
          xorg-server
          dbus
          python3
        ];
        FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
        APP = "${codex-desktop-unwrapped}/bin/chatgpt";
        CLI = "${codex}/bin/codex";
      }
      ''
        export HOME="$TMPDIR/profile" XDG_RUNTIME_DIR="$TMPDIR/runtime"
        export CODEX_HOME="$HOME/.codex"
        mkdir -m 700 "$HOME" "$XDG_RUNTIME_DIR"
        Xvfb -displayfd 1 -nolisten tcp -screen 0 1152x768x24 >display &
        display_pid=$!
        trap 'kill "$display_pid" || true' EXIT
        while [ ! -s display ]; do
          kill -0 "$display_pid"
          sleep 0.1
        done
        export DISPLAY=":$(cat display)"
        timeout 150 dbus-run-session --config-file=${pkgs.dbus}/share/dbus-1/session.conf \
          -- python3 ${./check-sidebar.py}
        touch "$out"
      '';

  # The version in sources.json has to be the version inside the archive,
  # otherwise the flake pins a label rather than a release. The app reports
  # its version from package.json in app.asar, and its updater reads
  # linux-package-metadata.json; both have to agree.
  version-matches-package =
    pkgs.runCommand "codex-desktop-version-matches-package"
      {
        nativeBuildInputs = [
          pkgs.asar
          pkgs.jq
        ];
        expected = codex-desktop-unwrapped.version;
      }
      ''
        # `asar extract-file` writes into the working directory.
        asar extract-file ${appDir}/resources/app.asar package.json
        actual="$(jq -r .version package.json)"
        metadata="$(jq -r .version ${appDir}/resources/linux-package-metadata.json)"
        if [ "$expected" != "$actual" ] || [ "$expected" != "$metadata" ]; then
          echo "sources.json says $expected, app.asar says $actual, linux-package-metadata.json says $metadata" >&2
          exit 1
        fi
        echo "codex-desktop $actual" >$out
      '';

  # The point of packaging the CLI here: it is the build this architecture's
  # app ships, not just one with the same version string. The app's
  # resources/codex and the CLI package's bin/codex have to be the same
  # bytes, and codex/sources.json has to follow the sources.json in use.
  codex-matches-desktop =
    let
      cliSources = nixpkgs.lib.importJSON ../codex/sources.json;
    in
    pkgs.runCommand "codex-matches-desktop"
      {
        nativeBuildInputs = [ pkgs.jq ];
        expectedDesktop = cliSources.desktopVersion;
        actualDesktop = codex-desktop-unwrapped.version;
        expectedVersion = codex.version;
      }
      ''
        if [ "$expectedDesktop" != "$actualDesktop" ]; then
          echo "codex/sources.json follows codex-desktop $expectedDesktop, sources.json pins $actualDesktop" >&2
          echo "run scripts/update-codex.sh" >&2
          exit 1
        fi

        # package.nix links the app's CLI to this package after comparing
        # the bytes; the link must be there and point at this very package.
        for bin in codex codex-code-mode-host; do
          target=$(readlink ${appDir}/resources/$bin)
          if [ "$target" != "${codex}/lib/codex/bin/$bin" ]; then
            echo "the app's resources/$bin is $target, not ${codex}/lib/codex/bin/$bin" >&2
            exit 1
          fi
        done
        cli=$(sha256sum <${codex}/lib/codex/bin/codex | cut -d' ' -f1)

        version=$(jq -r .version ${codex}/lib/codex/codex-package.json)
        if [ "$version" != "$expectedVersion" ]; then
          echo "codex-package.json says $version, the package is $expectedVersion" >&2
          exit 1
        fi

        echo "codex $version ($cli), shipped by codex-desktop $actualDesktop" >$out
      '';

  # codex checks its own package at runtime: the bundled bwrap against a
  # SHA-256 compiled into bin/codex, and every file it stages against
  # symlinks. Check both here rather than on a user's first sandboxed
  # command.
  codex-package-is-intact = pkgs.runCommand "codex-package-is-intact" { } ''
    pkg=${codex}/lib/codex
    links=$(find "$pkg" -type l)
    if [ -n "$links" ]; then
      echo "symlinks inside the codex package, which codex refuses to stage:" >&2
      echo "$links" >&2
      exit 1
    fi
    digest=$(sha256sum <"$pkg/codex-resources/bwrap" | cut -d' ' -f1)
    if ! grep -qaF "$digest" "$pkg/bin/codex"; then
      echo "codex-resources/bwrap ($digest) is not the bwrap bin/codex was built to trust" >&2
      exit 1
    fi
    echo "bwrap $digest" >$out
  '';

  # The writable plugin copy and the Chrome host refresh, run the way the
  # wrapper runs them, against a home directory with a stale host in it.
  prepare-plugins =
    pkgs.runCommand "codex-desktop-prepare-plugins"
      {
        nativeBuildInputs = [ pkgs.jq ];
      }
      ''
        export HOME=$PWD/home XDG_CACHE_HOME=$PWD/home/.cache
        prepare=${codex-desktop-unwrapped}/libexec/codex-desktop/prepare-plugins
        store=${appDir}/resources/plugins
        chrome=$(jq -r .version "$store/openai-bundled/plugins/chrome/.codex-plugin/plugin.json")

        host=extension-host/linux/x64/extension-host
        [ -e "$store/openai-bundled/plugins/chrome/$host" ] || host=extension-host/linux/arm64/extension-host
        cached="$HOME/.codex/plugins/cache/openai-bundled/chrome/$chrome/$host"
        mkdir -p "$(dirname "$cached")"
        echo stale >"$cached"
        chmod 555 "$(dirname "$cached")"

        # Roots left by other builds: one whose build is still in the store
        # stays, one whose build was collected goes.
        cache=$XDG_CACHE_HOME/codex-desktop-nix
        live=$(basename ${pkgs.coreutils})
        mkdir -p "$cache/$live/plugins" "$cache/00000000000000000000000000000000-gone/plugins"
        chmod 555 "$cache/00000000000000000000000000000000-gone/plugins"

        root=$("$prepare")
        case "$root" in
          "$cache"/*) ;;
          *) echo "unexpected plugin root: $root" >&2; exit 1 ;;
        esac
        [ -f "$root/plugins/openai-bundled/.agents/plugins/marketplace.json" ]
        touch "$root/plugins/openai-bundled/plugins/chrome/.mcp.json.tmp-check"
        cmp "$store/openai-bundled/plugins/chrome/$host" "$cached"
        [ -x "$cached" ]
        [ -d "$cache/$live" ]
        [ ! -e "$cache/00000000000000000000000000000000-gone" ]

        # The app takes the root for its whole resources directory: what it
        # resolves there besides plugins/ has to lead back to the store.
        for entry in cua_node/bin/node_repl cua_node/bin/node codex codex-code-mode-host rg skills app.asar; do
          if [ "$(realpath "$root/$entry")" != "$(realpath "${appDir}/resources/$entry")" ]; then
            echo "$root/$entry does not lead to the store's resources/$entry" >&2
            exit 1
          fi
        done
        [ ! -L "$root/plugins" ]

        # A second start reuses the copy.
        [ "$("$prepare")" = "$root" ]
        echo "$root" >$out
      '';

  # The fixed paths the app runs have to be in the environment's /usr.
  fhs-layout =
    let
      rootfs = codex-desktop.fhsenv;
    in
    pkgs.runCommand "codex-desktop-fhs-layout" { } ''
      for tool in cp sh bash env python3 gio ps which getent bwrap tar xz; do
        if [ ! -x "${rootfs}/usr/bin/$tool" ]; then
          echo "the FHS environment has no /usr/bin/$tool" >&2
          exit 1
        fi
      done
      echo ok >$out
    '';

  # The closure is most of what package.nix is about, so a dependency that
  # quietly drags in the whole of PipeWire, systemd or an interpreter fails
  # here. The budget covers everything except the app's own store path: that
  # is OpenAI's payload, and a bigger upstream release must not be able to
  # block the hourly update. It is the app's closure that is held to this,
  # not the FHS environment's, which adds Python and tools on purpose.
  closure-is-slim =
    pkgs.runCommand "codex-desktop-closure-is-slim"
      {
        closure = pkgs.closureInfo { rootPaths = [ codex-desktop-unwrapped ]; };
        app = codex-desktop-unwrapped;
        # The CLI the app runs: the same package `codex` installs, so it is
        # counted with the app rather than against the budget.
        cli = codex-desktop-unwrapped.codex-cli;
        maxDepsMiB = 500;
      }
      ''
        bad=$(grep -E -- '-(qemu-[0-9]|perl-[0-9]|python3-[0-9]|systemd-[0-9]|xdg-utils-|pipewire-[0-9]|ffmpeg|gstreamer-|qtbase-)' \
          "$closure/store-paths" || true)
        if [ -n "$bad" ]; then
          echo "unwanted paths in the codex-desktop closure:" >&2
          echo "$bad" >&2
          exit 1
        fi

        # registration is path, hash, size, deriver, reference count, then
        # that many references, for each path in the closure.
        size() {
          awk -v want="$1" '
            state == 0 { path = $0; state = 1; next }
            state == 1 { state = 2; next }
            state == 2 { if (path == want) { print $0; found = 1 }; state = 3; next }
            state == 3 { state = 4; next }
            state == 4 { refs = $0; state = refs > 0 ? 5 : 0; next }
            state == 5 { if (--refs == 0) state = 0 }
            END { if (!found) exit 1 }
          ' "$closure/registration"
        }
        appBytes=$(size "$app")
        cliBytes=$(size "$cli")

        total=$(( $(cat "$closure/total-nar-size") / 1048576 ))
        cliMiB=$(( cliBytes / 1048576 ))
        deps=$(( ($(cat "$closure/total-nar-size") - appBytes - cliBytes) / 1048576 ))
        echo "closure is $total MiB: the app, the $cliMiB MiB Codex CLI, and $deps MiB of dependencies"
        if [ "$deps" -gt "$maxDepsMiB" ]; then
          echo "dependencies are $deps MiB, over the $maxDepsMiB MiB budget" >&2
          exit 1
        fi
        echo "$total MiB total, $cliMiB MiB CLI, $deps MiB dependencies" >$out
      '';

  # Evaluation only, not a build: enough to catch an option this module sets
  # that nixpkgs has since renamed or removed, or an assertion it trips,
  # without standing up a whole system. unsafeDiscardStringContext keeps it
  # that way; with the context, `nix flake check` would build the system.
  nixos-module =
    let
      nixos = nixpkgs.lib.nixosSystem {
        modules = [
          self.nixosModules.default
          {
            nixpkgs.hostPlatform = system;
            boot.loader.grub.devices = [ "/dev/null" ];
            fileSystems."/" = {
              device = "/dev/null";
              fsType = "ext4";
            };
            system.stateVersion = "26.11";
            users.users.tester.isNormalUser = true;
            services.desktopManager.gnome.enable = true;
            programs.codex-desktop = {
              enable = true;
              nativeWayland = true;
              nativeComputerUse.enable = true;
              remoteControl.users = [ "tester" ];
              codex.settings.model = "gpt-5.5-codex";
            };
          }
        ];
      };
      inherit (nixos) config;
    in
    # Install exactly one desktop package so every launch uses the same worker.
    assert config.environment.sessionVariables.CODEX_DESKTOP_NATIVE_WAYLAND == "1";
    assert builtins.elem native config.environment.systemPackages;
    assert !(builtins.elem codex-desktop config.environment.systemPackages);
    assert builtins.elem "tss" config.users.users.tester.extraGroups;
    pkgs.runCommand "codex-desktop-nixos-module" { } ''
      echo ${builtins.unsafeDiscardStringContext config.system.build.toplevel.drvPath} >$out
    '';

  # The launcher's Wayland flags, by running it with the app swapped for
  # printf: none unless CODEX_DESKTOP_NATIVE_WAYLAND is set in a Wayland
  # session, and a user's own arguments after them.
  wayland-flags =
    pkgs.runCommand "codex-desktop-wayland-flags" { } ''
      export HOME=$PWD/home
      wrapper=${codex-desktop-unwrapped}/bin/chatgpt
      app="${appDir}/ChatGPT"
      grep -qF "exec \"$app\"" "$wrapper"
      sed "s|exec \"$app\"|exec printf '%s\\\\n'|" "$wrapper" >launcher
      chmod +x launcher

      args() { env -u CODEX_DESKTOP_NATIVE_WAYLAND -u WAYLAND_DISPLAY "$@" ./launcher --user-arg | tr '\n' ' '; }
      native="--ozone-platform=wayland --enable-wayland-ime=true --enable-features=GlobalShortcutsPortal --user-arg "

      [ "$(args WAYLAND_DISPLAY=wayland-0)" = "--user-arg " ]
      [ "$(args CODEX_DESKTOP_NATIVE_WAYLAND=1)" = "--user-arg " ]
      [ "$(args CODEX_DESKTOP_NATIVE_WAYLAND=1 WAYLAND_DISPLAY=wayland-0)" = "$native" ]
      echo ok >$out
    '';

  shellcheck =
    pkgs.runCommand "codex-desktop-shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; }
      ''
        shellcheck ${../scripts/update.sh} ${../scripts/update-codex.sh}
        shellcheck ${./prepare-plugins.sh}
        touch $out
      '';
}
