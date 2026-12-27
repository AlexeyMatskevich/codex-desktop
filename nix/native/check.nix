{ pkgs, native }:
let
  inherit (pkgs) lib;
  gtkTypes = lib.makeSearchPath "lib/girepository-1.0" (
    with pkgs;
    [
      gtk3
      (lib.getLib pango)
      harfbuzz
      gdk-pixbuf
    ]
  );
in
pkgs.runCommand "codex-desktop-native-test"
  {
    nativeBuildInputs = with pkgs; [
      xorg-server
      weston
      dbus
      glib.bin
    ];
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
    LIBX11 = "${pkgs.libx11}/lib/libX11.so.6";
    GI_TYPELIB_PATH = "${native.typelibs}:${gtkTypes}";
    DBUS_CONFIG = "${pkgs.dbus}/share/dbus-1/session.conf";
  }
  ''
    export PATH=${pkgs.at-spi2-core}/libexec:$PATH
    export HOME=$TMPDIR
    ${native}/libexec/atspi --help
    cd ${./.}
    ${native.python}/bin/python3 -B test_launcher.py
    ${native.python}/bin/python3 -B test_sky_wayland.py
    ${native.python}/bin/python3 -B test_x11.py ${native.runtime}
    ${native.python}/bin/python3 -B test_gtk.py ${native.runtime}
    touch "$out"
  ''
