# Flowplan – documents, databases, whiteboards and a daily journal for
# teams, self-hosted. Flake: the server package, the NixOS module
# (services.flowplan), an overlay and a dev shell.
#
#   nix run github:gerrydoro/flowplan-nix            # build the package
#   nixos-rebuild switch --flake .                   # with the module below
#
# configuration.nix:
#   inputs.flowplan.url = "github:gerrydoro/flowplan-nix";
#   # in nixosConfigurations.<name>:
#   modules = [
#     inputs.flowplan.nixosModules.default
#     {
#       services.flowplan = {
#         enable = true;
#         appUrl = "https://flowplan.example.org";
#       };
#     }
#   ];
{
  description = "Flowplan – self-hosted documents, databases, whiteboards and a daily journal for teams";

  # The same branch as the supported NixOS release this module is developed
  # against; the flake lock pins the exact revision.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems f;
      pkgsFor = system: import nixpkgs { inherit system; };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.callPackage ./package.nix { };
        }
      );

      overlays.default = final: prev: {
        flowplan = final.callPackage ./package.nix { };
      };

      nixosModules = {
        default = ./nixos-module.nix;
        flowplan = ./nixos-module.nix;
      };

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          # The app's own toolchain (npm ci, npm run dev/build, typecheck).
          default = pkgs.mkShell {
            packages = [
              pkgs.nodejs
              pkgs.prettier
            ];
          };
        }
      );

      # Evaluation of the module against a full NixOS configuration – both
      # the minimal and the fully wired setup. The checks compare the
      # evaluated unit as strings and pass booleans into the builder, so
      # they never build the package (nix flake check --no-build stays
      # fast; the package builds on demand).
      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          lib = nixpkgs.lib;
          eval = modules: (lib.nixosSystem { inherit system modules; }).config;
          minimal = eval [
            ./nixos-module.nix
            { config.services.flowplan.enable = true; }
          ];
          full = eval [
            ./nixos-module.nix
            {
              config.services.flowplan = {
                enable = true;
                host = "0.0.0.0";
                port = 3001;
                appUrl = "https://flowplan.example.org";
                localLogin = true;
                setupToken = "0123456789abcdef";
                openFirewall = true;
                postgresqlClient = true;
                settings = {
                  SMTP_HOST = "smtp.example.org";
                  SESSION_HOURS = 8;
                  FLOWPLAN_WORKERS = 2;
                };
                environmentFiles = [ "/run/secrets/flowplan.env" ];
                litestream = {
                  enable = true;
                  bucket = "flowplan";
                  region = "eu-central-1";
                };
              };
            }
          ];
          unit = cfg: cfg.systemd.services.flowplan.serviceConfig;
          minimalUnit = unit minimal;
          fullUnit = unit full;
          minimalEnv = lib.escapeShellArgs minimalUnit.Environment;
          fullEnv = lib.escapeShellArgs fullUnit.Environment;
          check = name: ok: "${name}:${lib.boolToString ok}";
          minimalResults = [
            (check "minimal-execstart-node" (lib.hasInfix "bin/flowplan" minimalUnit.ExecStart))
            (check "minimal-no-litestream" (!lib.hasInfix "litestream" minimalUnit.ExecStart))
            (check "minimal-statedir" (minimalUnit.StateDirectory == "flowplan"))
            (check "minimal-datadir" (lib.hasInfix "FLOWPLAN_DATA_DIR=/var/lib/flowplan" minimalEnv))
            (check "minimal-appurl" (lib.hasInfix "APP_URL=http://127.0.0.1:3000" minimalEnv))
            (check "minimal-user" (minimalUnit.User == "flowplan"))
            # The unit must point into the package's own store path – not a
            # `placeholder "out"` marker, which a file writer would substitute
            # with its own (empty) output path.
            (check "minimal-appdir" (
              minimalUnit.WorkingDirectory == minimal.services.flowplan.package.outPath + "/lib/flowplan"
            ))
            (check "minimal-bindcache" (
              lib.elem (
                "/run/flowplan-next-cache:" + minimalUnit.WorkingDirectory + "/.next/cache"
              ) minimalUnit.BindPaths
            ))
          ];
          fullResults = [
            (check "full-litestream-exec" (lib.hasInfix "litestream replicate -config" fullUnit.ExecStart))
            (check "full-litestream-restore" (
              lib.hasInfix "litestream restore" (lib.escapeShellArgs fullUnit.ExecStartPre)
            ))
            (check "full-appurl" (lib.hasInfix "APP_URL=https://flowplan.example.org" fullEnv))
            (check "full-locallogin" (lib.hasInfix "FLOWPLAN_LOCAL_LOGIN=true" fullEnv))
            (check "full-setuptoken" (lib.hasInfix "FLOWPLAN_SETUP_TOKEN=0123456789abcdef" fullEnv))
            (check "full-smtp" (lib.hasInfix "SMTP_HOST=smtp.example.org" fullEnv))
            (check "full-workers" (lib.hasInfix "FLOWPLAN_WORKERS=2" fullEnv))
            (check "full-s3bucket" (lib.hasInfix "S3_BUCKET=flowplan" fullEnv))
            (check "full-s3region" (lib.hasInfix "S3_REGION=eu-central-1" fullEnv))
            (check "full-s3endpoint" (lib.hasInfix "S3_ENDPOINT=https://s3.eu-central-1.amazonaws.com" fullEnv))
            (check "full-flowplan-db" (lib.hasInfix "FLOWPLAN_DB=/var/lib/flowplan/flowplan.sqlite" fullEnv))
            (check "full-envfiles" (
              lib.hasInfix "/run/secrets/flowplan.env" (lib.escapeShellArgs fullUnit.EnvironmentFiles)
            ))
            (check "full-firewall" (lib.elem 3001 full.networking.firewall.allowedTCPPorts))
            (check "full-pgclient" (lib.hasInfix "postgresql" (lib.escapeShellArgs fullUnit.Path)))
            (check "full-user" (fullUnit.User == "flowplan"))
            (check "full-appdir" (
              fullUnit.WorkingDirectory == full.services.flowplan.package.outPath + "/lib/flowplan"
            ))
            (check "full-litestream-config-path" (
              lib.hasInfix (builtins.unsafeDiscardStringContext (
                fullUnit.WorkingDirectory + "/litestream.yml"
              )) fullUnit.ExecStart
            ))
          ];
          # The report of every check, one per line; the derivation fails on
          # the first ":false".
          report = results: ''
            report="${lib.concatStringsSep "\n" results}"
            echo "$report"
            ! grep -q ":false" <<<"$report"
            touch $out
          '';
        in
        {
          module-minimal = pkgs.runCommand "flowplan-module-minimal" { } (report minimalResults);
          module-full = pkgs.runCommand "flowplan-module-full" { } (report fullResults);
        }
      );
    };
}
