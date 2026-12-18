# BookOrbit on NixOS

The BookOrbit flake extends the `services.bookorbit` module included in NixOS 26.11 or newer. A single system rebuild can provision PostgreSQL, generate persistent secrets, create the first administrator and start scanning the declared libraries.

## Install

Add BookOrbit to your system flake. Point the input at a checkout containing this flake.

```nix
inputs.bookorbit.url = "git+file:///absolute/path/to/bookorbit";
```

For a remote deployment use `github:OWNER/bookorbit/REF`, choosing a branch or tag that includes `flake.nix`. Include `bookorbit` in the arguments to your flake's `outputs` and add `bookorbit.nixosModules.default` to your host's module list.

```nix
modules = [
  bookorbit.nixosModules.default
  ./configuration.nix
];
```

## Unattended installation

In `configuration.nix`, choose your public URL, administrator email and library directories. This example uses a local reverse proxy and generates the initial credentials on the host.

```nix
{
  services.bookorbit = {
    enable = true;
    database.createLocally = true;
    initialAdmin = {
      username = "admin";
      name = "Administrator";
      email = "admin@example.org";
    };
    libraries = {
      Books = {
        folders = [ "/srv/books/ebooks" ];
        organizationMode = "book_per_file";
        watch = true;
      };
      Audiobooks = {
        folders = [ "/srv/books/audio" ];
        coverAspectRatio = "1/1";
        autoScanCronExpression = "0 2 * * *";
      };
    };
    settings = {
      host = "127.0.0.1";
      port = 3000;
      appUrl = "https://books.example.org";
      trustProxy = "127.0.0.1";
      logLevel = "info";
    };
  };
}
```

Run these commands from the system flake directory.

```sh
sudo nixos-rebuild switch --flake .#your-host
systemctl status bookorbit.service bookorbit-provision.service
curl --fail http://127.0.0.1:3000/api/v1/health
```

Sign in at the public URL as `admin`. Retrieve the generated initial password privately on the host from `/var/lib/bookorbit-secrets/admin-password`. You can change it in BookOrbit. The module preserves password changes on subsequent deployments.

The migration unit runs before the server. The provisioning unit waits for the local API, creates the administrator through the first-run endpoint and creates libraries with that account. It signs out after setup. To inspect startup, use `journalctl -b -u bookorbit-secrets -u bookorbit-migrate -u bookorbit -u bookorbit-provision`.

For browser setup, omit `initialAdmin` and `libraries`. Open the public URL and use the bootstrap token. An installation that already has users when provisioning is first enabled keeps its accounts and libraries. Local password authentication must be enabled for first-run provisioning.

## Credentials

NixOS generates a signing secret and bootstrap token as needed in `/var/lib/bookorbit-secrets/`. Each generated file persists across restarts. To supply values from a secret manager, use absolute runtime filenames as quoted strings. Systemd reads the files at service startup.

```nix
services.bookorbit = {
  jwtSecretFile = "/run/secrets/bookorbit-jwt";
  setupBootstrapTokenFile = "/run/secrets/bookorbit-setup";
  initialAdmin.passwordFile = "/run/secrets/bookorbit-admin";
};
```

| Option                                                                                                        | File contents                                                                                |
| ------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| `jwtSecretFile`                                                                                               | Persistent signing secret of at least 16 characters. Generated filename is `jwt-secret`.     |
| `setupBootstrapTokenFile`                                                                                     | First-run HTTP header token, required at every startup. Generated filename is `setup-token`. |
| `initialAdmin.passwordFile`                                                                                   | Initial password with 8 to 1024 characters including uppercase, lowercase and a digit.       |
| `database.passwordFile`, `database.urlFile`                                                                   | PostgreSQL password or a complete connection URL.                                            |
| `emailEncryptionKeyFile`, `migrationEncryptionKeyFile`, `bookRequestEncryptionKeyFile`, `aiEncryptionKeyFile` | Separate 32-byte keys encoded as 64 hex characters.                                          |
| `readAloudWorkerTokenFile`, `githubReleasesTokenFile`                                                         | Shared worker token of at least 16 characters or a GitHub token for release queries.         |

