{ pkgs, inputs }:

# VM-level validation for the host-local deploy module, wired into flake.nix's `checks`.
# Like the deployctl gate checks these boot qemu during their build, so they need a host
# with qemu (+KVM for a sane runtime); the build VM guest cannot run them.  The pytest
# suite for the same logic stays at pkgs/deployctl/tests/test_local.py.
{
  deploy-local-host = pkgs.testers.runNixOSTest (import ./local-host.nix {
    testers = pkgs.testers;
    inherit pkgs;
    nixosLib = inputs.nixpkgs.lib;
  });
}
