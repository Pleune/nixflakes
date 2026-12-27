{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
}:
let
  version = "0.10.5";
  src = fetchFromGitHub {
    owner = "heyhuynhgiabuu";
    repo = "pi-pretty";
    rev = "v${version}";
    hash = "sha256-c7/MwA0leZeEX98+xZ0VLbtRD5+xsBOARjWOQfDLt3g=";
  };
in
buildNpmPackage (finalAttrs: {
  pname = "pi-pretty";
  inherit version src;

  npmDepsHash = "sha256-LIoYwQOGKU2G1Dy7YqXxxYW5WTUDkcFPEtDx+jT3xtg=";

  # vitest needs devDependencies, which the install hook prunes afterwards.
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    npm test
    runHook postCheck
  '';

  postInstall = ''
    # pi.nix profiles probe lib/node_modules/<pname>, while runtime imports use
    # the scoped package name the npm install hook writes.
    ln -s @heyhuynhgiabuu/pi-pretty "$out/lib/node_modules/pi-pretty"
  '';

  passthru = {
    packageDir = "${finalAttrs.finalPackage}/lib/node_modules/@heyhuynhgiabuu/pi-pretty";
    extensions = [
      "${finalAttrs.finalPackage}/lib/node_modules/@heyhuynhgiabuu/pi-pretty/src/index.ts"
    ];
  };

  meta = {
    description = "Pretty terminal output for pi - syntax-highlighted reads, colored bash, tree-view ls, grouped grep";
    homepage = "https://github.com/heyhuynhgiabuu/pi-pretty";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
})
