self:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.programs.codex-desktop;
  system = pkgs.stdenv.hostPlatform.system;
  toml = pkgs.formats.toml { };

  plasma = config.services.desktopManager.plasma6.enable;

  # Codex Micro and Creator Micro V2, by Work Louder, on Espressif's vendor
  # ID. The app opens their hidraw nodes directly, so the session user needs
  # read-write access; uaccess grants it to whoever is at the seat. The file
  # sorts before 73-seat-late.rules, which is where uaccess is applied, so it
  # cannot go in services.udev.extraRules (99-local.rules).
  codexMicroRules = pkgs.writeTextDir "lib/udev/rules.d/70-codex-micro.rules" ''
    KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="303a", ATTRS{idProduct}=="8360|8297|8298", TAG+="uaccess"
  '';
in
{
  options.programs.codex-desktop = {
    enable = lib.mkEnableOption "the ChatGPT desktop app (formerly Codex desktop)";

    fhs = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to run the app in an FHS environment. The app hardcodes
        /bin/cp, /usr/bin/python3 and /bin/bash, falls back to /bin/bash when
        the login shell is not POSIX, and downloads runtimes and language
        servers that need a standard dynamic loader. Inside the environment
        all of that is there. Turn it off to run the bare store-path build,
        where those features fail unless you provide the paths yourself.
        Without it, also consider setting
        `codex.settings.features.workspace_dependencies = false`: the
        runtime the app downloads otherwise puts wrappers for pdftoppm,
        soffice and the like that cannot start on NixOS in front of your
        own in agent commands.
      '';
    };

    nativeComputerUse.enable = lib.mkEnableOption ''
      the separate chatgpt-native launcher for experimental Linux app control.
      Run it after quitting Desktop. It uses AT-SPI with a window prompt, or
      the bundled X11 driver with a full-display prompt when given --x11
    '';

    nativeWayland = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to start the app on native Wayland in a Wayland session,
        with input method support and global shortcuts through
        xdg-desktop-portal (where the desktop's portal implements them). Off
        by default, as upstream: OpenAI calls native Wayland experimental,
        and the app uses XWayland otherwise.

        This sets CODEX_DESKTOP_NATIVE_WAYLAND for the session, which the
        app's launcher reads, so the package stays the one in the binary
        cache. It takes effect at the next login. Without the module, set
        the variable yourself, or try it once with
        `chatgpt --ozone-platform=wayland`.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${system}.${if cfg.fhs then "codex-desktop" else "codex-desktop-unwrapped"};
      defaultText = lib.literalMD ''
        `codex-desktop` from this flake, or `codex-desktop-unwrapped` when
        `fhs` is off
      '';
      description = "The codex-desktop package to install.";
    };

    codex = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        example = false;
        description = ''
          Whether to install the Codex CLI, at the build the installed app
          ships, so the terminal and the app run the same Codex. On by
          default: the app's own copy is not on PATH. Turn it off to keep a
          `codex` from elsewhere, such as nixpkgs.
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = self.packages.${system}.codex;
        defaultText = lib.literalMD "`codex` from this flake";
        description = "The codex package to install.";
      };

      settings = lib.mkOption {
        type = toml.type;
        default = { };
        example = lib.literalExpression ''
          {
            model = "gpt-5.5-codex";
            features.daemon_auto_start = true;
          }
        '';
        description = ''
          System-wide Codex configuration, written to /etc/codex/config.toml.
          Both the CLI and the app's built-in Codex read it, beneath each
          user's ~/.codex/config.toml, which overrides it key by key.

          Two defaults are set here, because this flake is what updates
          Codex. `check_for_update_on_startup = false` stops the CLI from
          announcing GitHub releases newer than the app's. And
          `features.daemon_auto_start = false` stops the CLI from starting
          its background service, which copies itself into
          ~/.codex/packages and then updates that copy from chatgpt.com every
          hour, so the terminal would drift away from the app.
        '';
      };
    };

    remoteControl = {
      users = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "alice" ];
        description = ''
          Users who can enroll this machine for Remote control. Enrollment
          creates a device key in the TPM through /dev/tpmrm0, and there is
          no fallback without one. Setting this turns on
          security.tpm2 and adds the users to its `tss` group; they must log
          out and back in for that to take effect.
        '';
      };
    };

    codexMicro.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      example = false;
      description = ''
        Whether to let the logged-in user open the Codex Micro and Creator
        Micro V2 keypads, which the app drives over hidraw. Adds a udev rule
        for those USB IDs only.
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        environment.systemPackages = [ cfg.package ];

        assertions = [
          {
            assertion = cfg.fhs -> config.security.allowUserNamespaces;
            message = ''
              programs.codex-desktop.fhs runs the app in a bubblewrap
              namespace, which needs security.allowUserNamespaces.
            '';
          }
        ];

        programs.codex-desktop.codex.settings = {
          check_for_update_on_startup = lib.mkDefault false;
          features.daemon_auto_start = lib.mkDefault false;
        };

        environment.etc."codex/config.toml" = lib.mkIf (cfg.codex.settings != { }) {
          source = toml.generate "codex-config.toml" cfg.codex.settings;
        };

        # Chromium keeps the key it encrypts cookies and tokens with in the
        # Secret Service. Plasma has its own in KWallet; elsewhere, unless
        # the configuration says otherwise, GNOME Keyring provides one.
        services.gnome.gnome-keyring.enable = lib.mkIf (!plasma) (lib.mkDefault true);
      }

      (lib.mkIf cfg.codex.enable {
        environment.systemPackages = [ cfg.codex.package ];
      })

      (lib.mkIf cfg.nativeComputerUse.enable {
        environment.systemPackages = [
          (self.packages.${system}.codex-desktop-native.override { codex-desktop = cfg.package; })
        ];
      })

      (lib.mkIf cfg.nativeWayland {
        environment.sessionVariables.CODEX_DESKTOP_NATIVE_WAYLAND = "1";
      })

      (lib.mkIf (cfg.remoteControl.users != [ ]) {
        security.tpm2.enable = true;
        users.users = lib.genAttrs cfg.remoteControl.users (_: {
          extraGroups = [ config.security.tpm2.tssGroup ];
        });
      })

      (lib.mkIf cfg.codexMicro.enable {
        services.udev.packages = [ codexMicroRules ];
      })
    ]
  );
}
