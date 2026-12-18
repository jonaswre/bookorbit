{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkIf mkOption types;
  cfg = config.services.bookorbit;
  admin = cfg.initialAdmin;
  libraries = lib.attrValues cfg.libraries;
  folders = lib.concatMap (library: library.folders) libraries;
  text =
    min: max:
    types.addCheck types.nonEmptyStr (
      value:
      builtins.stringLength value >= min
      && builtins.stringLength value <= max
      && lib.trim value == value
      && builtins.match ".*[[:cntrl:]].*" value == null
    );
  optional =
    type: description:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
  file = optional (
    types.addCheck types.externalPath (
      path:
      !lib.path.hasPrefix (/. + builtins.storeDir) (/. + path)
      && builtins.match ".*[[:cntrl:]].*" path == null
    )
  );
  formats = types.listOf (
    types.enum [
      "epub"
      "kepub"
      "pdf"
      "cbz"
      "cbr"
      "cb7"
      "mobi"
      "azw3"
      "azw"
      "fb2"
      "djvu"
      "m4b"
      "mp3"
      "m4a"
      "opus"
      "ogg"
      "flac"
    ]
  );
  fileFormats = [
    "Epub"
    "Fb2"
    "Pdf"
    "Cbx"
    "Kindle"
    "Audio"
    "ReadAlong"
  ];
  writeOptions = lib.mergeAttrsList (
    map (format: {
      "fileWrite${format}Enabled" = optional types.bool "Enable metadata writes for ${format} files.";
      "fileWrite${format}MaxFileSizeMb" =
        optional (types.ints.between 1 10000) "Maximum ${format} file size in MB for metadata writes.";
    }) fileFormats
  );
  regexRule = types.submodule {
    options = {
      pattern = mkOption {
        type = types.addCheck types.nonEmptyStr (value: builtins.stringLength value <= 2048);
        description = "Path matching expression with named metadata groups.";
      };
      flags = mkOption {
        type = types.enum [
          ""
          "i"
          "u"
          "iu"
          "ui"
        ];
        default = "";
        description = "Case-insensitive or Unicode matching flags.";
      };
    };
  };
  libraryType = types.submodule (
    { name, ... }: {
      options = writeOptions // {
        name = mkOption {
          type = text 1 255;
          default = name;
          description = "BookOrbit library name. Defaults to the attribute name.";
        };
        folders = mkOption {
          type = types.nonEmptyListOf types.externalPath;
          description = "Host directories to scan, automatically included in libraryPaths.";
        };
        icon = mkOption {
          type = text 1 100;
          default = "folder";
          description = "BookOrbit library icon.";
        };
        readOnly = lib.mkEnableOption "read-only access in BookOrbit and the service sandbox";
        watch = lib.mkEnableOption "filesystem watching for this library";
        autoScanCronExpression = optional (types.strMatching "[^ ]+( +[^ ]+){4}") "Five-field cron schedule for library scans.";
        organizationMode = optional (types.enum [
          "book_per_file"
          "book_per_folder"
        ]) "How files are grouped into books.";
        addedAtSource = optional (types.enum [
          "imported"
          "file_modified"
          "file_created"
        ]) "Source of the date added.";
        coverAspectRatio = optional (types.enum [
          "2/3"
          "1/1"
        ]) "Displayed cover aspect ratio.";
        displayOrder = optional types.ints.unsigned "Library display order.";
        allowedFormats = optional formats "Formats to include when scanning this library.";
        formatPriority = optional formats "Preferred order for multiple formats of the same book.";
        metadataPrecedence = optional (types.listOf (
          types.enum [
            "folderStructure"
            "embedded"
            "nfoFile"
            "opfFile"
            "sidecar"
            "regex"
          ]
        )) "Priority of metadata sources during scans.";
        regexMetadata = optional (types.submodule {
          options = {
            rules = mkOption {
              type = types.addCheck (types.nonEmptyListOf regexRule) (rules: lib.length rules <= 20);
              description = "Ordered path matching rules.";
            };
            preset = optional (types.enum [
              "folder_series"
              "magazines"
            ]) "Built-in path matching preset.";
          };
        }) "Metadata extraction from paths.";
        readingThreshold = optional (types.numbers.between 0.05 5) "Minimum reading progress to mark a book as started.";
        markAsFinishedPercentComplete = optional (types.numbers.between 90 100) "Reading progress percentage to mark a book as finished.";
        excludePatterns = optional (types.listOf types.nonEmptyStr) "File patterns excluded from scans.";
        fileNamingPattern = optional (text 1 500) "Naming pattern for uploads.";
        fileWriteEnabled = optional types.bool "Enable writing metadata to files.";
        fileWriteWriteCover = optional types.bool "Include covers when writing metadata.";
        fileWriteAllFiles = optional types.bool "Apply writes to every content file.";
        fileRenameEnabled = optional types.bool "Enable automatic renames.";
      };
    }
  );

  manifest = pkgs.writeText "bookorbit-provision.json" (
    builtins.toJSON {
      inherit (cfg) user;
      admin = removeAttrs admin [ "passwordFile" ];
      libraries = map (lib.filterAttrsRecursive (_: value: value != null)) libraries;
    }
  );

  generatedDir = "/var/lib/bookorbit-secrets";
  defaults = {
    JWT_SECRET = "jwt-secret";
    SETUP_BOOTSTRAP_TOKEN = "setup-token";
  };
  databaseFiles = {
    DATABASE_URL = cfg.database.urlFile;
    PGPASSWORD = cfg.database.passwordFile;
  };
  serverFiles = databaseFiles // {
    JWT_SECRET = cfg.jwtSecretFile;
    SETUP_BOOTSTRAP_TOKEN = cfg.setupBootstrapTokenFile;
    EMAIL_ENCRYPTION_KEY = cfg.emailEncryptionKeyFile;
    BOOK_REQUEST_ENCRYPTION_KEY = cfg.bookRequestEncryptionKeyFile;
    AI_ENCRYPTION_KEY = cfg.aiEncryptionKeyFile;
    MIGRATION_ENCRYPTION_KEY = cfg.migrationEncryptionKeyFile;
    READ_ALOUD_WORKER_TOKEN = cfg.readAloudWorkerTokenFile;
    GITHUB_RELEASES_TOKEN = cfg.githubReleasesTokenFile;
  };
  generate = lib.filterAttrs (
    key: _: serverFiles.${key} == null && !(builtins.hasAttr key cfg.environment)
  ) defaults;
  generated = lib.mapAttrs (_: name: "${generatedDir}/${name}") generate;
  generateAdmin = admin != null && admin.passwordFile == null;
  names = lib.attrValues generate ++ lib.optional generateAdmin "admin-password";
  adminPassword = if generateAdmin then "${generatedDir}/admin-password" else admin.passwordFile;
  provisionFiles.SETUP_BOOTSTRAP_TOKEN =
    generated.SETUP_BOOTSTRAP_TOKEN or cfg.setupBootstrapTokenFile;

  # PID 1 reads even root-only files. Only credential identifiers enter the wrapper.
  withCredentials =
    name: files: command:
    let
      inputs = lib.filterAttrs (_: path: path != null) files;
      load = key: ''
        export ${key}_FILE="$CREDENTIALS_DIRECTORY/${key}"
        file_env ${key}
      '';
      script = pkgs.writeShellScript name ''
        set -e
        . ${../server/file-env.sh}
        ${lib.concatMapStringsSep "\n" (
          key:
          if builtins.hasAttr key generated then
            ''
              if [ -z "${"$" + key}" ]; then
                ${load key}
              fi
            ''
          else
            load key
        ) (lib.attrNames inputs)}
        exec ${command}
      '';
    in
    {
      after = lib.optional (names != [ ]) "bookorbit-secrets.service";
      requires = lib.optional (names != [ ]) "bookorbit-secrets.service";
      serviceConfig = {
        LoadCredential = lib.mapAttrsToList (
          key: path: "${key}:${lib.replaceStrings [ "%" ] [ "%%" ] path}"
        ) inputs;
        ExecStart = lib.mkForce script;
      };
    };
