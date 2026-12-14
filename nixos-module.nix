# NixOS module for the Flowplan server: services.flowplan.
#
# The server takes all of its configuration as environment variables (see
# .env.example and https://docs.flowplan.org/configuration); `settings`
# passes them through as they are, a few typed options cover the ones the
# unit itself needs (address, port, data directory) and the ones with
# service-specific logic (Litestream).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.flowplan;

  # The app directory inside the package (server.js, vendor/drawio, …);
  # the package exports it, an overridden package may not.
  appDir = cfg.package.passthru.appDir or "${cfg.package}/lib/flowplan";

  # Litestream replicates the SQLite database to S3 (the Docker image does
  # the same in docker/entrypoint.sh): restore what the bucket holds when
  # the database is not there yet, then run the app under `replicate -exec`.
  # The config template ships with the package and expands its ${VAR}s from
  # this unit's environment – no secret is in the store. The keys (S3_ACCESS_
  # KEY_ID, S3_SECRET_ACCESS_KEY, LITESTREAM_SSE_C_KEY) come from `settings`
  # or `environmentFiles`, like everywhere else.
  litestreamEnabled = cfg.litestream.enable;
  litestreamEnvironment = lib.optionalAttrs litestreamEnabled {
    FLOWPLAN_DB = "${cfg.dataDir}/flowplan.sqlite";
    S3_BUCKET = cfg.litestream.bucket;
    S3_REGION = cfg.litestream.region;
    S3_PREFIX = cfg.litestream.prefix;
    S3_ENDPOINT =
      if cfg.litestream.endpoint != null then
        cfg.litestream.endpoint
      else
        "https://s3.${cfg.litestream.region}.amazonaws.com";
    FLOWPLAN_LITESTREAM_ACTIVE = "1";
    FLOWPLAN_LITESTREAM_SSE_C = if (cfg.settings.LITESTREAM_SSE_C_KEY or "") != "" then "1" else "0";
    # Empty unless set: the config template references it either way.
    LITESTREAM_SSE_C_KEY = cfg.settings.LITESTREAM_SSE_C_KEY or "";
  };

  # Typed options as environment variables; `settings` wins over them.
  typedEnvironment = {
    APP_URL = if cfg.appUrl != null then cfg.appUrl else "http://${cfg.host}:${toString cfg.port}";
  }
  // lib.optionalAttrs (cfg.localLogin != null) {
    FLOWPLAN_LOCAL_LOGIN = lib.boolToString cfg.localLogin;
  }
  // lib.optionalAttrs (cfg.setupToken != null) { FLOWPLAN_SETUP_TOKEN = cfg.setupToken; }
  // litestreamEnvironment;

  # The unit's own variables win over everything: the unit must listen where
  # the firewall and the options say, and the data directory is where the
  # state directory and the writable paths point.
  finalEnvironment =
    typedEnvironment
    // cfg.settings
    // {
      HOSTNAME = cfg.host;
      PORT = toString cfg.port;
      FLOWPLAN_DATA_DIR = cfg.dataDir;
      # The app caches what it unpacks at runtime below HOME (OCR language
      # data); the data directory is writable and persistent.
      HOME = cfg.dataDir;
    };

  # systemd splits Environment= assignments on whitespace: values with
  # spaces, quotes or newlines in them get shell-quoted.
  needsShellQuote =
    s:
    s != ""
    && (
      lib.hasInfix " " s
      || lib.hasInfix "\t" s
      || lib.hasInfix "\n" s
      || lib.hasInfix "'" s
      || lib.hasInfix "\"" s
      || lib.hasInfix "$" s
      || lib.hasInfix "\\" s
      || lib.hasInfix "`" s
    );
  environmentLines = lib.mapAttrsToList (
    name: value:
    let
      s = toString value;
    in
    "${name}=${if needsShellQuote s then lib.escapeShellArg s else s}"
  ) (lib.filterAttrs (_: value: value != null) finalEnvironment);

  # StateDirectory only for a data directory directly under /var/lib (the
  # directory is then created and owned by the service user); elsewhere the
  # administrator provides it.
  stateDirectory =
    if cfg.dataDir == "/var/lib/${lib.baseNameOf cfg.dataDir}" then
      lib.removePrefix "/var/lib/" cfg.dataDir
    else
      null;

  execStart =
    if litestreamEnabled then
      "${pkgs.litestream}/bin/litestream replicate -config ${appDir}/litestream.yml -exec ${cfg.package}/bin/flowplan"
    else
      "${cfg.package}/bin/flowplan";

  execStartPre = lib.optionals litestreamEnabled [
    # What the bucket holds when the database is not there yet; skips (and
    # exits 0) when the database exists or the bucket is empty.
    "${pkgs.litestream}/bin/litestream restore -config ${appDir}/litestream.yml -if-db-not-exists -if-replica-exists ${cfg.dataDir}/flowplan.sqlite"
  ];
