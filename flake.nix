{
  description = "ChatGPT desktop app (Codex desktop) and the Codex CLI it ships, for NixOS, pinned to OpenAI's signed releases";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  };

  outputs =
    { self, nixpkgs }:
    let
      # OpenAI publishes the Linux app for amd64 and arm64 only, and the CLI's
      # musl builds for the same two.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      forAllSystems = nixpkgs.lib.genAttrs systems;

      # The desktop app is proprietary, so the flake enables unfree for its
      # own outputs. Consumers who take the overlay instead get their own
      # nixpkgs config, and will need allowUnfree set there.
      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          config.allowUnfree = true;
        };

      # codex-desktop is the app in an FHS environment (nix/fhs.nix), so what
      # it downloads and runs finds a standard loader and /usr.
      # codex-desktop-unwrapped is the store-path build inside it. codex is
      # the CLI at the version the desktop app ships; in the overlay it takes
      # the place of nixpkgs' codex.
      overlay = final: prev: {
        codex-desktop-unwrapped = final.callPackage ./package.nix { codex-cli = final.codex; };
        codex-desktop = final.callPackage ./nix/fhs.nix { };
        codex-desktop-native = final.callPackage ./nix/native { };
        codex = final.callPackage ./codex/package.nix { };
      };
    in
    {
      overlays.default = overlay;

      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          codex = pkgs.callPackage ./codex/package.nix { };
          codex-desktop-unwrapped = pkgs.callPackage ./package.nix { codex-cli = codex; };
          codex-desktop = pkgs.callPackage ./nix/fhs.nix { inherit codex-desktop-unwrapped; };
        in
        {
          inherit codex-desktop codex-desktop-unwrapped codex;
          codex-desktop-native = pkgs.callPackage ./nix/native { inherit codex-desktop; };
          default = codex-desktop;
        }
      );

      apps = forAllSystems (system: {
        default = self.apps.${system}.codex-desktop;
        codex-desktop = {
          type = "app";
          program = nixpkgs.lib.getExe self.packages.${system}.codex-desktop;
          meta.description = "Launch the ChatGPT desktop app (Codex desktop)";
        };
        codex = {
          type = "app";
          program = nixpkgs.lib.getExe self.packages.${system}.codex;
          meta.description = "Run the Codex CLI, at the version the desktop app ships";
        };
      });

      nixosModules.default = import ./nix/nixos-module.nix self;

      checks = forAllSystems (
        system:
        import ./nix/checks.nix {
          inherit self nixpkgs system;
          pkgs = pkgsFor system;
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              asar
              cosign
              curl
              dpkg
              gnupg
              jq
              nixfmt
              shellcheck
              zstd
            ];
          };
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt);
    };
}
