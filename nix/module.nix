{ config, lib, ... }:
let
  inherit (lib) mkIf mkOption types;
  cfg = config.services.bookorbit;
  db = cfg.database;
  inherit (cfg) settings;

  optionalSetting =
    type: description:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
  port = types.ints.between 1 65535;
  octet = "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
  ipv4 = types.strMatching "(${octet}\\.){3}${octet}";
  ipv6 = types.addCheck types.str (
    host:
    !lib.hasInfix "/" host && (builtins.tryEval (lib.network.ipv6.fromString host).address).success
  );
  httpUrl = types.strMatching "https?://[^/[:space:]]+(/[^[:space:]]*)?";
  duration = types.strMatching "[1-9][0-9]*[smhd]";
  validProxy =
    value:
    let
      proxy = lib.trim value;
      parts = lib.splitString "/" proxy;
      address = builtins.head parts;
      validPrefix =
        max:
        lib.length parts == 1
        || (
          lib.length parts == 2
          && builtins.match "[0-9]{1,3}" (lib.last parts) != null
          && lib.toIntBase10 (lib.last parts) <= max
        );
    in
    lib.elem proxy [
      "loopback"
      "linklocal"
      "uniquelocal"
    ]
    || (ipv4.check address && validPrefix 32)
    || (ipv6.check address && validPrefix 128);
  proxyList = types.addCheck types.nonEmptyStr (
    value: lib.all validProxy (lib.splitString "," value)
  );
  maxDjvuBytes = types.ints.between 1 (512 * 1024 * 1024);
  directory = types.addCheck types.externalPath (
    path: toString (/. + path) == path && builtins.match ".*[[:cntrl:]].*" path == null
  );
  library = types.submodule {
    options = {
      path = mkOption {
        type = directory;
        description = "Absolute library directory on the host.";
      };
      readOnly = lib.mkEnableOption "a read-only mount of this existing directory inside BookOrbit";
    };
  };

  # BookOrbit checks all library folders against a single browse root.
  paths = map (entry: entry.path) cfg.libraryPaths;
  components = map (lib.splitString "/") paths;
  commonRoot = lib.concatStringsSep "/" (
    lib.foldl' lib.lists.commonPrefix (builtins.head components) (builtins.tail components)
  );
  writablePaths = map (entry: entry.path) (lib.filter (entry: !entry.readOnly) cfg.libraryPaths);
  readOnlyPaths = map (entry: entry.path) (lib.filter (entry: entry.readOnly) cfg.libraryPaths);

  # Mount directives unquote paths, while Environment= and tmpfiles also decode C escapes.
  escapeSpecifiers = lib.replaceStrings [ "%" ] [ "%%" ];
  mountPath = path: builtins.toJSON (escapeSpecifiers path);
  escapeUnit =
    value:
    escapeSpecifiers (
      lib.strings.escapeC [
        " "
        "\t"
        "\n"
        "\r"
        "\\"
        "\""
        "'"
      ] value
    );
  render =
    key: value:
    if key == "PORT" then
      value
    else if builtins.isBool value then
      lib.boolToString value
    else
      escapeUnit (toString value);

  databaseUrl =
    let
      host = if lib.hasInfix ":" db.host then "[${db.host}]" else db.host;
      ssl = lib.optionalString (db.sslMode != null) "?sslmode=${db.sslMode}";
    in
    "postgresql://${lib.escapeURL db.user}@${host}:${toString db.port}/${lib.escapeURL db.name}${ssl}";

  setting = variable: type: description: {
    inherit variable;
    option = optionalSetting type description;
  };
  serverSettings = {
    host = setting "HOST" (types.either ipv4 ipv6) "IPv4 or IPv6 listen address.";
    port = setting "PORT" port "TCP listen port, also used by openFirewall.";
    appUrl = setting "APP_URL" httpUrl "Public HTTP or HTTPS URL used in links and callbacks.";
    nativeRedirectUri =
      setting "NATIVE_REDIRECT_URI" (types.strMatching "[a-zA-Z][a-zA-Z0-9+.-]*:[^[:space:]]+")
        "OAuth callback URI registered by the native app.";
    appVersion = setting "APP_VERSION" types.nonEmptyStr "Application version advertised to clients.";
    clientUrl =
      setting "CLIENT_URL" httpUrl
        "Allowed web client origin. Defaults to the configured appUrl.";
    jwtExpiresIn = setting "JWT_EXPIRES_IN" duration "Access token lifetime, for example 15m.";
    jwtRefreshExpiresIn =
      setting "JWT_REFRESH_EXPIRES_IN" duration
        "Refresh token lifetime, for example 7d.";
    authRefreshRotationGraceMs =
      setting "AUTH_REFRESH_ROTATION_GRACE_MS" types.ints.positive
        "Refresh rotation grace period in milliseconds.";
    dataDir =
      setting "APP_DATA_PATH" directory
        "Persistent application data directory. Defaults to /var/lib/bookorbit.";
    bookDockPath = setting "BOOK_DOCK_PATH" directory "Directory watched by Book Dock for imports.";
    libraryBrowseRoot =
      setting "LIBRARY_BROWSE_ROOT" directory
        "Root of the library folder picker. Defaults to the common ancestor of libraryPaths.";
    trustProxy =
      setting "TRUST_PROXY" (types.either types.bool proxyList)
        "Whether to trust forwarded headers, or a comma-separated list of trusted proxies and CIDRs.";
    logLevel = setting "LOG_LEVEL" (types.enum [
      "fatal"
      "error"
      "warn"
      "info"
      "debug"
      "trace"
    ]) "Server log level.";
    disableLocalAuth =
      setting "DISABLE_LOCAL_AUTH" types.bool
        "Disable password sign-in in favor of OIDC.";
    oidcAllowLocalIssuers =
      setting "OIDC_ALLOW_LOCAL_ISSUERS" types.bool
        "Allow OIDC issuers on local networks.";
    oidcStateTtlSecs =
      setting "OIDC_STATE_TTL_SECS" types.ints.positive
        "OIDC login state lifetime in seconds.";
    oidcDiscoveryCacheTtlSecs =
      setting "OIDC_DISCOVERY_CACHE_TTL_SECS" types.ints.positive
        "OIDC discovery cache lifetime in seconds.";
    oidcJwksCacheTtlSecs =
      setting "OIDC_JWKS_CACHE_TTL_SECS" types.ints.positive
        "OIDC signing key cache lifetime in seconds.";
    oidcClockToleranceSecs =
      setting "OIDC_CLOCK_TOLERANCE_SECS" types.ints.positive
        "OIDC clock skew tolerance in seconds.";
    oidcTokenExchangeTimeoutMs =
      setting "OIDC_TOKEN_EXCHANGE_TIMEOUT_MS" types.ints.positive
        "OIDC token exchange timeout in milliseconds.";
    extraCaCerts =
      setting "NODE_EXTRA_CA_CERTS" types.path
        "Additional PEM CA bundle for outbound TLS.";
    cspAllowCloudflareInsights =
      setting "CSP_ALLOW_CLOUDFLARE_INSIGHTS" types.bool
        "Allow Cloudflare Insights in the content security policy.";
    githubReleasesRepo =
      setting "GITHUB_RELEASES_REPO" (types.strMatching "[^/[:space:]]+/[^/[:space:]]+")
        "Release repository in owner/name form.";
    metadataProviderDirectoryUrl =
      setting "METADATA_PROVIDER_DIRECTORY_URL" (types.strMatching "off|https://[^[:space:]]+")
        "Metadata provider directory URL or off.";
    migrationImportRoot =
      setting "MIGRATION_IMPORT_ROOT" directory
        "Host directory for migration imports.";
    coverSlotsBackfillMode = setting "COVER_SLOTS_BACKFILL_MODE" (types.enum [
      "background"
      "sync"
      "skip"
    ]) "Cover slot backfill strategy.";
    koboCloudscraperPython =
      setting "KOBO_CLOUDSCRAPER_PYTHON" types.path
        "Python interpreter for Kobo metadata.";
    koreaderPluginPath = setting "KOREADER_PLUGIN_PATH" types.path "KOReader plugin source directory.";
    ffmpegPath = setting "FFMPEG_PATH" types.path "FFmpeg executable.";
    ffprobePath = setting "FFPROBE_PATH" types.path "FFprobe executable.";
    swaggerEnabled = setting "SWAGGER_ENABLED" types.bool "Expose the Swagger API documentation.";
    audioScanReader = setting "AUDIO_SCAN_READER" (types.enum [
      "builtin"
      "ffprobe"
    ]) "Reader used to scan audiobook files.";
    readAloudWorkerUrl =
      setting "READ_ALOUD_WORKER_URL" httpUrl
        "Read-aloud worker URL. Supply the token with readAloudWorkerTokenFile or environmentFile.";
    readAloudMaxOutputBytes = setting "READ_ALOUD_MAX_OUTPUT_BYTES" (types.ints.between 1 (
      100 * 1024 * 1024 * 1024
    )) "Maximum read-aloud output in bytes.";
    readAloudWorkerRequestTimeoutMs =
      setting "READ_ALOUD_WORKER_REQUEST_TIMEOUT_MS" (types.ints.between 1 300000)
        "Worker request timeout in milliseconds.";
    djvuMaxConcurrent =
      setting "DJVU_MAX_CONCURRENT" (types.ints.between 1 8)
        "Maximum concurrent DjVu operations.";
    djvuTimeoutMs =
      setting "DJVU_TIMEOUT_MS" (types.ints.between 1 120000)
        "DjVu decoder timeout in milliseconds.";
    djvuMaxSourceBytes =
      setting "DJVU_MAX_SOURCE_BYTES" maxDjvuBytes
        "Maximum DjVu source size in bytes.";
    djvuCacheBytes = setting "DJVU_CACHE_BYTES" maxDjvuBytes "DjVu page cache size in bytes.";
    audiolessEpubMaxConcurrentBuilds =
      setting "AUDIOLESS_EPUB_MAX_CONCURRENT_BUILDS" (types.ints.between 1 32)
        "Maximum concurrent audioless EPUB builds.";
    audiolessEpubMaxSourceEntries =
      setting "AUDIOLESS_EPUB_MAX_SOURCE_ENTRIES" types.ints.positive
        "Maximum entries per source EPUB.";
    audiolessEpubMaxMetadataBytes =
      setting "AUDIOLESS_EPUB_MAX_METADATA_BYTES" types.ints.positive
        "Maximum EPUB metadata size in bytes.";
    audiolessEpubMaxOutputBytes =
      setting "AUDIOLESS_EPUB_MAX_OUTPUT_BYTES" types.ints.positive
        "Maximum audioless EPUB output in bytes.";
    bulkRunsMaxConcurrent =
      setting "BULK_RUNS_MAX_CONCURRENT" (types.ints.between 1 20)
        "Maximum concurrent bulk operations.";
    fileWriteMaxConcurrentWrites =
      setting "FILE_WRITE_MAX_CONCURRENT_WRITES" types.ints.positive
        "Maximum concurrent file writes.";
    fileWriteDebounceMs =
      setting "FILE_WRITE_DEBOUNCE_MS" types.ints.positive
        "Delay in milliseconds before writing metadata.";
  };
  variables =
    lib.mapAttrs' (name: spec: lib.nameValuePair spec.variable settings.${name}) serverSettings
    // {
      DATABASE_URL = if db.host == null then null else databaseUrl;
    };
