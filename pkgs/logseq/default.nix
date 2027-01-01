{
  lib,
  stdenv,

  fetchFromGitHub,
  fetchPnpmDeps,
  writeShellScriptBin,

  dune,
  ocamlPackages,

  cacert,
  clang_20,
  clojure,
  copyDesktopItems,
  darwin,
  git,
  makeDesktopItem,
  makeWrapper,
  nodejs-slim,
  pkg-config,
  pnpm_10,
  pnpmConfigHook,
  python3,
  removeReferencesTo,
  xcbuild,

  electron_43,
  libsecret,
}:

let
  electron = electron_43;
  pnpm = pnpm_10;
  version = "2.0.4-alpha+nightly.20261227";
  logseqRev = "afc15c674e3b2f52ccd53c3014f44159f0d35a16";
  sourceHash = "sha256-siX26zxkWd8ko5Y1xPbcWhh315DOV/RhSCl+z6AvmTU=";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "logseq";
  inherit version;

  src = fetchFromGitHub {
    owner = "logseq";
    repo = "logseq";
    rev = logseqRev;
    hash = sourceHash;
  };

  patches = [
    # disable app-managed logseq-cli installation
    ./logseq-cli-install.patch
    # use HOME-aware resolution for graph ownership lock paths
    ./logseq-graph-lifecycle-ownership-respect-home.patch
  ];

  pnpmDeps = fetchPnpmDeps {
    pname = "${finalAttrs.pname}-${finalAttrs.version}";
    inherit (finalAttrs) src patches;
    inherit pnpm;
    fetcherVersion = 3;
    hash = "sha256-6V2jTXdDaEYUyktYlQGKh9swWhsAOFXoKDXTJcEOx8g=";
  };

  cliPnpmDeps = fetchPnpmDeps {
    pname = "${finalAttrs.pname}-${finalAttrs.version}-cli";
    inherit (finalAttrs) src patches;
    inherit pnpm;
    postPatch = "cd cli";
    pnpmInstallFlags = [ "--ignore-workspace" ];
    fetcherVersion = 3;
    hash = "sha256-EWSyhc/6oJGMqz1vcfspJiOuQSzqTRS3Oyy/Fpg7Jrk=";
  };

  resourcesPnpmDeps = fetchPnpmDeps {
    pname = "${finalAttrs.pname}-${finalAttrs.version}-resources";
    inherit (finalAttrs) src patches;
    inherit pnpm;
    postPatch = "cd resources";
    pnpmInstallFlags = [ "--ignore-workspace" ];
    fetcherVersion = 3;
    hash = "sha256-SO+64qO2Epq/nTuTtNr4XUDhGVl/gGGJHskyGfRysPE=";
  };

  clojureHome = stdenv.mkDerivation {
    name = "logseq-${finalAttrs.version}-clojure-home";
    inherit (finalAttrs) src patches;

    nativeBuildInputs = [
      cacert
      clojure
      git
    ];

    buildPhase = ''
      runHook preBuild

      mkdir -p "$out"
      export HOME="$out"
      export JAVA_TOOL_OPTIONS="-Duser.home=$out"

      # -P       -> resolve all normal deps
      # -M:alias -> resolve extra-deps of the listed aliases
      clojure -P -M:cljs

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall

      # copied from buildMavenPackage
      # keep only *.{pom,jar,sha1,nbm} and delete all ephemeral files with lastModified timestamps inside
      find "$out/.m2/repository" -type f \( \
        -name \*.lastUpdated \
        -o -name resolver-status.properties \
        -o -name _remote.repositories \) \
        -delete

      # remove .git pointers to the bare repos in _repos
      find "$out/.gitlibs/libs" -type f -name .git -delete

      # keep only the bare repo config files so the clojure CLI doesn't want to fetch the repos again
      # but make them be empty for reproducibility
      find "$out/.gitlibs/_repos" -type f -name "config" -print0 | while read -d "" f; do
        rm -rf "$(dirname "$f")"
        mkdir "$(dirname "$f")"
        touch "$f"
      done

      # recreate .clojure with empty settings
      rm -r "$out/.clojure"
      mkdir -p "$out/.clojure/tools"
      echo "{}" > "$out/.clojure/deps.edn"
      echo "{}" > "$out/.clojure/tools/tools.edn"

      runHook postInstall
    '';

    dontFixup = true;

    outputHash = "sha256-3DnCK5JDkbuAL8Nf1i5rgpSS2HjDv77bGYLc4UJEdRU=";
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
  };

  strictDeps = true;
  __structuredAttrs = true;

  nativeBuildInputs =
    let
      clojureWithHome = writeShellScriptBin "clojure" ''
        export HOME="${finalAttrs.clojureHome}"
        export JAVA_TOOL_OPTIONS="-Duser.home=${finalAttrs.clojureHome}"
        exec ${lib.getExe' clojure "clojure"} "$@"
      '';

      # the build process runs `git describe --long --always --dirty`
      fakeGit = writeShellScriptBin "git" ''
        echo "${finalAttrs.version}@nixpkgs"
      '';
    in
    [
      clojureWithHome
      copyDesktopItems
      fakeGit
      makeWrapper
      nodejs-slim
      nodejs-slim.npm
      pkg-config
      pnpm
      pnpmConfigHook
      python3
      removeReferencesTo

      dune
      ocamlPackages.findlib
      ocamlPackages.melange
      ocamlPackages.ocaml
    ]
    ++ lib.optionals stdenv.hostPlatform.isDarwin [
      clang_20 # newer clang breaks node-addon-api on darwin
      darwin.autoSignDarwinBinariesHook
      xcbuild # seems to only be needed on x86_64-darwin
    ];

  buildInputs = [
    libsecret

    ocamlPackages.melange
    finalAttrs.passthru.humanize
    finalAttrs.passthru.melange-edn-melange
    finalAttrs.passthru.melange-transit-melange
    finalAttrs.passthru.melange-fetch
    finalAttrs.passthru.rrbvec
    finalAttrs.passthru.stm-spec-melange
  ];

  env.LOGSEQ_BUILD_TIME = "1970-01-01T00:00:00Z";
  env.LOGSEQ_REVISION = logseqRev;

  postConfigure = ''
    pnpmDeps=$cliPnpmDeps pnpmRoot=cli pnpmInstallFlags="--ignore-workspace" pnpmConfigHook

    # run dune directly instead of through opam
    substituteInPlace cli/package.json \
      --replace-fail 'opam exec -- dune' 'dune'

    # disable running electron-builder during the build, we'll run it manually later
    substituteInPlace resources/package.json \
      --replace-fail '"electron-builder ' '"true || electron-builder '

    mkdir static

    electron_dist="$(mktemp -d)"
    cp -r ${electron.dist}/. "$electron_dist"
    chmod -R u+w "$electron_dist"
  '';

  buildPhase = ''
    runHook preBuild

    export npm_config_nodedir=${electron.headers}
    pnpm run gulp:build

    # Electron Builder packages the generated static app. Install its own
    # production dependencies there after gulp copies the package manifest and
    # lockfile; a pre-existing node_modules makes upstream skip this install.
    pnpmDeps=$resourcesPnpmDeps pnpmRoot=static pnpmInstallFlags="--ignore-workspace" pnpmConfigHook
    for dependency in electron-log electron-updater electron-dl; do
      test -e "static/node_modules/$dependency/package.json" \
        || { echo "missing static runtime dependency: $dependency" >&2; exit 1; }
    done

    # @electron/rebuild resolves the ABI for electron 43.10.1 through the
    # node-abi version pinned upstream (4.28.0), whose registry stops at
    # electron 42 (marked future). Append the electron 43-45 entries the same
    # way node-abi 4.45.0's registry does (future: true, so getNextTarget
    # treats 45 as the latest line and getAbi resolves 43.10.1 -> ABI 148).
    chmod -R u+w static/node_modules
    python3 - <<'PY'
import glob, json, os
new_entries = [
    {"runtime": "electron", "target": "43.0.0-alpha.1", "lts": False, "future": True, "abi": "148"},
    {"runtime": "electron", "target": "44.0.0-alpha.1", "lts": False, "future": True, "abi": "149"},
    {"runtime": "electron", "target": "45.0.0-alpha.1", "lts": False, "future": True, "abi": "150"},
]
candidates = glob.glob("static/node_modules/.pnpm/node-abi@*/node_modules/node-abi/abi_registry.json")
candidates += glob.glob("static/node_modules/node-abi/abi_registry.json")
assert candidates, "no node-abi package found in static/node_modules"
for path in candidates:
    with open(path) as f:
        data = json.load(f)
    targets = {e.get("target") for e in data if e.get("runtime") == "electron"}
    for entry in new_entries:
        if entry["target"] not in targets:
            data.append(entry)
    if os.path.islink(path):
        os.unlink(path)
    elif not os.access(path, os.W_OK):
        os.chmod(path, 0o644)
    with open(path, "w") as f:
        json.dump(data, f)
PY

    pnpm run cljs:release-electron
    pnpm run db-worker-node:bundle
    pnpm run cli:release
    pnpm run webpack-app-build
    pnpm run desktop:prepare-runtime-js

    # electron-builder resolves the repository's pnpm workspace root and then
    # collects dependencies from the root node_modules path. Point that path at
    # the generated Electron app's production dependencies, not the UI workspace.
    rm -rf node_modules
    ln -s static/node_modules node_modules

    pushd static

    pnpm exec electron-builder \
      --dir \
      --config electron-builder.yml \
      -c.electronDist="$electron_dist" \
      -c.electronVersion=${electron.version} \
      -c.mac.identity=null

    popd

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
  ''
  + lib.optionalString stdenv.hostPlatform.isLinux ''
    install -Dm644 static/icons/logseq.png "$out/share/icons/hicolor/512x512/apps/logseq.png"

    mkdir -p $out/share/logseq
    cp -r static/dist/*-unpacked/{locales,resources{,.pak}} $out/share/logseq

    makeWrapper ${lib.getExe electron} $out/bin/logseq-app \
      --add-flag "$out/share/logseq/resources/app.asar" \
      --add-flags "\''${NIXOS_OZONE_WL:+\''${WAYLAND_DISPLAY:+--ozone-platform-hint=auto --enable-features=WaylandWindowDecorations --enable-wayland-ime=true}}" \
      --inherit-argv0

    makeWrapper ${lib.getExe electron} $out/bin/logseq \
      --set ELECTRON_RUN_AS_NODE 1 \
      --add-flag "$out/share/logseq/resources/app.asar/js/logseq-cli.js"

    remove-references-to -t ${nodejs-slim} "$out/share/logseq/resources/app.asar"
  ''
  + lib.optionalString stdenv.hostPlatform.isDarwin ''
    mkdir -p "$out/Applications"
    cp -r static/dist/mac*/Logseq.app "$out/Applications"

    makeWrapper "$out/Applications/Logseq.app/Contents/MacOS/Logseq" "$out/bin/logseq-app"

    makeWrapper "$out/Applications/Logseq.app/Contents/MacOS/Logseq" "$out/bin/logseq" \
      --set ELECTRON_RUN_AS_NODE 1 \
      --add-flag "$out/Applications/Logseq.app/Contents/Resources/app.asar/js/logseq-cli.js"

    remove-references-to -t ${nodejs-slim} "$out/Applications/Logseq.app/Contents/Resources/app.asar"
  ''
  + ''
    runHook postInstall
  '';

  desktopItems = [
    (makeDesktopItem {
      name = "Logseq";
      desktopName = "Logseq";
      exec = "logseq-app %U";
      terminal = false;
      icon = "logseq";
      startupWMClass = "Logseq";
      comment = "A privacy-first, open-source platform for knowledge management and collaboration.";
      mimeTypes = [ "x-scheme-handler/logseq" ];
      categories = [ "Utility" ];
    })
  ];

  passthru = {
    humanize = ocamlPackages.buildDunePackage {
      pname = "humanize";
      version = "0-unstable-2026-06-06";
      src = fetchFromGitHub {
        owner = "RCmerci";
        repo = "humanize";
        rev = "747879af704dff4dd1897bc0f9a53a361071371c";
        hash = "sha256-NalrZxGlcMAIAjX6x7fFLJFZKEcr8E3R83iM87TfyyE=";
      };
      nativeBuildInputs = [ ocamlPackages.melange ];
    };
    melange-edn-melange = ocamlPackages.buildDunePackage {
      pname = "melange-edn-melange";
      version = "0.5.0-unstable-2026-10-17";
      src = fetchFromGitHub {
        owner = "logseq";
        repo = "melange-edn";
        rev = "8a0a320d7baa6564d1d9c717988e7eea799b766b";
        hash = "sha256-aFYkmh8/2bvuxuYzATem2b3R+2Zsm0T8puHceO8Fwlw=";
      };
      nativeBuildInputs = [ ocamlPackages.melange ];
      propagatedBuildInputs = [ ocamlPackages.melange ];
    };
    melange-fetch = ocamlPackages.buildDunePackage {
      pname = "melange-fetch";
      version = "0.2.0";
      src = fetchFromGitHub {
        owner = "melange-community";
        repo = "melange-fetch";
        tag = "0.2.0";
        hash = "sha256-B0D2SMwUMR64S0SQADZ7CHE+z7tUq9GW5yuzBhLwkzA=";
      };
      nativeBuildInputs = [ ocamlPackages.melange ];
      propagatedBuildInputs = [ ocamlPackages.melange ];
    };
    melange-transit-melange = ocamlPackages.buildDunePackage {
      pname = "melange-transit-melange";
      version = "0.1.2-unstable-2026-10-17";
      src = fetchFromGitHub {
        owner = "logseq";
        repo = "melange-transit";
        rev = "40573ed93df3b2c854d0bd887c2f8a8e90225df2";
        hash = "sha256-dPGgfTnlM90vnnv4Bk9xycEjd+so0r/FsWd80Rn6C+0=";
      };
      nativeBuildInputs = [ ocamlPackages.melange ];
      propagatedBuildInputs = [
        ocamlPackages.melange
        finalAttrs.passthru.melange-edn-melange
      ];
    };
    rrbvec = ocamlPackages.buildDunePackage {
      pname = "rrbvec";
      version = "0-unstable-2026-07-12";
      src = fetchFromGitHub {
        owner = "logseq";
        repo = "rrbvec";
        rev = "273fca0fed9486e60143de87df98bb1a292d32bd";
        hash = "sha256-ZzcmVbqOfusnH15gZDtHYxs/USQ75OwQ9ZhEzid5WhE=";
      };
      nativeBuildInputs = [ ocamlPackages.melange ];
    };
    # New CLI dependency (opam-pinned upstream via
    # git+https://github.com/logseq/stm_spec.git); the melange package of that
    # repo provides the stm_spec_melange library used by cli/lib and cli/spec.
    stm-spec-melange = ocamlPackages.buildDunePackage {
      pname = "stm_spec_melange";
      version = "0-unstable-2026-12-24";
      src = fetchFromGitHub {
        owner = "logseq";
        repo = "stm_spec";
        rev = "616e92496246592318b08d20d517e55a02fb3f42";
        hash = "sha256-6wUbBVNGouB7l/slOBS5fsWbpmFCEM7AUTqvogd/F/4=";
      };
      nativeBuildInputs = [ ocamlPackages.melange ];
      propagatedBuildInputs = [ ocamlPackages.melange ];
    };
  };

  meta = {
    description = "Privacy-first, open-source platform for knowledge management and collaboration";
    homepage = "https://github.com/logseq/logseq";
    license = lib.licenses.agpl3Only;
    maintainers = with lib.maintainers; [ tomasajt ];
    mainProgram = "logseq-app";
    platforms = electron.meta.platforms;
  };
})
