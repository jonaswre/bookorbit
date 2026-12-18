{
  description = "BookOrbit library server and web client";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      forEachSystem = lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./.npmrc
          ./package.json
          ./pnpm-lock.yaml
          ./pnpm-workspace.yaml
          ./patches
          ./tsconfig.base.json
          ./packages
          ./client
          (lib.fileset.difference ./server ./server/bin)
          ./workers/read-aloud/package.json
          ./koreader-plugin/bookorbit.koplugin
          ./LICENSE
          ./NOTICE
          ./ADDITIONAL_TERMS.md
        ];
      };
    in
    {
      nixosModules.default = self.nixosModules.bookorbit;
      nixosModules.bookorbit =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        {
          imports = [ ./nix/module.nix ];
          config = lib.mkIf config.services.bookorbit.enable {
            services.bookorbit.package =
              lib.mkDefault
                self.packages.${pkgs.stdenv.hostPlatform.system}.bookorbit;
          };
        };

      packages = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          bookorbit = pkgs.callPackage ./nix/package.nix {
            inherit src;
            version = "unstable-${self.shortRev or self.dirtyShortRev or "local"}";
          };
        in
        {
          inherit bookorbit;
          default = bookorbit;
        }
      );

      checks = forEachSystem (
        system:
        let
          inherit (nixpkgs.legacyPackages.${system}.testers) runNixOSTest;
          module = self.nixosModules.bookorbit;
        in
        {
          nixos = runNixOSTest (
            import ./nix/test.nix {
              inherit module;
              inherit (self.packages.${system}) bookorbit;
            }
          );
          externalDatabase = runNixOSTest (import ./nix/test-external-database.nix { inherit module; });
        }
      );
    };
}