in
{
  imports = [
    ./provisioning.nix
    (lib.mkAliasOptionModule
      [ "services" "bookorbit" "database" "createLocally" ]
      [ "services" "bookorbit" "createDatabaseLocally" ]
    )
  ];

  options.services.bookorbit = {
    settings = lib.mapAttrs (_: spec: spec.option) serverSettings;

    database = {
      host = optionalSetting (types.either (types.strMatching "[a-zA-Z0-9._-]+") ipv6) ''
        External PostgreSQL host. Setting this defaults database.createLocally to false.
        Set database.passwordFile for password authentication.
      '';
      port = mkOption {
        type = port;
        default = 5432;
        description = "External PostgreSQL port.";
      };
      name = mkOption {
        type = types.nonEmptyStr;
        default = "bookorbit";
        description = "External PostgreSQL database name.";
      };
      user = mkOption {
        type = types.nonEmptyStr;
        default = "bookorbit";
        description = "External PostgreSQL role.";
      };
      sslMode = optionalSetting (types.enum [
        "disable"
        "require"
        "verify-ca"
        "verify-full"
      ]) "PostgreSQL connection SSL mode.";
    };

    libraryPaths = mkOption {
      type = types.listOf (
        types.coercedTo (types.either types.str types.path) (path: { inherit path; }) library
      );
      default = [ ];
      apply = lib.unique;
      example = [
        "/srv/books/ebooks"
        {
          path = "/srv/books/archive";
          readOnly = true;
        }
      ];
      description = ''
        Library directories available to the service. Missing writable directories are
        created for the service user. Read-only directories must already exist.
        Declaring libraries also adds their folders here.
      '';
    };
  };

  config = mkIf cfg.enable {
    services.bookorbit = {
      createDatabaseLocally = mkIf (db.host != null) (lib.mkDefault false);
      environment =
        lib.mapAttrs render (lib.filterAttrs (_: value: value != null) variables)
        // lib.optionalAttrs (settings.appUrl != null && settings.clientUrl == null) {
          CLIENT_URL = lib.mkDefault (escapeUnit settings.appUrl);
        }
        // lib.optionalAttrs (paths != [ ] && settings.libraryBrowseRoot == null) {
          LIBRARY_BROWSE_ROOT = lib.mkDefault (escapeUnit (if commonRoot == "" then "/" else commonRoot));
        };
    };

    assertions = [
      {
        assertion = db.host == null || !cfg.createDatabaseLocally;
        message = "Set services.bookorbit.database.createLocally to false when specifying a database host.";
      }
      {
        assertion =
          db.host != null
          || (db.name == "bookorbit" && db.user == "bookorbit" && db.port == 5432 && db.sslMode == null);
        message = "Set services.bookorbit.database.host to configure an external name, user, port or SSL mode.";
      }
      {
        assertion = lib.allUnique paths;
        message = "Each services.bookorbit.libraryPaths entry must have a unique path.";
      }
      {
        assertion =
          settings.libraryBrowseRoot == null
          || lib.all (path: lib.path.hasPrefix (/. + settings.libraryBrowseRoot) (/. + path)) paths;
        message = "All services.bookorbit.libraryPaths must be under settings.libraryBrowseRoot.";
      }
    ];

    systemd = {
      # The colon prefixes apply ownership and mode only when creating a directory.
      tmpfiles.rules = map (path: "d ${escapeUnit path} :0750 :${cfg.user} :${cfg.group} -") (
        lib.unique (
          writablePaths
          ++ lib.filter (path: path != null) [
            settings.dataDir
            settings.bookDockPath
          ]
        )
      );
      services = {
        bookorbit = {
          unitConfig.RequiresMountsFor = map mountPath paths;
          serviceConfig.ReadOnlyPaths = map mountPath readOnlyPaths;
        };
        bookorbit-migrate = mkIf (!cfg.createDatabaseLocally) {
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
        };
      };
    };
  };
}