The existing `environmentFile` option also accepts a systemd environment file, including `JWT_SECRET`, `SETUP_BOOTSTRAP_TOKEN` and other secrets. Use one source per key. Explicit environment values take precedence over generated defaults. Keep secret values outside the Nix store.

To prepare the three first-run files separately for a secret manager, run `python3 setup.py` from the BookOrbit checkout. Press Enter to generate missing values or keep existing ones. The helper uses the ignored `local/bookorbit-secrets/` directory. Run `python3 setup.py --check` for read-only validation or `python3 setup.py --generate` for unattended generation. The NixOS service runs generation automatically.

## PostgreSQL

By default NixOS provisions the local `bookorbit` database and role with socket authentication. For external PostgreSQL, replace `database.createLocally = true;` with the following block inside `services.bookorbit`. Setting `host` turns off local provisioning.

```nix
database = {
  host = "postgres.example.org";
  port = 5432;
  name = "library";
  user = "bookorbit";
  sslMode = "verify-full";
};
```

For password authentication add `database.passwordFile`, or supply `PGPASSWORD` through `environmentFile`. Both migration and server processes use it. For a complete connection URL set `database.urlFile` alone. Existing deployments may use `database.createLocally = false;` with `DATABASE_URL` in the environment file.

Use a dedicated database owned by the application role. Have the database administrator enable `vector`, `uuid-ossp`, `pg_trgm` and `unaccent` in that database before startup. The migrator also creates a function in the `public` schema.

## Library storage

Each attribute under `libraries` names a library. Set `name` for a different display name. Supply one or more distinct, non-overlapping absolute paths in `folders`. The module adds those paths to `libraryPaths`, creates missing writable folders with mode `0750` and leaves existing ownership and permissions intact. The service user needs access to each folder and its parents. The service sandbox hides home directories.

To add an existing read-only archive, declare it with `libraries.Archive = { folders = [ "/srv/books/archive" ]; readOnly = true; };`. This enables read-only protection in BookOrbit and in the systemd sandbox. Keep writable libraries and application data on local storage. [Storage requirements](STORAGE.md)

The [typed library options](../nix/provisioning.nix) also cover icons, display order, format selection, metadata precedence, regex rules, scan schedules, progress thresholds, file naming, renaming and format-specific write limits. They are applied at creation. Use the web interface to edit an existing library or grant access to users.

On later rebuilds the module provisions newly named libraries, preserving existing records and files. Adding a library requires the current administrator password in `initialAdmin.passwordFile` if you have changed the generated password. Keep the original administrator username. The unit records progress in `/var/lib/bookorbit-provision` and can resume after an interruption. If a folder or name conflicts, fix the declaration and rebuild. To retry the current configuration use `sudo systemctl restart bookorbit-provision.service`.

For directories managed on the host with library records created through the browser, use `libraryPaths` directly.

```nix
services.bookorbit.libraryPaths = [
  "/srv/books/ebooks"
  "/srv/books/audiobooks"
  { path = "/srv/books/archive"; readOnly = true; }
];
```

The folder picker starts at the common ancestor, `/srv/books` in this example. It can browse that whole subtree, including sibling folders. Paths on different top-level directories yield `/`. Set `settings.libraryBrowseRoot` explicitly to choose a root containing every declared path.

Read-only directories must already exist. For manually created libraries, also enable **Read-only library** in BookOrbit.

## Application settings

Set these under `services.bookorbit.settings`. The [option declarations](../nix/module.nix) list the supported types and limits. Existing configurations can keep their explicit `package`, `createDatabaseLocally` and `environment` values. When switching to a typed option, remove the corresponding key from `environment`.