in
{
  options.services.flowplan = {
    enable = lib.mkEnableOption "the Flowplan server";

    package = lib.mkOption {
      type = lib.types.package;
      description = ''
        The Flowplan package to run. Defaults to the package this module
        ships with; set it to the flake's package or use the flake's overlay
        (`pkgs.flowplan`) to run a different build.
      '';
      default = lib.callPackageWith pkgs (import ./package.nix) { };
      defaultText = lib.literalExpression "the package shipped with this module";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "flowplan";
      description = "User account the server runs as (created as a system user).";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "flowplan";
      description = "Group the server runs as (created if it does not exist).";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = ''
        Address the server listens on. Keep it at 127.0.0.1 and put a
        reverse proxy in front when the instance should be reachable from
        the network; "0.0.0.0" serves everyone directly.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3000;
      description = "Port the server listens on.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open the firewall for the port.";
    };

    appUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://flowplan.example.org";
      description = ''
        Public address exactly as typed in the browser (scheme, host, port,
        no trailing slash) – used for sign-in redirects, cookies, passkeys
        and links. Defaults to http://<host>:<port>.
      '';
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/flowplan";
      description = ''
        Where the SQLite database, uploads and keys live. A directory
        directly under /var/lib is created and owned by the service user;
        elsewhere the administrator provides it with that ownership.
      '';
    };

    localLogin = lib.mkOption {
      type = lib.types.nullOr lib.types.bool;
      default = null;
      description = ''
        Whether e-mail + password and passkeys may sign in (the first
        account becomes the administrator). Unset: the app's default (yes).
      '';
    };

    setupToken = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Token that makes the first account (and a restore on the setup
        screen) work only via <APP_URL>/register?setup=<token>. Generate
        one with: openssl rand -hex 24.
      '';
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.oneOf [
          lib.types.str
          lib.types.int
          lib.types.float
          lib.types.bool
          lib.types.path
        ]
      );
      default = { };
      example = lib.literalExpression ''
        {
          # Anything from .env.example goes here, as it is:
          OIDC_ISSUER = "https://sso.example.org";
          OIDC_CLIENT_ID = "flowplan";
          SMTP_HOST = "smtp.example.org";
          SMTP_FROM = "flowplan@example.org";
          FLOWPLAN_TRUSTED_PROXIES = 1;
          FLOWPLAN_WORKERS = 2;
          # A file path (e.g. a CA certificate) works, too:
          SMTP_TLS_CA = "/run/secrets/smtp-ca.pem";
        }
      '';
      description = ''
        Environment variables for the server, exactly as in .env.example
        (https://docs.flowplan.org/configuration). They win over the typed
        options below; HOSTNAME, PORT, FLOWPLAN_DATA_DIR and HOME are set
        by the module's own options and cannot be overridden here.
      '';
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = ''
        Files with environment variables (one KEY=value per line), the
        place for the secrets: keys, passwords and tokens belong there
        (agenix, sops-nix, …) rather than in `settings`, which ends up in
        the read-only store.
      '';
      example = lib.literalExpression "[ \"/run/secrets/flowplan.env\" ]";
    };

    after = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "network-online.target" ];
      defaultText = lib.literalExpression "[ \"network-online.target\" ]";
      description = "Systemd targets the service waits for (e.g. add a PostgreSQL unit).";
    };

    postgresqlClient = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Put the PostgreSQL client tools (pg_dump, pg_restore, psql) on the
        service's PATH. An instance on PostgreSQL backs up with pg_dump
        (Admin → Versions and backup); the Docker image ships them the same
        way.
      '';
    };

    litestream = {
      enable = lib.mkEnableOption ''
        continuous replication of the SQLite database to S3-compatible
        storage with Litestream, as the Docker image does with S3_BUCKET:
        a missing database is restored from the bucket at start, then every
        change is replicated. The keys go into `settings` or
        `environmentFiles` (S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY).'';

      bucket = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "The S3 bucket (S3_BUCKET); required when enabled.";
      };

      endpoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "https://nyc3.digitaloceanspaces.com";
        description = ''
          The S3 endpoint (S3_ENDPOINT). Defaults to
          https://s3.<region>.amazonaws.com.
        '';
      };

      region = lib.mkOption {
        type = lib.types.str;
        default = "us-east-1";
        description = "The S3 region (S3_REGION).";
      };

      prefix = lib.mkOption {
        type = lib.types.str;
        default = "flowplan";
        description = "Prefix of the database replica in the bucket (S3_PREFIX).";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    users = {
      users.${cfg.user} = {
        description = "Flowplan server";
        isSystemUser = true;
        group = cfg.group;
        home = cfg.dataDir;
      };
      groups.${cfg.group} = { };
    };

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];

    systemd.services.flowplan = {
      description = "Flowplan server";
      wantedBy = [ "multi-user.target" ];
      after = cfg.after;
      wants = cfg.after;
      serviceConfig = {
        Type = "exec";
        User = cfg.user;
        Group = cfg.group;
        WorkingDirectory = appDir;

        # The state directory is created and owned by the service user when
        # the data directory sits directly under /var/lib.
        StateDirectory = stateDirectory;
        ReadWritePaths = [ cfg.dataDir ];

        Environment = environmentLines;
        EnvironmentFiles = cfg.environmentFiles;

        ExecStartPre = execStartPre;
        ExecStart = execStart;

        Restart = "on-failure";
        RestartSec = 5;

        # Sandboxing (the Docker image runs the app as its own user, too);
        # everything the app writes is below the data directory or in its
        # private /tmp.
        ProtectSystem = lib.mkDefault "strict";
        ProtectHome = lib.mkDefault true;
        PrivateTmp = lib.mkDefault true;
        PrivateDevices = lib.mkDefault true;
        NoNewPrivileges = lib.mkDefault true;
        ProtectKernelTunables = lib.mkDefault true;
        ProtectKernelModules = lib.mkDefault true;
        ProtectControlGroups = lib.mkDefault true;
        RestrictSUIDSGID = lib.mkDefault true;
        LockPersonality = lib.mkDefault true;

        # Next.js keeps a cache below .next (fetch caches, unpacked data);
        # in the store that directory is read-only, so a transient tmpfs of
        # the service stands in for it.
        RuntimeDirectory = "flowplan-next-cache";
        BindPaths = [
          "/run/flowplan-next-cache:${appDir}/.next/cache"
        ];

        # The client tools for backups of an instance on PostgreSQL.
        Path = lib.mkIf cfg.postgresqlClient [ "${pkgs.postgresql}/bin" ];
      };
    };

    assertions = [
      {
        assertion = !litestreamEnabled || cfg.litestream.bucket != null;
        message = "services.flowplan.litestream.bucket must be set when services.flowplan.litestream.enable = true.";
      }
    ];
  };
}
