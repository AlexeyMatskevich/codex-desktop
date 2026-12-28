{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  asar,
  nodejs,
  dpkg,
  imagemagick,
  jq,
  makeShellWrapper,
  wrapGAppsHook3,
  alsa-lib,
  at-spi2-atk,
  at-spi2-core,
  atk,
  cairo,
  cups,
  dbus,
  expat,
  fontconfig,
  freetype,
  gdk-pixbuf,
  glib,
  gsettings-desktop-schemas,
  gtk3,
  libdrm,
  libgbm,
  libGL,
  libglvnd,
  libnotify,
  libpulseaudio,
  libva-minimal,
  libxcursor,
  libusb1,
  libx11,
  libxcb,
  libxcomposite,
  libxdamage,
  libxext,
  libxfixes,
  libxkbcommon,
  libxkbfile,
  libxrandr,
  libxshmfence,
  libxtst,
  nspr,
  nss,
  openssl,
  pango,
  pciutils,
  procps,
  systemdLibs,
  tpm2-tss,
  util-linux,
  vulkan-loader,
  tectonic-unwrapped,
  versionCheckHook,
  callPackage,
  codex-cli ? callPackage ./codex/package.nix { },
  bash,
  coreutils,
  xdg-shims ? callPackage ./nix/xdg-shims.nix { },
  libpipewire ? callPackage ./nix/libpipewire.nix { },
  sources ? lib.importJSON ./sources.json,
  # The LaTeX preview and the bundled LaTeX plugin compile with Tectonic. The
  # app looks for it at resources/tectonic/tectonic and exports that path to
  # the plugin and to the sandbox it compiles in. The arm64 .deb ships a
  # static one there; the amd64 .deb does not, so nixpkgs' goes in its place.
  # Without one, both fall back to a TeX Live on PATH.
  withTectonic ? true,
}:

