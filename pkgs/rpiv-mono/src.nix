{
  fetchFromGitHub,
  applyPatches,
}:
let
  version = "2.16.0";

  upstreamSrc = fetchFromGitHub {
    owner = "juicesharp";
    repo = "rpiv-mono";
    rev = "v${version}";
    hash = "sha256-HZOZ+OJXu+Czzt7Fypns9MXp4Lbkn5ae3WpXGnLkyGY=";
  };

  src =
    if builtins.pathExists ./package-lock.patch then
      applyPatches {
        name = "rpiv-mono-${version}-source";
        src = upstreamSrc;
        patches = [ ./package-lock.patch ];
      }
    else
      upstreamSrc;
in
{
  inherit version src;

  npmDepsHash = "sha256-T7nU9idyZdx23dGUbBjSkE+j6wKdV7xNznVeXneEeUY=";
  npmDepsFetcherVersion = 2;
}