| Options                                                                                                                             | Values                                                                                                          |
| ----------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| `host`, `port`, `appUrl`                                                                                                            | Listen IP, TCP port and public HTTP or HTTPS URL. `openFirewall` uses the selected port.                        |
| `trustProxy`                                                                                                                        | Boolean or comma-separated trusted proxy addresses and CIDRs.                                                   |
| `dataDir`, `bookDockPath`, `libraryBrowseRoot`                                                                                      | Absolute directories for persistent data, imports and the folder picker.                                        |
| `logLevel`                                                                                                                          | `fatal`, `error`, `warn`, `info`, `debug` or `trace`.                                                           |
| `disableLocalAuth`, `oidcAllowLocalIssuers`, `swaggerEnabled`                                                                       | Booleans for password sign-in restrictions, local OIDC issuers and Swagger documentation.                       |
| `audioScanReader`                                                                                                                   | `builtin` or `ffprobe`.                                                                                         |
| `readAloudWorkerUrl`, `readAloudMaxOutputBytes`, `readAloudWorkerRequestTimeoutMs`                                                  | Worker endpoint, output and request limits.                                                                     |
| `bulkRunsMaxConcurrent`                                                                                                             | Integer from 1 to 20.                                                                                           |
| `fileWriteMaxConcurrentWrites`, `fileWriteDebounceMs`                                                                               | Positive integers for write concurrency and debounce delay in milliseconds.                                     |
| `clientUrl`, `appVersion`, `extraCaCerts`, `nativeRedirectUri`                                                                      | WebSocket origin (defaults to the app URL), advertised version, PEM trust bundle and native OAuth callback URI. |
| `jwtExpiresIn`, `jwtRefreshExpiresIn`, `authRefreshRotationGraceMs`                                                                 | Token durations such as `15m` and `7d`, and the refresh grace period.                                           |
| `oidcStateTtlSecs`, `oidcDiscoveryCacheTtlSecs`, `oidcJwksCacheTtlSecs`, `oidcClockToleranceSecs`, `oidcTokenExchangeTimeoutMs`     | Positive integers for OIDC timing.                                                                              |
| `djvuMaxConcurrent`, `djvuTimeoutMs`, `djvuMaxSourceBytes`, `djvuCacheBytes`                                                        | DjVu resource limits.                                                                                           |
| `audiolessEpubMaxConcurrentBuilds`, `audiolessEpubMaxSourceEntries`, `audiolessEpubMaxMetadataBytes`, `audiolessEpubMaxOutputBytes` | EPUB conversion limits.                                                                                         |
| `koboCloudscraperPython`, `koreaderPluginPath`, `ffmpegPath`, `ffprobePath`                                                         | Optional path overrides for bundled tools.                                                                      |
| `githubReleasesRepo`, `metadataProviderDirectoryUrl`, `migrationImportRoot`, `coverSlotsBackfillMode`, `cspAllowCloudflareInsights` | Release source, provider catalog, import folder, backfill mode and Cloudflare Insights policy.                  |

The example listens on loopback for a reverse proxy on the same host. Forward WebSocket upgrades and allow uploads large enough for your books. Set `settings.trustProxy` to the trusted proxy address if it supplies forwarded headers.

The package includes the Kobo and KOReader integrations, PDF and DjVu tools, fonts, and FFmpeg. For read-aloud generation, configure a separate [read-aloud worker](READ_ALOUD.md).

## Upgrade

Back up PostgreSQL, the data directory (default `/var/lib/bookorbit`), your library files, persistent secrets and provisioning state together. Include the contents of `/var/lib/bookorbit-secrets` and `/var/lib/bookorbit-provision` when present. In your system flake, run `nix flake update bookorbit`, review the locked revision, then rebuild and check health again. Switching NixOS generations restores the previous binaries. If the schema has changed incompatibly, restore the matching database and data backup before starting the older server.

## Package maintenance

From the BookOrbit checkout on Linux, `nix build` produces `result/bin/bookorbit` and `result/bin/bookorbit-migrate`. The NixOS VM check needs a builder with KVM support. The flake exposes `x86_64-linux` and `aarch64-linux` packages.

```sh
nix build
nix flake check -L
```

After changing workspace dependencies or pnpm patches, refresh the fixed-output dependency hash and repeat the checks. Commit the updated hash with the lockfile change.

```sh
nix run nixpkgs#nix-update -- --flake --version=skip bookorbit
```

The [package derivation](../nix/package.nix) takes `src` and `version` from its caller so a Nixpkgs update can supply a release source and version. The [module extension](../nix/module.nix) reuses the NixOS service units. VM tests exercise the [local installation](../nix/test.nix) and [external PostgreSQL](../nix/test-external-database.nix).
