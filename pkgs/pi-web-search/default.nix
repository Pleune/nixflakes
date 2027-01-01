{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
}:
let
  version = "2.0.0";
  rev = "a891147a796dd593a1b44827fbda755f220df614";
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "pi-web-search";
  inherit version;

  src = fetchFromGitHub {
    owner = "ttttmr";
    repo = "pi-web-search";
    inherit rev;
    hash = "sha256-h+PlT9RZG6BrAdwkQACiVavQf2KtKhv8sAnb2uGoOMg=";
  };

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    packageDir="$out/lib/node_modules/pi-web-search"
    mkdir -p "$packageDir/extensions/pi-web-search"
    cp package.json README.md "$packageDir/"
    cp -r src "$packageDir/"

    cat > "$packageDir/extensions/pi-web-search/index.ts" <<'EOF'
    import extension from "../../src/index.ts";
    export default extension;
    EOF

    sed -i '/"pi": {/,/^[[:space:]]*},/ { /"extensions": \[/,/^[[:space:]]*\],/ s|"./src/index.ts"|"./extensions/pi-web-search/index.ts"|; }' "$packageDir/package.json"

    runHook postInstall
  '';

  passthru = {
    packageDir = "${finalAttrs.finalPackage}/lib/node_modules/pi-web-search";
    extensions = [
      "${finalAttrs.finalPackage}/lib/node_modules/pi-web-search/extensions/pi-web-search/index.ts"
    ];
  };

  meta = {
    description = "Provider-native web search and URL context tools for Pi";
    homepage = "https://github.com/ttttmr/pi-web-search";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
  };
})
