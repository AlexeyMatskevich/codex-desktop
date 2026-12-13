# The ChatGPT desktop app inside an FHS environment.
#
# The application itself is the store-path build from package.nix: the
# Chromium runtime, its Node helpers and every native module are patched
# against nixpkgs and need none of this. What does need it is what the app
# runs that never went through Nix:
#
#  - fixed paths in its JavaScript: /bin/cp copies the git index for diffs,
#    staging and patch application, /usr/bin/python3 checks worktree
#    snapshots, /bin/sh, /bin/bash and /bin/zsh run login shells;
#  - the login-shell environment it captures at startup, which falls back to
#    /bin/bash when the user's shell is not POSIX (nushell, for one);
#  - what it downloads into the home directory and executes: the "Primary
#    Runtime" (Python, Node, pnpm), language servers, Codex runtimes, all
#    linked against /lib64/ld-linux-*.so.
#
# buildFHSEnv gives those a /usr, a /bin and a loader inside a bubblewrap
# mount namespace, and leaves the rest of the system alone. That is the
# alternative to nix-ld, which would put a loader at /lib64 for every
# program on the machine.
{
  lib,
  buildFHSEnv,
  writeShellScript,
  codex-desktop-unwrapped,
}:

let
  unwrapped = codex-desktop-unwrapped;

  # buildFHSEnv mounts a fresh /etc with only a list of entries from the
  # host. These are the ones the app, the Codex CLI and what they start read
  # that the list leaves out: the CLI's system config and requirements
  # (/etc/codex), the runtime's managed policies (/etc/opt/codex), git's and
  # ssh's system config, /etc/xdg, where NixOS writes mimeapps.list for `gio`
  # and the xdg tools, and terminfo for the integrated terminal.
  #
  # Bound read-only from the host rather than linked to /.host-etc: a bind
  # mounts over anything a package in the environment put there, where a
  # symlink would abort the launch, and --ro-bind-try skips what the host
  # does not have.
  hostEtc = [
    "codex"
    "gitconfig"
    "opt"
    "ssh"
    "terminfo"
    "xdg"
  ];
in
buildFHSEnv {
  pname = "codex-desktop";
  inherit (unwrapped) version;
  executableName = "chatgpt";

  # buildFHSEnv already brings glibc, libgcc/libstdc++, bash, coreutils,
  # findutils, gawk, gnugrep, gnused, gnutar, gzip, bzip2 and xz: that covers
  # /bin/cp, /bin/sh, /bin/bash, and the tar and xz the app unpacks its
  # runtime with. On top of that:
  #
  #  - python3: the fixed /usr/bin/python3, dictation ducking, the LaTeX
  #    helpers (the full one, since the TeX Live installer needs ssl);
  #  - glib for `gio`, which the app calls for "Open in", file types and the
  #    default browser (the xdg shims stay at the end of PATH, from the app's
  #    own wrapper, so a real xdg-utils on the host still wins);
  #  - procps and which, which the app and its Chrome plugin call by name
  #    (`ps -q` is procps-only);
  #  - getent, which the worktree scripts use to find the user's shell;
  #  - bubblewrap, for the Codex CLI's sandbox. The app's codex is a link into
  #    the CLI package and would fall back to that package's own bwrap, but
  #    Codex prefers one on PATH: without it, it warns at every start and
  #    cannot use its transparent TCP proxy;
  #  - the libraries the "Workspace Dependencies" runtime the app downloads
  #    (Python, Node, git, LibreOffice, poppler) links but does not bundle;
  #  - perl, which the TeX Live the LaTeX plugin can install needs for tlmgr.
  #
  # They are a fallback: `profile` below puts /usr/bin after the user's own
  # PATH, so the user's git, ssh, python3, editors and toolchains win.
  targetPkgs =
    pkgs: with pkgs; [
      python3
      glib
      procps
      which
      getent
      bubblewrap

      curl
      expat
      fontconfig
      freetype
      lcms2
      libxcrypt-legacy
      nspr
      nss
      openssl
      zlib

      perl
    ];

  extraBwrapArgs = map (entry: "--ro-bind-try /etc/${entry} /etc/${entry}") hostEtc;

  # Appended to the environment's /etc/profile, which its init sources, and
  # so does the login shell the app starts to read the user's environment.
  # That profile puts /usr/bin first on PATH and exports the include and
  # library flags a compiler in the environment would need. Both reach the
  # integrated terminal and every command the agent runs, where the first
  # hides the user's own python3, perl or curl behind the environment's, and
  # the second leaks into builds and `nix develop` shells. So the
  # environment's directories go to the end of PATH, where they are a
  # fallback, and the flags are dropped. Fixed paths such as /usr/bin/python3
  # and /bin/cp still resolve to the environment.
  profile = ''
    __codex_path=":$PATH:"
    for __codex_dir in /usr/bin /usr/sbin; do
      while [ "''${__codex_path#*:"$__codex_dir":}" != "$__codex_path" ]; do
        __codex_path="''${__codex_path%%:"$__codex_dir":*}:''${__codex_path#*:"$__codex_dir":}"
      done
    done
    __codex_path="''${__codex_path#:}"
    __codex_path="''${__codex_path%:}"
    export PATH="''${__codex_path:+$__codex_path:}/usr/bin:/usr/sbin"
    unset __codex_path __codex_dir
    unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS PKG_CONFIG_PATH ACLOCAL_PATH
  '';

  # Anything already on LD_LIBRARY_PATH is dropped first. The runtime
  # resolves libraries from it before its own RUNPATH, and a terminal is the
  # usual place to inherit one built against another nixpkgs. The app needs
  # none of its own: what it dlopens is in its executable's RUNPATH.
  #
  # __NIXOS_SET_ENVIRONMENT_DONE keeps NixOS's /etc/bashrc and /etc/zshenv
  # from sourcing set-environment again when the app starts a login shell to
  # read the user's environment. That script resets PATH from scratch, which
  # would drop /usr/bin and with it every tool listed above. A graphical
  # NixOS session normally has it set already.
  runScript = writeShellScript "codex-desktop-fhs-run" ''
    unset LD_LIBRARY_PATH
    export __NIXOS_SET_ENVIRONMENT_DONE=1
    exec ${unwrapped}/bin/chatgpt "$@"
  '';

  # Launchers and the codex:// handler must start the environment, not the
  # bare app. The entry keeps its upstream name, chatgpt.desktop: the app
  # registers the handler under exactly that ID.
  extraInstallCommands = ''
    ln -s chatgpt "$out/bin/codex-desktop"
    mkdir -p "$out/share/applications"
    ln -s ${unwrapped}/share/icons "$out/share/icons"
    ln -s ${unwrapped}/share/pixmaps "$out/share/pixmaps"
    ln -s ${unwrapped}/share/metainfo "$out/share/metainfo"
    substitute ${unwrapped}/share/applications/chatgpt.desktop \
      "$out/share/applications/chatgpt.desktop" \
      --replace-fail "Exec=${unwrapped}/bin/chatgpt" "Exec=$out/bin/chatgpt"
  '';

  passthru = {
    inherit unwrapped hostEtc;
    inherit (unwrapped) libpipewire xdg-shims url;
  };

  meta = unwrapped.meta // {
    description = "${unwrapped.meta.description}, run in an FHS environment";
    mainProgram = "chatgpt";
  };
}
