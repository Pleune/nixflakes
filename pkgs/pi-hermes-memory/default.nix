{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  applyPatches,
}:
let
  version = "0.14.2";

  upstreamSrc = fetchFromGitHub {
    owner = "chandra447";
    repo = "pi-hermes-memory";
    rev = "v${version}";
    hash = "sha256-2vSoLcOu7zEttGk8N77FYQVUTUeeSdjEmKM7SkAxCsw=";
  };

  src =
    if builtins.pathExists ./package-lock.patch then
      applyPatches {
        name = "pi-hermes-memory-${version}-source";
        src = upstreamSrc;
        patches = [ ./package-lock.patch ];
      }
    else
      upstreamSrc;
in
buildNpmPackage {
  pname = "pi-hermes-memory";
  inherit version src;

  npmDepsHash = "sha256-bgX40N6pVhMePZAx8wF+bA/vy3iBxtpodYyBJNVCARw=";
  npmDepsFetcherVersion = 2;
  dontNpmBuild = true;
  
  installPhase = ''
    runHook preInstall

    packageDir="$out/lib/node_modules/pi-hermes-memory"
    mkdir -p "$packageDir"
    cp -r . "$packageDir"

    runHook postInstall
  '';

  passthru = {
    packageDir = "${placeholder "out"}/lib/node_modules/pi-hermes-memory";
  };

  meta = {
    description = "Persistent memory, session search, and secret scanning extension for Pi";
    homepage = "https://github.com/chandra447/pi-hermes-memory";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
  };
}
