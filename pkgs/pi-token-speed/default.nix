{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
}:
let
  version = "0.14.0";
  rev = "58f5392aef1467d5d7cef9520148de23e4cf55dc";
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "pi-token-speed";
  inherit version;

  src = fetchFromGitHub {
    owner = "gsanhueza";
    repo = "pi-token-speed";
    inherit rev;
    hash = "sha256-lx6GbO0yyrfhfYnlDB3/Isu6ymlTdHnFSTMbva4+dLE=";
  };

  installPhase = ''
    runHook preInstall

    packageDir="$out/lib/node_modules/pi-token-speed"
    mkdir -p "$packageDir"
    cp -r ./. "$packageDir/"

    runHook postInstall
  '';

  passthru = {
    packageDir = "${finalAttrs.finalPackage}/lib/node_modules/pi-token-speed";
    extensions = [ "${finalAttrs.finalPackage}/lib/node_modules/pi-token-speed/src/index.ts" ];
  };

  meta = {
    description = "Pi extension for measuring tokens-per-second streaming performance";
    homepage = "https://github.com/gsanhueza/pi-token-speed";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
  };
})
