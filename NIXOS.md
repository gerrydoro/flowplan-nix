# Flowplan on NixOS

A flake with the Flowplan server as a Nix package, a NixOS module
(`services.flowplan`) and an overlay. The package assembles the Next.js
standalone build like the Docker image does – the traced server, the static
browser files, the public assets and the draw.io editor Flowplan ships – and
the module runs it as a hardened systemd service.

## Quick start

`flake.nix` of your system:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    flowplan.url = "github:gerrydoro/flowplan-nix";
  };

  outputs = { nixpkgs, flowplan, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        flowplan.nixosModules.default
        # optional: pkgs.flowplan everywhere (e.g. for the helper scripts)
        flowplan.overlays.default
        ./configuration.nix
      ];
    };
  };
}
```

`configuration.nix`:

```nix
{
  services.flowplan = {
    enable = true;
    # The address people type in the browser (sign-in redirects, cookies,
    # passkeys, links):
    appUrl = "https://flowplan.example.org";
    # Behind a reverse proxy (recommended): keep the default 127.0.0.1 and
    # proxy to 127.0.0.1:3000; set FLOWPLAN_TRUSTED_PROXIES to the number
    # of proxies in front.
  };

  # The keys and passwords go into an environment file (agenix, sops-nix,
  # …) – `settings` ends up in the read-only store:
  # sops.secrets."flowplan.env" = { };  # KEY=value lines
  # services.flowplan.environmentFiles = [ config.sops.secrets."flowplan.env".path ];
}
```

Then `nixos-rebuild switch --flake .`. The service creates the data directory
`/var/lib/flowplan`, owns it and starts listening on `127.0.0.1:3000`. The
first account you create on the sign-in page becomes the administrator.

## Configuration

Everything the server knows is an environment variable (`.env.example` in the
repository, full reference at <https://docs.flowplan.org/configuration>).
The module maps them in three ways:

| Option                                                          | Use                                                                                                                                                                                     |
| --------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `host`, `port`, `appUrl`, `dataDir`, `localLogin`, `setupToken` | Typed options the unit needs or that shape the unit.                                                                                                                                    |
| `settings = { … }`                                              | Any other variable, as it is: `SMTP_HOST = "smtp.example.org";`, `FLOWPLAN_WORKERS = 2;`, `OIDC_ISSUER = "…";` … Strings, numbers, booleans and paths. They win over the typed options. |
| `environmentFiles = [ … ]`                                      | Files with `KEY=value` lines for the secrets (keys, passwords, tokens) – they never enter the store.                                                                                    |

`HOSTNAME`, `PORT`, `FLOWPLAN_DATA_DIR` and `HOME` are set by the module's
own options and cannot be overridden through `settings`.

Other options: `user`/`group` (a system account is created), `openFirewall`,
`after` (e.g. a PostgreSQL unit), `postgresqlClient` (puts `pg_dump`,
`pg_restore` and `psql` on the service's PATH – needed for backups of an
instance on PostgreSQL, as the Docker image ships them).

### Litestream (continuous SQLite replication to S3)

As the Docker image does with `S3_BUCKET`, the module can restore the
database from S3-compatible storage at start and replicate every change:

```nix
services.flowplan = {
  enable = true;
  litestream = {
    enable = true;
    bucket = "flowplan";
    region = "eu-central-1";       # or `endpoint` for MinIO, Garage, …
  };
  # The keys belong in the environment file:
  # S3_ACCESS_KEY_ID=…
  # S3_SECRET_ACCESS_KEY=…
};
```

The unit then runs `litestream restore` (when the bucket holds a database
and the local one does not exist yet) before `litestream replicate -exec`
wraps the server, so the app's last writes are replicated on shutdown. The
config template ships with the package and expands its values from the
service's environment – no secret is in the store.

### PostgreSQL

Set `DATABASE_URL` (in `settings` or the environment file) to run on
PostgreSQL ≥ 16 instead of SQLite; add the database unit to `after`. For
backups of such an instance, set `postgresqlClient = true`.

## The package

- `nix build github:gerrydoro/flowplan-nix` – the server, `result/bin/flowplan`.
- `nix run github:gerrydoro/flowplan-nix` – build and run it (environment:
  `FLOWPLAN_DATA_DIR`, `APP_URL`, … as usual).
- The overlay adds `pkgs.flowplan`.

The app directory inside the package (`result/lib/flowplan`) holds what the
Docker image ships next to the app, for the maintenance tasks of the docs:

| Task                                                               | Command                                                                              |
| ------------------------------------------------------------------ | ------------------------------------------------------------------------------------ |
| SQLite ↔ PostgreSQL migration                                      | `node result/lib/flowplan/scripts/db-migrate.mjs`                                    |
| Apply the database schema (e.g. before starting several instances) | `node result/lib/flowplan/scripts/db-schema.mjs`                                     |
| Rebuild the search index                                           | `node result/lib/flowplan/scripts/db-search-rebuild.mjs`                             |
| Instance move without the web interface                            | `node result/lib/flowplan/move.mjs --from <old instance> --token <move token>`       |
| Emergency decryption of encrypted backups                          | `node result/lib/flowplan/decrypt.mjs`                                               |
| Several processes behind the one port                              | `FLOWPLAN_PROCESSES=… node result/lib/flowplan/processes.mjs` instead of `server.js` |

The data directory (`FLOWPLAN_DATA_DIR`) holds the SQLite database, uploads
and keys; the service runs as its owner.

## Development

`nix develop` gives the app's toolchain (Node.js, Prettier); then
`npm ci`, `node scripts/drawio-fetch.mjs` (the draw.io editor, not in git)
and `npm run dev` as usual.

## Maintenance

- **Dependency updates:** change `package-lock.json` upstream, then update
  `npmDepsHash` in `package.nix`:
  `nix build github:NixOS/nixpkgs/nixos-26.11#prefetch-npm-deps` and run
  `result/bin/prefetch-npm-deps package-lock.json` – or let the build fail
  and copy the hash it prints.
- **draw.io updates:** `scripts/drawio.json` pins the release; mirror its
  SHA-256 into the `drawioWar` fetch in `package.nix`.
- `nix flake check` evaluates the module against a full NixOS configuration
  (both the minimal and the fully wired setup) without building the package;
  `nix flake check --no-build` skips everything that needs a builder.
