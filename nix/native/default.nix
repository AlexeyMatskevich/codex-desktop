{
  lib,
  stdenvNoCC,
  makeWrapper,
  symlinkJoin,
  python3,
  glib,
  at-spi2-core,
  gobject-introspection,
  zenity,
  codex-desktop,
}:

let
  app = codex-desktop;
  runtime = "${app.unwrapped or app}/lib/chatgpt/resources/cua_node";
  python = python3.withPackages (ps: [ ps.pygobject3 ]);
  typelibs = lib.makeSearchPath "lib/girepository-1.0" [
    at-spi2-core
    (lib.getLib glib)
    gobject-introspection
  ];
  skyBinary = "sky_linux_${if stdenvNoCC.hostPlatform.isAarch64 then "arm64" else "x64"}";
in
symlinkJoin {
  name = "${app.name}-computer-use";
  paths = [ app ];
  nativeBuildInputs = [ makeWrapper ];

  postBuild = ''
    mkdir -p "$out/libexec"
    unlink "$out/bin/chatgpt"
    ln -sfn chatgpt "$out/bin/codex-desktop"
    desktop=share/applications/chatgpt.desktop
    unlink "$out/$desktop"
    substitute "${app}/$desktop" "$out/$desktop" \
      --replace-fail "Exec=${app}/bin/chatgpt" "Exec=$out/bin/chatgpt"

    test -x ${runtime}/lib/node_modules/@oai/sky/bin/linux/${skyBinary}
    substitute ${./launcher.py} "$out/libexec/launcher.py" \
      --replace-fail '@skyBinary@' '${skyBinary}'

    for entry in bin/chatgpt:launch libexec/node_repl:worker libexec/native-apps:backend; do
      makeWrapper ${python3}/bin/python3 "$out/''${entry%:*}" \
        --add-flags "-I $out/libexec/launcher.py ''${entry#*:} $out ${runtime} ${lib.getExe app} ${lib.getExe zenity}"
    done

    cp ${./native_channel.py} "$out/libexec/native_channel.py"
    cp ${./app_trust.py} "$out/libexec/app_trust.py"
    cp ${./sky_wayland.py} "$out/libexec/sky_wayland.py"
    substitute ${./provider.py} "$out/libexec/provider.py" \
      --replace-fail '@dialog@' '${lib.getExe zenity}'
    makeWrapper ${python3}/bin/python3 "$out/libexec/atspi" \
      --add-flags "-I $out/libexec/provider.py"
    makeWrapper ${python}/bin/python3 "$out/libexec/atspi-driver" \
      --unset PYTHONPATH --unset PYTHONHOME \
      --set GI_TYPELIB_PATH '${typelibs}' \
      --add-flags "-sP $out/libexec/sky_wayland.py"
  '';

  passthru = (app.passthru or { }) // {
    inherit python runtime typelibs;
    nativeComputerUse = true;
  };
  inherit (app) meta;
}