let
  source =
    sources.sources.${stdenv.hostPlatform.system}
      or (throw "codex-desktop has no Linux package for ${stdenv.hostPlatform.system}; OpenAI publishes amd64 and arm64 only");

  # Where the .deb puts everything, and where we keep it. The layout matters:
  # the app resolves the Codex CLI, node, ripgrep, its plugins and skills
  # relative to `process.resourcesPath`.
  appDir = "lib/chatgpt";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "codex-desktop";
  version = sources.version;

  outputs = [
    "out"
    "doc"
  ];

  src = fetchurl {
    inherit (source) url hash;
  };

  nativeBuildInputs = [
    autoPatchelfHook
    asar
    nodejs
    dpkg
    imagemagick
    jq
    makeShellWrapper
    wrapGAppsHook3
  ];

  buildInputs = [
    alsa-lib
    at-spi2-atk
    at-spi2-core
    atk
    cairo
    cups
    dbus
    expat
    fontconfig
    freetype
    gdk-pixbuf
    glib
    gsettings-desktop-schemas
    gtk3
    libdrm
    libgbm
    libGL
    libnotify
    libusb1
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxkbfile
    libxrandr
    libxshmfence
    libxtst
    nspr
    nss
    openssl
    pango
    # libudev and libsystemd only; `lib.getLib systemd` is the whole of
    # systemd, since it has no separate lib output.
    systemdLibs
    tpm2-tss
    util-linux
    (lib.getLib stdenv.cc.cc)
  ];

  # Loaded with dlopen at runtime rather than linked, so autoPatchelfHook
  # cannot see the need for them from the ELF headers. These are the ones the
  # runtime names in its own strings and that matter on a desktop: GL and
  # Vulkan through libglvnd and the loader, notifications, PulseAudio
  # (otherwise Chromium drops to bare ALSA for the microphone and sounds),
  # libpipewire for screen capture on Wayland, libpci for GPU detection,
  # libXcursor for the X11 cursor theme and VA-API for video decoding.
  # ANGLE is linked into the executable, which is what dlopens all of
  # these, so its RUNPATH is enough and no LD_LIBRARY_PATH is needed (one
  # would leak into the integrated terminal and every agent command).
  # Secrets go to the Secret Service over D-Bus, so libsecret is not among
  # them.
  runtimeDependencies = map lib.getLib [
    systemdLibs
    libglvnd
    libnotify
    libpulseaudio
    libpipewire
    libva-minimal
    libxcursor
    pciutils
    vulkan-loader
  ];

  unpackPhase = ''
    runHook preUnpack

    dpkg-deb --fsys-tarfile "$src" |
      tar --extract --no-same-permissions --no-same-owner

    runHook postUnpack
  '';

  # The runtime is a prebuilt Chromium whose asar archives and V8 snapshots are
  # checked against their own offsets, and the Codex CLI beside it is compared
  # byte for byte with the release the CLI package installs.
  dontStrip = true;

  # The bundled plugins, skills and helper scripts are OpenAI's files, copied
  # into ~/.codex by the app and compared with their bundle IDs. They ask for
  # /bin/sh and /usr/bin/env, both of which NixOS has and the FHS environment
  # has too, so they are left exactly as shipped.
  dontPatchShebangs = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/${appDir}" "$out/bin" "$out/share"
    cp -r usr/lib/chatgpt/. "$out/${appDir}/"

    # Mirror app-server projects when Desktop discovers a local bridge chat.
    # Repack only the JS archive. Keep native modules on their original paths.
    node --test ${./nix/sidebar}/test-projects.cjs
    archive="$out/${appDir}/resources/app.asar"
    asar extract "$archive" "$TMPDIR/desktop-src"
    node ${./nix/sidebar}/install.cjs "$TMPDIR/desktop-src"
    asar pack "$TMPDIR/desktop-src" "$TMPDIR/sidebar.asar" --unpack '*.node'
    diff -qr "$archive.unpacked" "$TMPDIR/sidebar.asar.unpacked"
    mv "$TMPDIR/sidebar.asar" "$archive"

    # Chromium's Qt platform-theme shims, which it only dlopens under a Qt
    # desktop and which link Qt 5 and Qt 6. Without them it uses GTK, as it
    # does everywhere else.
    rm "$out/${appDir}/libqt5_shim.so" "$out/${appDir}/libqt6_shim.so"

    # The Debian launcher resolves its own symlink to find the binary; the
    # wrapper below does that job.
    rm "$out/${appDir}/codex-launcher"

    # The Codex CLI the app runs for its agent, and its code-mode host, are
    # the very binaries of the CLI package: checked byte for byte here, then
    # replaced with links into it. That keeps the app and the CLI on one
    # build, saves the second copy, and gives the app's Codex the CLI's
    # package layout around it: its own bubblewrap for the sandbox (checked
    # against a digest compiled into codex) and its own ripgrep.
    for bin in codex codex-code-mode-host; do
      if ! cmp -s "$out/${appDir}/resources/$bin" "${codex-cli}/lib/codex/bin/$bin"; then
        echo "resources/$bin is not bin/$bin of codex ${codex-cli.version}; run scripts/update-codex.sh" >&2
        exit 1
      fi
      ln -sf "${codex-cli}/lib/codex/bin/$bin" "$out/${appDir}/resources/$bin"
    done

    # Chromium loads the Vulkan loader from next to its executable. The
    # bundled one looks for drivers only under /usr and /etc; nixpkgs' looks
    # in /run/opengl-driver too, where NixOS puts them.
    ln -sf ${lib.getLib vulkan-loader}/lib/libvulkan.so.1 "$out/${appDir}/libvulkan.so.1"

    mkdir -p "$doc/share/doc/codex-desktop"
    mv "$out/${appDir}/LICENSES.chromium.html" "$doc/share/doc/codex-desktop/"
    cp usr/share/doc/chatgpt/copyright "$doc/share/doc/codex-desktop/copyright"

    install -Dm644 usr/share/metainfo/com.openai.chatgpt.metainfo.xml \
      "$out/share/metainfo/com.openai.chatgpt.metainfo.xml"

    # The .deb ships one 1024x1024 icon, in pixmaps. Icon themes look for
    # sized ones under hicolor, so scale it down for them too.
    install -Dm644 usr/share/pixmaps/chatgpt.png "$out/share/pixmaps/chatgpt.png"
    for size in 16 24 32 48 64 128 256 512; do
      mkdir -p "$out/share/icons/hicolor/''${size}x''${size}/apps"
      magick usr/share/pixmaps/chatgpt.png -resize "''${size}x''${size}" \
        "$out/share/icons/hicolor/''${size}x''${size}/apps/chatgpt.png"
    done

    ${lib.optionalString withTectonic ''
      if [ ! -e "$out/${appDir}/resources/tectonic/tectonic" ]; then
        ln -s ${lib.getExe tectonic-unwrapped} "$out/${appDir}/resources/tectonic/tectonic"
      fi
    ''}
    # `Exec=chatgpt` resolves against a Debian $PATH. Point the entry at the
    # wrapper instead, so a launcher finds the app without the profile on PATH.
    install -Dm644 usr/share/applications/chatgpt.desktop \
      "$out/share/applications/chatgpt.desktop"
    substituteInPlace "$out/share/applications/chatgpt.desktop" \
      --replace-fail "Exec=chatgpt " "Exec=$out/bin/chatgpt "

    runHook postInstall
  '';

  postFixup = ''
    plugins="$out/${appDir}/resources/plugins"
    libexec="$out/libexec/codex-desktop"
    mkdir -p "$libexec"

    # Every native binary in the bundled plugins, as plugin, plugin version
    # and path inside the plugin: where the app's copies of them end up.
    : >"$libexec/plugin-binaries"
    # (Not $name and $version: those are the derivation's, and the version
    # check after this phase reads $version.)
    for pluginDir in "$plugins"/openai-bundled/plugins/*/; do
      pluginName=$(basename "$pluginDir")
      pluginVersion=$(jq -er .version "$pluginDir/.codex-plugin/plugin.json")
      while IFS= read -r -d "" f; do
        if isELF "$f"; then
          printf '%s\t%s\t%s\n' "$pluginName" "$pluginVersion" "''${f#"$pluginDir"}" \
            >>"$libexec/plugin-binaries"
        fi
      done < <(find "$pluginDir" -type f -print0 | sort -z)
    done
    if ! awk -F '\t' '$1 == "chrome" && $3 ~ /extension-host$/ { found = 1 } END { exit !found }' \
      "$libexec/plugin-binaries"; then
      echo "no Chrome extension host among the plugin binaries:" >&2
      cat "$libexec/plugin-binaries" >&2
      exit 1
    fi

    substitute ${./nix/prepare-plugins.sh} "$libexec/prepare-plugins" \
      --subst-var-by bash ${bash} \
      --subst-var-by coreutils ${coreutils} \
      --subst-var-by resources "$out/${appDir}/resources" \
      --subst-var-by storeDir ${builtins.storeDir} \
      --subst-var-by binaries "$libexec/plugin-binaries" \
      --subst-var-by key "$(basename "$out")"
    chmod +x "$libexec/prepare-plugins"

    # The app runs `gio` for its "Open in" menu, file types and the default
    # browser (Debian: Depends libglib2.0-bin), the xdg tools through the
    # Chromium runtime (Depends xdg-utils), and `ps` for its process tree.
    # They go at the end of PATH, so a user's own copies still win.
    #
    # Native Wayland is opt-in at run time, so that turning it on does not
    # mean a build of the app of one's own: with CODEX_DESKTOP_NATIVE_WAYLAND
    # set, and only in a Wayland session, the app starts on native Wayland
    # with input method support, and with GlobalShortcutsPortal, so the
    # dictation and voice hotkeys register through xdg-desktop-portal where
    # the portal implements GlobalShortcuts, the only way a native Wayland
    # client gets global shortcuts. Otherwise it uses XWayland, as upstream:
    # OpenAI calls native Wayland experimental (floating windows, window
    # positioning, focus and keyboard shortcuts may not fully work), so
    # NIXOS_OZONE_WL, which most users set for every Electron app, does not
    # turn it on. The app merges its own features into --enable-features
    # rather than replacing it, and a user's arguments come last, so
    # `chatgpt --ozone-platform=x11` still wins.
    makeShellWrapper "$out/${appDir}/ChatGPT" "$out/bin/chatgpt" \
      "''${gappsWrapperArgs[@]}" \
      --suffix PATH : ${
        lib.makeBinPath [
          xdg-shims
          glib.bin
          procps
        ]
      } \
      --run 'if plugins_root=$('"$out"'/libexec/codex-desktop/prepare-plugins); then export CODEX_ELECTRON_BUNDLED_PLUGINS_RESOURCES_PATH="$plugins_root"; fi' \
      --add-flags "\''${CODEX_DESKTOP_NATIVE_WAYLAND:+\''${WAYLAND_DISPLAY:+--ozone-platform=wayland --enable-wayland-ime=true --enable-features=GlobalShortcutsPortal}}"
  '';

  # wrapGAppsHook3 would otherwise wrap the Chromium binary directly, and the
  # wrapper it writes replaces argv[0] with a path Chromium then re-execs for
  # its zygote processes.
  dontWrapGApps = true;

  # The runtime answers --version itself, before it loads any JavaScript or
  # needs a display. --help would run `man`.
  doInstallCheck = true;
  nativeInstallCheckInputs = [ versionCheckHook ];
  versionCheckProgramArg = "--version";

  passthru = {
    inherit (source) url;
    inherit libpipewire xdg-shims codex-cli;
    updateScript = ./scripts/update.sh;
  };

  meta = {
    description = "ChatGPT desktop app (formerly Codex desktop), packaged from OpenAI's apt repository";
    longDescription = ''
      The official ChatGPT desktop application for Linux, in preview: chat,
      projects and Codex in one window, with local files, an integrated
      terminal, git worktrees, plugins and skills.

      Repackaged from the .deb OpenAI publishes at persistent.oaistatic.com,
      pinned to a hash taken from that repository's PGP-signed index.
    '';
    homepage = "https://developers.openai.com/codex/app";
    downloadPage = "https://learn.chatgpt.com/docs/linux/linux-app";
    license = {
      fullName = "OpenAI Terms of Use";
      url = "https://openai.com/policies/terms-of-use";
      free = false;
      redistributable = false;
    };
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "chatgpt";
    outputsToInstall = [ "out" ];
  };
})
