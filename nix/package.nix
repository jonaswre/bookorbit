{
  lib,
  stdenv,
  src,
  version,
  nodejs_26,
  pnpm_12,
  fetchPnpmDeps,
  pnpmConfigHook,
  makeWrapper,
  ffmpeg,
  poppler-utils,
  djvulibre,
  util-linux,
  kepubify,
  makeFontsConf,
  liberation_ttf,
  python3,
}:

let
  nodejs = nodejs_26;
  pnpm = pnpm_12;
  fontsConf = makeFontsConf { fontDirectories = [ liberation_ttf ]; };
  koboPython = python3.withPackages (ps: [ (ps.callPackage ./cloudscraper-enhanced.nix { }) ]);
  kepubifyArch = if stdenv.hostPlatform.isAarch64 then "arm64" else "64bit";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "bookorbit";
  inherit src version;
  strictDeps = true;
  __structuredAttrs = true;

  pnpmWorkspaces = [
    "client..."
    "server..."
  ];

  pnpmDeps = fetchPnpmDeps {
    inherit (finalAttrs)
      pname
      version
      src
      pnpmWorkspaces
      ;
    inherit pnpm;
    fetcherVersion = 5;
    hash = "sha256-YpFytMJVprapI9G7dLKq6zXqgPVhugm6ssNwkT5+v9s=";
  };

  nativeBuildInputs = [
    nodejs
    pnpm
    pnpmConfigHook
    makeWrapper
  ];

  env = {
    CI = "1";
    NODE_OPTIONS = "--max-old-space-size=6144";
    # Scripts must use the filtered, offline installation made by pnpmConfigHook.
    pnpm_config_verify_deps_before_run = "false";
  };

  buildPhase = ''
    runHook preBuild
    pnpm --filter @bookorbit/types run build
    pnpm --filter client run build-only
    pnpm --filter server run build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    app="$out/lib/bookorbit"
    pnpm --config.inject-workspace-packages=true --filter server deploy --prod --offline "$TMPDIR/deploy"
    mkdir -p "$app"/{bin/kepubify,koreader-plugin,vendor,migrations/meta}
    mv "$TMPDIR/deploy/node_modules" "$app/"
    cp -r server/{dist,package.json} "$app/"
    cp server/src/db/migrations/*.sql "$app/migrations/"
    cp server/src/db/migrations/meta/_journal.json "$app/migrations/meta/"
    cp -r client/dist "$app/public"
    cp -r client/src/locales "$app/locales"
    cp -r server/vendor/foliate "$app/vendor/"
    ln -s ${lib.getExe kepubify} "$app/bin/kepubify/kepubify-linux-${kepubifyArch}"
    cp -r koreader-plugin/bookorbit.koplugin "$app/koreader-plugin/"
    install -Dm644 -t "$out/share/doc/bookorbit" LICENSE NOTICE ADDITIONAL_TERMS.md

    makeWrapper ${lib.getExe nodejs} "$out/bin/bookorbit" \
      --chdir "$app" \
      --set NODE_ENV production \
      --set-default APP_VERSION "${finalAttrs.version}" \
      --set FONTCONFIG_FILE "${fontsConf}" \
      --set-default KOBO_CLOUDSCRAPER_PYTHON "${koboPython}/bin/python3" \
      --prefix PATH : ${
        lib.makeBinPath [
          ffmpeg
          poppler-utils
          djvulibre
          util-linux
        ]
      } \
      --add-flags "$app/dist/main.js"
    makeWrapper ${lib.getExe nodejs} "$out/bin/bookorbit-migrate" \
      --set NODE_ENV production \
      --add-flags "$app/dist/scripts/migrate.js"
    runHook postInstall
  '';

  doInstallCheck = stdenv.buildPlatform.canExecute stdenv.hostPlatform;
  installCheckPhase = ''
    runHook preInstallCheck
    cd "$out/lib/bookorbit"
    node -e 'require("@bookorbit/types"); require("@bookorbit/plugin-api"); require("sharp")'
    test -s vendor/foliate/epub.js
    test -s locales/en.json
    ${koboPython}/bin/python3 -c 'import cloudscraper; cloudscraper.create_scraper(interpreter="native")'
    runHook postInstallCheck
  '';

  meta = {
    description = "Self-hosted library management and reading platform";
    homepage = "https://github.com/bookorbit/bookorbit";
    license = lib.licenses.agpl3Only;
    mainProgram = "bookorbit";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
})
