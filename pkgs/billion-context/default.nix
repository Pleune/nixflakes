{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  fetchurl,
  nodejs,
}:
let
  version = "0.1.213";
  npmSha512 = "27GMDHpqImsGev2Pw2JUyWImzJChggJVUqo6RNNeZ4CWFMnuKReQWFghOAZTBU05pmYho/2K0UZ7WWjQ+aBBWQ==";
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "billion-context";
  inherit version;

  src = fetchFromGitHub {
    owner = "ranxianglei";
    repo = "billion-context";
    rev = "v${version}";
    hash = "sha256-b21DZTKfYmoCVnqnRUN/n40ASpG5Gx42kZrbbG/g3ds=";
  };

  npmTarball = fetchurl {
    url = "https://registry.npmjs.org/billion-context/-/billion-context-${version}.tgz";
    hash = "sha512-${npmSha512}";
  };

  dontUnpack = true;

  installPhase = ''
        runHook preInstall

        packageDir="$out/lib/node_modules/billion-context"
        mkdir -p "$packageDir"

        # Extract npm tarball (has prebuilt dist/ and package.json)
        tar -xzf $npmTarball -C "$packageDir" --strip-components=1
        chmod u+w "$packageDir" "$packageDir/package.json"
        sed -i '/"pi": {/,/^[[:space:]]*},/ { /"extensions": \[/,/^[[:space:]]*\],/ s|"./dist/agent/pi-native.js"|"./extensions/billion-context/index.ts"|; }' "$packageDir/package.json"

        # Create a thin TypeScript wrapper that pi-agent can load
        # It re-exports the prebuilt JavaScript implementation
        mkdir -p "$packageDir/extensions/billion-context"
        cat > "$packageDir/extensions/billion-context/index.ts" << 'EOF'
    // Pi agent extension wrapper: loads the prebuilt billion-context implementation
    // The actual code is in dist/agent/pi-native.js (esbuild-bundled)

    import piNativeFactory from "../../dist/agent/pi-native.js";

    export default piNativeFactory;
    EOF

        runHook postInstall
  '';

  passthru = {
    packageDir = "${finalAttrs.finalPackage}/lib/node_modules/billion-context";
    # Point to wrapper TypeScript file for pi-agent discovery
    # The wrapper re-exports from the prebuilt dist/ which includes all dependencies
    extensions = [
      "${finalAttrs.finalPackage}/lib/node_modules/billion-context/extensions/billion-context/index.ts"
    ];

    # The Hermes plugin, packaged as a loadable plugin directory for
    # `services.hermes-agent.extraPlugins`.  Hermes' plugin loader expects a directory holding
    # `plugin.yaml` + `__init__.py`, and the loader spawns the proxy via node using a
    # `bili.json` sidecar NEXT TO `__init__.py` (`proxyScript`/`nodePath` keys, see
    # hermes-plugin/__init__.py `load_sidecar`).  The directory carries NO version suffix:
    # the NixOS module names `nix-managed-*` plugin symlinks with `lib.getName`, and Hermes
    # gates enablement on `plugins.enabled` matching the plugin dir name / manifest name.
    hermesPlugin = stdenvNoCC.mkDerivation (finalPluginAttrs: {
      # Name WITHOUT a version suffix: the NixOS module names the `nix-managed-*` plugin
      # symlink with `lib.getName`, and Hermes gates enablement on `plugins.enabled`
      # matching the plugin dir name / plugin.yaml `name` (= "billion-context").
      name = "billion-context";
      dontUnpack = true;

      installPhase = ''
        runHook preInstall

        pluginSrc="${finalAttrs.finalPackage}/lib/node_modules/billion-context/hermes-plugin"
        mkdir -p "$out"
        cp "$pluginSrc/plugin.yaml" "$pluginSrc/__init__.py" "$out/"
        chmod u+w "$out"/*

        # Node >= 20 is the proxy's floor; the store node is pinned absolute so the gateway
        # process (which never puts node on PATH) can spawn the proxy anyway.
        cat > "$out/bili.json" <<EOF
{
  "proxyScript": "${finalAttrs.finalPackage}/lib/node_modules/billion-context/dist/index.js",
  "nodePath": "${nodejs}/bin/node"
}
EOF

        runHook postInstall
      '';

      meta = {
        description = "billion-context Hermes plugin directory (extraPlugins-ready)";
        license = lib.licenses.mit;
        platforms = lib.platforms.unix;
      };
    });
  };

  meta = {
    description = "Context-compression plugin for long-lived coding agents — 5x fewer tokens, billion-token sessions";
    homepage = "https://github.com/ranxianglei/billion-context";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
    mainProgram = "bili";
  };
})