in
{
  options.services.bookorbit = {
    initialAdmin = optional (types.submodule (
      { config, ... }: {
        options = {
          username = mkOption {
            type = text 3 100;
            default = "admin";
            description = "Username of the first administrator.";
          };
          name = mkOption {
            type = text 1 255;
            default = config.username;
            defaultText = lib.literalExpression "initialAdmin.username";
            description = "Display name of the first administrator.";
          };
          email = mkOption {
            type = types.strMatching "[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+";
            description = "Email address of the first administrator.";
          };
          passwordFile = file "Initial password. A missing option generates a persistent random password.";
        };
      }
    )) "Initialize a fresh database through the first-run API. Omit for browser setup.";

    libraries = mkOption {
      type = types.attrsOf libraryType;
      default = { };
      description = "Libraries to create during unattended setup. Existing libraries are preserved.";
    };

    jwtSecretFile = file "Persistent signing secret. Generated when absent.";
    setupBootstrapTokenFile = file "First-run setup token. Generated when absent.";
    database.urlFile = file "Full PostgreSQL URL including credentials, for an external database.";
    database.passwordFile = file "PostgreSQL password for the configured external host.";
    emailEncryptionKeyFile = file "Hex-encoded 32-byte email encryption key.";
    bookRequestEncryptionKeyFile = file "Hex-encoded 32-byte book request encryption key.";
    aiEncryptionKeyFile = file "Hex-encoded 32-byte AI encryption key.";
    migrationEncryptionKeyFile = file "Hex-encoded 32-byte migration encryption key.";
    readAloudWorkerTokenFile = file "Shared bearer token for the read-aloud worker.";
    githubReleasesTokenFile = file "GitHub token for release queries.";
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = libraries == [ ] || admin != null;
        message = "Set services.bookorbit.initialAdmin to provision libraries.";
      }
      {
        assertion = admin == null || cfg.settings.disableLocalAuth != true;
        message = "BookOrbit first-run setup requires local authentication.";
      }
      {
        assertion = lib.allUnique (map (library: lib.toLower library.name) libraries);
        message = "BookOrbit library names must be unique ignoring case.";
      }
      {
        assertion =
          lib.allUnique folders
          && lib.all (
            path: lib.all (other: path == other || !lib.path.hasPrefix (/. + path) (/. + other)) folders
          ) folders;
        message = "BookOrbit libraries require distinct, non-overlapping folders.";
      }
      {
        assertion =
          cfg.database.urlFile == null
          || (!cfg.createDatabaseLocally && cfg.database.host == null && cfg.database.passwordFile == null);
        message = "Use services.bookorbit.database.urlFile on its own for an external connection.";
      }
      {
        assertion = cfg.database.passwordFile == null || !cfg.createDatabaseLocally;
        message = "BookOrbit database.passwordFile requires external PostgreSQL.";
      }
      {
        assertion =
          cfg.settings.readAloudWorkerUrl == null
          || cfg.readAloudWorkerTokenFile != null
          || cfg.environmentFile != null
          || cfg.environment ? READ_ALOUD_WORKER_TOKEN;
        message = "Configure services.bookorbit.readAloudWorkerTokenFile or provide READ_ALOUD_WORKER_TOKEN in environmentFile.";
      }
    ];
    services.bookorbit = {
      createDatabaseLocally = mkIf (cfg.database.urlFile != null) (lib.mkDefault false);
      libraryPaths = lib.concatMap (
        library:
        map (path: {
          inherit path;
          inherit (library) readOnly;
        }) library.folders
      ) libraries;
    };
    systemd.services = {
      bookorbit-secrets = mkIf (names != [ ]) {
        description = "Prepare persistent BookOrbit credentials";
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          StateDirectory = "bookorbit-secrets";
          StateDirectoryMode = "0700";
          UMask = "0077";
          ExecStart = "${pkgs.python3}/bin/python3 ${../setup.py} --generate --directory ${generatedDir} --only ${lib.concatStringsSep " " names}";
        };
      };
      bookorbit = withCredentials "bookorbit-start" (serverFiles // generated) (lib.getExe cfg.package);
      bookorbit-migrate = mkIf (cfg.database.passwordFile != null || cfg.database.urlFile != null) (
        withCredentials "bookorbit-migrate" databaseFiles (lib.getExe' cfg.package "bookorbit-migrate")
      );
      bookorbit-provision = mkIf (admin != null) (
        lib.mkMerge [
          (withCredentials "bookorbit-provision" provisionFiles
            "${pkgs.python3}/bin/python3 ${./provision.py} ${manifest}"
          )
          {
            description = "Initialize BookOrbit administrator and libraries";
            wantedBy = [ "bookorbit.service" ];
            bindsTo = [ "bookorbit.service" ];
            after = [ "bookorbit.service" ];
            partOf = [ "bookorbit.service" ];
            environment = {
              HOST = cfg.environment.HOST or "0.0.0.0";
              PORT = toString cfg.environment.PORT;
            }
            // lib.optionalAttrs (cfg.environment ? SETUP_BOOTSTRAP_TOKEN) {
              inherit (cfg.environment) SETUP_BOOTSTRAP_TOKEN;
            };
            serviceConfig = {
              Type = "oneshot";
              DynamicUser = true;
              StateDirectory = "bookorbit-provision";
              StateDirectoryMode = "0700";
              EnvironmentFile = cfg.environmentFile;
              LoadCredential = [ "admin-password:${lib.replaceStrings [ "%" ] [ "%%" ] adminPassword}" ];
              UMask = "0077";
              RemainAfterExit = true;
              TimeoutStartSec = "15min";
            };
          }
        ]
      );
    };
  };
}
