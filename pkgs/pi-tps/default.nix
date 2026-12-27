{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
}:
let
  version = "1.3.21";
  rev = "836892ee7fc205898139a8be2f450c9795644fea";
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "pi-tps";
  inherit version;

  src = fetchFromGitHub {
    owner = "monotykamary";
    repo = "pi-tps";
    inherit rev;
    hash = "sha256-C2tsgtzG89eefn6JNHP//Y168HLQW4SpnOWOpzMqfWE=";
  };

  installPhase = ''
    runHook preInstall

    packageDir="$out/lib/node_modules/pi-tps"
    mkdir -p "$packageDir/extensions/pi-tps"
    cp package.json README.md LICENSE "$packageDir/"
    sed -i '/"pi": {/,/^[[:space:]]*},/ { /"extensions": \[/,/^[[:space:]]*\],/ s|"./extensions"|"./extensions/pi-tps/index.ts"|; }' "$packageDir/package.json"
    cp extensions/pi-tps/index.ts "$packageDir/extensions/pi-tps/index.ts"

    runHook postInstall
  '';

  passthru = {
    packageDir = "${finalAttrs.finalPackage}/lib/node_modules/pi-tps";
    extensions = [ "${finalAttrs.finalPackage}/lib/node_modules/pi-tps/extensions/pi-tps/index.ts" ];
  };

  meta = {
    description = "Pi extension for tracking tokens-per-second, TTFT, stalls, and token cost";
    homepage = "https://github.com/monotykamary/pi-tps";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
  };
})
