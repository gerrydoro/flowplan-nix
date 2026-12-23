# The Flowplan server as a Nix package: the Next.js standalone build
# (next.config.ts sets output: "standalone"), assembled like the Dockerfile's
# runtime stage – the traced server, the static browser files, the public
# assets and the draw.io editor Flowplan ships – plus a `flowplan` wrapper
# that starts `node server.js` from the app directory.
{
  lib,
  buildNpmPackage,
  fetchurl,
  nodejs,
  makeWrapper,
}:
let
  pkg = buildNpmPackage rec {
    pname = "flowplan";
    # Taken from package.json so the two never drift apart.
    version = (builtins.fromJSON (builtins.readFile ./package.json)).version;

    # The flake's copy of the repository (gitignored files such as node_modules,
    # data/ and vendor/ are not in it); the differences below keep a direct
    # evaluation of this file outside a flake from picking up build leftovers.
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.difference (lib.fileset.fileFilter (_: true) ./.) (
        lib.fileset.unions (
          map lib.fileset.maybeMissing [
            ./.git
            ./node_modules
            ./.next
            ./data
            ./result
            ./vendor
            ./playwright-report
            ./test-results
            ./test-results-e2ee
            ./gallery-out
          ]
        )
      );
    };

    npmDepsHash = "sha256-fgTmw8PkB5HfCbm9FARYs7DIrWFZwbEBiG+WDFbhWt0=";

    # The type check runs in CI and the dev shell (npm run typecheck); the image
    # build skips it the same way (FLOWPLAN_SKIP_TYPECHECK in the Dockerfile).
    env.FLOWPLAN_SKIP_TYPECHECK = "1";
    env.NEXT_TELEMETRY_DISABLED = "1";

    nativeBuildInputs = [
      nodejs
      makeWrapper
    ];

    # The draw.io editor Flowplan ships (#454): the web app of the pinned
    # jgraph/drawio release (scripts/drawio.json, Apache-2.0), checked against
    # its SHA-256 and pruned to what the embed mode needs by the repository's
    # own script – the same bytes the Docker image serves under /drawio/.
    drawioWar = fetchurl {
      url = "https://github.com/jgraph/drawio/releases/download/v32.6.9/draw.war";
      hash = "sha256-Ma/IK3kgxAnQWR9hJsy2w3fXgA5/EasyT4i98eQknOc=";
    };

    installPhase = ''
      runHook preInstall

      local app=$out/lib/flowplan
      mkdir -p "$app"

      # The Next.js standalone server: server.js, the traced node_modules
      # (including the serverExternalPackages) and the server chunks; the
      # release notes travel with it (next.config.ts traces them in).
      cp -r .next/standalone/. "$app/"
      cp -r .next/static "$app/.next/static"
      cp -r public "$app/public"

      # The shipped draw.io, through the repository's own fetch script: pinned
      # SHA-256, pruned to embed mode, marker and licence included. The app
      # reads it from vendor/drawio next to server.js (lib/drawio-bundle.ts;
      # FLOWPLAN_DRAWIO_DIR overrides).
      node scripts/drawio-fetch.mjs --archive ${lib.escapeShellArg drawioWar} "$app/vendor/drawio"

      # The Litestream config template (docker/litestream.yml): its ''${VAR} are
      # the service's environment, so no secret is in the store. The NixOS
      # module runs `litestream replicate -config` with it.
      install -Dm644 docker/litestream.yml "$app/litestream.yml"

      # The helper scripts the Docker image ships next to the app: the request
      # timeout for uploads of several gigabytes, the multi-process supervisor
      # (FLOWPLAN_PROCESSES), emergency decryption of backups, the instance
      # move, the database migration tools and the Litestream replica reset.
      install -Dm644 docker/request-timeout.mjs "$app/request-timeout.mjs"
      install -Dm644 scripts/processes.mjs "$app/processes.mjs"
      install -Dm644 scripts/decrypt.mjs "$app/decrypt.mjs"
      install -Dm644 scripts/move.mjs "$app/move.mjs"
      install -Dm644 scripts/db-migrate.mjs "$app/scripts/db-migrate.mjs"
      install -Dm644 scripts/db-search-rebuild.mjs "$app/scripts/db-search-rebuild.mjs"
      install -Dm644 scripts/db-schema.mjs "$app/scripts/db-schema.mjs"
      install -Dm644 scripts/litestream-replica-reset.mjs "$app/scripts/litestream-replica-reset.mjs"
      install -Dm644 lib/instance-move-pull.ts "$app/lib/instance-move-pull.ts"
      install -Dm644 lib/db-driver/pg-ddl.mjs "$app/lib/db-driver/pg-ddl.mjs"
      install -Dm644 lib/db-driver/postgres-schema.json "$app/lib/db-driver/postgres-schema.json"
      # aws4fetch: the Litestream replica reset signs its requests with it
      # (scripts/litestream-replica-reset.mjs), and the standalone trace does
      # not follow that script.
      cp -r node_modules/aws4fetch "$app/node_modules/aws4fetch"

      # Next.js keeps caches below .next; the NixOS module bind-mounts a
      # transient one over it (the store itself is read-only).
      mkdir -p "$app/.next/cache"

      runHook postInstall
    '';

    postInstall = ''
      # bin/flowplan: the server from the app directory, where server.js
      # resolves .next and node_modules next to itself. NODE_ENV, the
      # allocator setting (MALLOC_ARENA_MAX, as in the Docker image) and the
      # port/host match the image's runtime environment; the module sets
      # HOSTNAME/PORT/FLOWPLAN_DATA_DIR as environment of the service.
      makeWrapper ${lib.getExe nodejs} $out/bin/flowplan \
        --add-flags "$out/lib/flowplan/server.js" \
        --chdir "$out/lib/flowplan" \
        --set-default NODE_ENV production \
        --set-default MALLOC_ARENA_MAX 2
    '';

    meta = with lib; {
      description = "Documents, databases, whiteboards and a daily journal for teams – self-hosted";
      homepage = "https://flowplan.org";
      changelog = "https://github.com/yannicschuller/flowplan/blob/main/CHANGELOG.md";
      license = licenses.agpl3Only;
      mainProgram = "flowplan";
      platforms = platforms.linux;
    };
  };
in
pkg
// {
  # Where server.js, vendor/drawio and the helper scripts live inside the
  # package; the NixOS module reads it to sit next to the server. This is
  # the package's own store path – not `placeholder "out"`: that marker
  # only resolves inside the derivation's build inputs; read from a
  # passthru attribute it stays a marker, and the systemd unit that writes
  # it into its file gets it substituted with the unit's own store path,
  # which holds no app.
  passthru = pkg.passthru // {
    appDir = "${pkg.outPath}/lib/flowplan";
  };
}
