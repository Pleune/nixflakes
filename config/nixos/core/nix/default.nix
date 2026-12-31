{
  hostName,
  pkgs,
  lib,
  inputs,
  self,
  ...
}:
let
  inputsPublic = (removeAttrs inputs [ "private" ]);
in
{
  # system = {
  #   extraSystemBuilderCmds = ''
  #     ln -sv ${pkgs.path} $out/nixpkgs
  #   '';
  # };

  networking.hostName = "${hostName}";

  # put all inputs on nix_path
  environment.etc = lib.mapAttrs' (name: flake: {
    name = "nix/inputs/${name}";
    value.source = flake.outPath;
  }) inputsPublic;
  nix.nixPath = [ "/etc/nix/inputs" ];

  nix = {
    package = pkgs.nixVersions.latest;

    # put all inputs in flake registry
    registry = lib.mapAttrs (n: flake: { inherit flake; }) inputsPublic;
    #nixPath = [ "nixpkgs=/run/current-system/nixpkgs" ];
    #registry.nixpkgs.flake = nixpkgs;

    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      auto-optimise-store = true;
      allowed-users = [
        "*"
        "@users"
      ];
      trusted-users = [ "@wheel" ];

      # The home binary cache (buildvm, signed with buildvm:FxGvss...) is tried
      # FIRST on every host: the deploy architecture is "buildvm builds
      # everything, hosts pull the closure from its cache and activate
      # themselves" (see .forgejo/workflows/build.yaml and the nix-drv-publish
      # timer in platforms/buildvm.nix).  cache.nixos.org stays as fallback
      # (default substituters append after mkBefore).
      substituters = lib.mkBefore [ "http://buildvm.home.pleunetowne.com:5000" ];

      extra-substituters = [
        "https://nix-community.cachix.org"
        # CUDA binary caches (https://wiki.nixos.org/wiki/CUDA): cache.nixos-cuda.org is run by
        # the NixOS CUDA team; cache.flox.dev builds the release-cuda jobset daily against its
        # nixpkgs fork.  Hits need the EXACT nixpkgs revision each cache built against, so with
        # pinned revisions they are opportunistic, not guaranteed — but free to try, and nightly
        # bumps occasionally land on a cached revision (torch/cudnn/openvino stop rebuilding then).
        # The old cuda-maintainers.cachix.org is a dead cache.
        "https://cache.nixos-cuda.org"
        "https://cache.flox.dev"
        "https://numtide.cachix.org"
      ];
      trusted-substituters = [
        "http://buildvm.home.pleunetowne.com:5000"
        "https://nix-community.cachix.org"
        "https://cache.nixos-cuda.org"
        "https://cache.flox.dev"
        "https://numtide.cachix.org"
        #"https://ros.cachix.org"
      ];
      extra-trusted-public-keys = [
        "buildvm:FxGvssNHWQorQb+T9risF/IWNZ2h/SWY1jqcM2dhh6U="
        #"git-runner1:uBsNvsIl85z2ApqcH88hIhc4F0uGl5vFmt5ohr3NZDA="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
        "flox-cache-public-1:7F4OyH7ZCnFhcze3fJdfyXYLQw/aV7GEed86nQ7IsOs="
        "numtide.cachix.org-1:2ps1kLBUWjxIneOy1Ik6cQjb41X0iXVXeHigGmycPPE="
        #"ros.cachix.org-1:dSyZxI8geDCJrwgvCOHDoAfOm5sV1wCPjBkKL+38Rvo="
      ];
    };

    gc = {
      automatic = lib.mkDefault true;
      dates = lib.mkDefault "weekly";
      options = lib.mkDefault "--delete-older-than 30d";
    };
  };

  nixpkgs = {
    config.allowUnfree = true;
    overlays = [ self.overlays.default ];


    # FIXME: remove once incus hits 7.0
    # see https://github.com/NixOS/nixpkgs/issues/490996 https://github.com/lxc/incus/issues/2956
    config.permittedInsecurePackages = [
      "minio-2025-10-15T17-29-55Z"
    ];
  };

  programs.nix-ld.enable = true;

  systemd.services.nix-daemon.serviceConfig.LimitNOFILE = lib.mkForce 40960;

  # Does not work with flakes
  programs.command-not-found.enable = false;

  programs.nh = {
    enable = true;
  };
}
