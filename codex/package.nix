# The Codex CLI, at exactly the build the packaged ChatGPT desktop app ships.
#
# The .deb carries the CLI as resources/codex, and the app runs that copy for
# its own agent. sources.json next to this file is derived from it by
# scripts/update-codex.sh: it reads the version from that binary, takes the
# matching release from github.com/openai/codex, checks the release's
# Sigstore signature against OpenAI's release workflow, and requires the
# release's bin/codex to be byte-identical to the app's. So the terminal and
# the app run the same Codex, and they move together.
#
# The release is OpenAI's own "codex-package" layout, installed as shipped:
#
#   lib/codex/codex-package.json   marks the directory as a package
#   lib/codex/bin/                 codex, codex-code-mode-host, codex-exec-server
#   lib/codex/codex-path/rg        ripgrep, put first on PATH for the agent
#   lib/codex/codex-resources/     bwrap for the sandbox, the voice runtime
#
# codex finds the rest of the package from its own resolved path, and checks
# more than the layout: the bundled bwrap against a SHA-256 compiled into
# codex, and every file it copies against symlinks that leave the package.
# So nothing in lib/codex is stripped, rewritten or symlinked elsewhere, and
# the wrapper lives outside it. Every binary there is static except the voice
# helper, and on aarch64 ripgrep, which are patched in place against
# nixpkgs' glibc; neither is among what codex checks by digest.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  installShellFiles,
  makeShellWrapper,
  zstd,
  bubblewrap,
  versionCheckHook,
  writableTmpDirAsHomeHook,
  sources ? lib.importJSON ./sources.json,
}:

let
  source =
    sources.sources.${stdenv.hostPlatform.system}
      or (throw "codex is packaged here for x86_64-linux and aarch64-linux only, not ${stdenv.hostPlatform.system}");
in
stdenv.mkDerivation (finalAttrs: {
  pname = "codex";
  inherit (sources) version;

  src = fetchurl {
    inherit (source) url hash;
  };

  nativeBuildInputs = [
    autoPatchelfHook
    installShellFiles
    makeShellWrapper
    writableTmpDirAsHomeHook
    zstd
  ];

  # For ripgrep on aarch64, which is linked against glibc and libgcc_s.
  buildInputs = [ (lib.getLib stdenv.cc.cc) ];

  strictDeps = true;

  # The tarball has no top-level directory.
  unpackPhase = ''
    runHook preUnpack
    mkdir source
    tar --zstd --extract --file "$src" --directory source --no-same-owner
    runHook postUnpack
  '';
  sourceRoot = "source";

  dontConfigure = true;
  dontBuild = true;

  # codex verifies the bundled bwrap against a digest compiled into it, and
  # `strip --strip-debug` changes the bytes of some of these binaries.
  dontStrip = true;

  # Only the voice helper is dynamically linked; patched below, on its own.
  dontAutoPatchelf = true;

  installPhase = ''
    runHook preInstall

    for f in codex-package.json bin/codex bin/codex-code-mode-host codex-path/rg codex-resources/bwrap; do
      if [ ! -f "$f" ]; then
        echo "the release has no $f; has the codex-package layout changed?" >&2
        exit 1
      fi
    done

    mkdir -p "$out/lib/codex" "$out/bin"
    cp -a bin codex-package.json codex-path codex-resources "$out/lib/codex/"

    # Put after anything on the user's PATH, so their own bubblewrap still
    # wins. codex would fall back to its bundled copy, but it warns at every
    # start when there is no bwrap on PATH, and its transparent network proxy
    # mode needs one.
    makeShellWrapper "$out/lib/codex/bin/codex" "$out/bin/codex" \
      --suffix PATH : ${lib.makeBinPath [ bubblewrap ]}

    runHook postInstall
  '';

  postInstall = lib.optionalString (stdenv.buildPlatform.canExecute stdenv.hostPlatform) ''
    installShellCompletion --cmd codex \
      --bash <("$out/lib/codex/bin/codex" completion bash) \
      --fish <("$out/lib/codex/bin/codex" completion fish) \
      --zsh <("$out/lib/codex/bin/codex" completion zsh)
  '';

  postFixup = ''
    # The /voice runtime: a glibc helper and the GStreamer it ships, which
    # find each other through $ORIGIN. It needs nothing from nixpkgs but the
    # loader and libc.
    if [ -d "$out/lib/codex/codex-resources/voice" ]; then
      autoPatchelf "$out/lib/codex/codex-resources/voice"
    fi

    # ripgrep, which codex puts first on the agent's PATH, is static on
    # x86_64 and linked against glibc on aarch64. Codex only requires it to
    # be a regular executable file in the package, so it is patched in place.
    autoPatchelf "$out/lib/codex/codex-path"

    # Everything else has to be static, since nothing else is patched: bin/
    # (the daemon compares bin/codex with the running executable byte for
    # byte) and bwrap (checked against a digest compiled into codex). A
    # release that adds a dynamic binary elsewhere fails here, not on a
    # user's machine.
    dynamic=""
    while IFS= read -r -d "" f; do
      if isELF "$f" && interp=$(patchelf --print-interpreter "$f" 2>/dev/null); then
        dynamic+="  $f ($interp)"$'\n'
      fi
    done < <(find "$out/lib/codex" \
      \( -path "$out/lib/codex/codex-resources/voice" -o -path "$out/lib/codex/codex-path" \) -prune \
      -o -type f -print0)
    if [ -n "$dynamic" ]; then
      echo "dynamically linked outside codex-resources/voice and codex-path, and not patched:" >&2
      printf '%s' "$dynamic" >&2
      exit 1
    fi
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [ versionCheckHook ];
  versionCheckKeepEnvironment = [ "HOME" ];
  versionCheckProgramArg = "--version";

  passthru = {
    inherit (sources) desktopVersion tag;
    inherit (source) target;
    updateScript = ../scripts/update-codex.sh;
  };

  meta = {
    description = "OpenAI's coding agent for the terminal, at the build the ChatGPT desktop app ships";
    longDescription = ''
      Codex CLI from OpenAI's signed GitHub release, at exactly the version
      the packaged ChatGPT desktop app bundles: the release's bin/codex is
      byte-identical to the app's resources/codex. Installed in OpenAI's own
      package layout, with its bundled ripgrep, bubblewrap and voice runtime.
    '';
    homepage = "https://github.com/openai/codex";
    downloadPage = "https://github.com/openai/codex/releases";
    changelog = "https://github.com/openai/codex/releases/tag/${sources.tag}";
    license = lib.licenses.asl20;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "codex";
  };
})
