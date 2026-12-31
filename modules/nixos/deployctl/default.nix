# The deploy gate on ai: the only path from "a commit exists somewhere" to "ai is running it".
#
# There is no repo on ai: deployctl is told per call which repo to read, checks that the deployed
# commit is an ancestor of the requested one, and refuses a tree diff outside
# nixflakes.deployctl.allowlist.  Two accounts share the build VM's public key: deployer, whose
# forced command is the gate, and root, which is not exposed to the VM.
#
# The other route in is submit: the guest sends a patch on stdin, and deployctl vets it against
# nixflakes.deployctl.submit.denylist and policyDigest before applying it.  Every accepted patch
# reaches ai through the same switch; the build VM takes it when provisioning rebuilds it from ai's
# tree.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixflakes.deployctl;

  # Everything a submitted patch must not be able to change: the gate's own scope, the keys and
  # accounts that reach root, the sudoers and sshd settings that gate them, nix's trusted users, and
  # the buildvm paths provisioning switches on.  deployctl recomputes the same shape from the
  # patched tree and refuses a submission whose digest moves, so the rules a patch is vetted against
  # cannot be edited by that patch.  Plain values only -- no derivations, no path checks -- because
  # this is evaluated on every host, and the buildvm options below exist everywhere
  # (`modules/nixos/default.nix` imports that module unconditionally) while carrying real values only
  # on the host that enables it.
  policy = {
    allowlist = cfg.allowlist;
    publicKey = cfg.publicKey;
    buildKey = cfg.buildKey;
    stateDir = cfg.stateDir;
    submitMaxBytes = cfg.submit.maxBytes;
    healthUnits = cfg.healthUnits;
    healthUrl = cfg.healthUrl;
    # What a build on this host may spend: derivations at a time.  It moves the digest, because
    # it changes what a build produces.
    buildMaxJobs = cfg.buildMaxJobs;
    denylist = cfg.submit.denylist;
    # Repo+branch pairs trusted content-wise (see the option).  Going into the digest means a
    # submitted patch can never add or widen a trusted source it is vetted against.
    trustedSources = builtins.map (t: { inherit (t) repo ref; }) cfg.trustedSources;
    # nixpkgs retired security.sudo.wheelWheelGroup, so the wheel policy here is execWheelOnly plus
    # the extraRules the sudo module turns into sudoers lines.
    sudoExtraConfig = config.security.sudo.extraConfig;
    wheelNeedsPassword = config.security.sudo.wheelNeedsPassword;
    execWheelOnly = config.security.sudo.execWheelOnly;
    sudoExtraRules = config.security.sudo.extraRules;
    authorizedKeys = builtins.mapAttrs (_: u: u.openssh.authorizedKeys.keys) config.users.users;
    users = builtins.mapAttrs (_: u: {
      groups = u.extraGroups;
      isNormalUser = u.isNormalUser;
      home = u.home;
    }) config.users.users;
    sshdSettings = config.services.openssh.settings;
    trustedUsers = config.nix.settings.trusted-users;
    buildvm = {
      loginKeysDir = config.nixflakes.virtualisation.buildvm.loginKeysDir;
      guestKeyPath = config.nixflakes.virtualisation.buildvm.guestKeyPath;
      publicKey = config.nixflakes.virtualisation.buildvm.publicKey;
      loginKey = config.nixflakes.virtualisation.buildvm.provision.loginKey;
      activationUser = config.nixflakes.virtualisation.buildvm.provision.activationUser;
    };
  };

  # The login shell of `deployer`.  sshd runs it as `-c "<command>"`, and the gate reads the command
  # from there or from SSH_ORIGINAL_COMMAND; only a deployctl invocation reaches sudo.  Guardrail
  # against mistakes, not a sandbox -- see pkgs/deployctl/gate.nix.
  #
  # sudo is named as the setuid copy under `security.wrapperDir`: sshd's PATH resolves a bare `sudo`
  # to the store copy, which has no setuid bit, and sudo then refuses every command with `must be
  # owned by uid 0 and have the setuid bit set`.
  gate = pkgs.deployctl.gateFor "${config.security.wrapperDir}/sudo";
in
{
  options.nixflakes.deployctl = {
    enable = lib.mkEnableOption "the deployctl gate on ai";

    publicKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "SSH public key authorized for deployer (the build VM's key).";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/deployctl";
      description = "Root-owned state: last deployed toplevel, commit, logs, lock.";
    };

    # The flake source that produced the running system; deployctl diffs candidates against it.
    deployedSource = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      description = "Store path of the flake source the running ai was built from.";
    };

    deployedCommit = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Git revision of deployedSource, as recorded at build time.";
    };

    allowlist = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [
        "platforms/"
        "lib/"
      ];
      description = "Path prefixes the agent may change; deployctl reads them from /etc.";
    };

    # Only the key's location goes into /etc; the key itself stays root-owned under the buildvm
    # state dir.  This is a host-side login keypair that the guest authorizes -- never the guest's own
    # outbound key, which authenticates the guest toward the git host and is the wrong direction here.
    buildKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Path of the private key deployctl sshes into the build VM with, read-only, as its ordinary user.";
    };

    # What `deployctl` probes before it will switch, and what it calls healthy afterwards.  These
    # live here rather than in the package because a health check has to describe *this* host: the
    # package used to name `http://127.0.0.1:8642/api/v1/health`, a path the gateway has never
    # served, so `--status` read a healthy api as `down` and every switch refused to run.
    healthUnits = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "hermes-agent" "hermes-backend" ];
      description = "Systemd units deployctl requires active before and after a switch.";
    };

    healthUrl = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "http://127.0.0.1:8642/health";
      description = ''
        The health endpoint deployctl requires to answer 2xx or 3xx before and after a switch.
        It must be unauthenticated: the probe sends no credentials.
      '';
    };

    # The other way in: the guest sends a patch over ssh stdin instead of naming a ref.
    submit.enable = lib.mkEnableOption "the submit path, where the build VM sends a patch to the gate on stdin";

    submit.maxBytes = lib.mkOption {
      type = lib.types.int;
      default = 262144;
      description = "Largest patch, in bytes, deployctl will read from a submit's stdin.";
    };

    buildMaxJobs = lib.mkOption {
      type = lib.types.int;
      default = 2;
      example = 4;
      description = ''
        How many derivations a deployctl build may run at once, passed as `--max-jobs`.  The build
        runs on this host rather than inside the build VM, so the number has to leave the host's own
        work -- here, the gateway's api server -- its share of the cores.
      '';
    };

    submit.denylist = lib.mkOption {
      type = with lib.types; listOf str;
      default = [
        "modules/nixos/deployctl/"
        "pkgs/deployctl/deployctl.py"
        "pkgs/deployctl/gate.nix"
        "pkgs/deployctl/default.nix"
        "pkgs/deployctl/tests/"
        "pkgs/deployctl/test-gate.nix"
        "flake.lock"
        "secrets/"
      ];
      description = ''
        Path prefixes no patch may touch at all.  These are the deployment machinery itself -- the
        gate's module, script and tests, the input lock and the secrets tree -- so a patch can never
        widen the rules it is vetted against.  The gate's own SKILL.md is deliberately carved out:
        it is documentation the agent maintains, not enforcement, and rides the normal deploy
        routes.  Changing THIS list moves `policyDigest`, so the deploy that moves it must come
        from a merge-reviewed trusted tip.
      '';
    };

    # A repo+branch the gate trusts content-wise: the operator reviews that branch when a PR
    # merges, so `deployctl --repo <url> --ref <branch>` builds its current tip even when the
    # diff moves paths outside the allowlist.  This is the reviewed channel: a `--submit` patch
    # never gets this treatment, and the list itself lives in `policyDigest`, so the rules a
    # patch is vetted against cannot be widened by the patch.
    trustedSources = lib.mkOption {
      type = with lib.types; listOf (submodule {
        options = {
          repo = lib.mkOption {
            type = lib.types.str;
            description = "Git URL of the trusted repository; deployctl matches it on host+path, ignoring scheme, credentials, port, and a trailing .git.";
          };
          ref = lib.mkOption {
            type = lib.types.str;
            default = "main";
            description = "The trusted branch: a deploy is trusted only when its commit is this branch's current tip.";
          };
        };
      });
      default = [ ];
      example = [ { repo = "https://git.example.com/o/r.git"; ref = "main"; } ];
      description = "Repo+branch combinations that deploy as-is because merging them was the review.";
    };

    policyDigest = lib.mkOption {
      type = lib.types.str;
      default = builtins.hashString "sha256" (builtins.toJSON policy);
      defaultText = lib.literalExpression ''
        builtins.hashString "sha256" (builtins.toJSON policy)
      '';
      description = "sha256 of the policy a submitted patch may not change; deployctl refuses a patch whose digest moves.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.publicKey != "";
        message = "nixflakes.deployctl.publicKey is empty; the build VM cannot reach the gate.";
      }
      {
        assertion = cfg.deployedSource != null;
        message = ''
          nixflakes.deployctl.deployedSource is unset, so deployctl has no baseline to diff
          against and every deploy will be refused.  Pass the flake's own source path.
        '';
      }
      {
        assertion = !cfg.submit.enable || cfg.publicKey != "";
        message = "nixflakes.deployctl.submit needs publicKey: with no key no guest can reach the gate.";
      }
      {
        assertion = cfg.buildMaxJobs >= 1;
        message = "nixflakes.deployctl.buildMaxJobs must be at least 1; a build with no jobs cannot finish.";
      }
      {
        assertion = cfg.healthUnits != [ ] && cfg.healthUrl != "";
        message = ''
          nixflakes.deployctl needs healthUnits and healthUrl: without them deployctl has nothing
          to call healthy, so it refuses every switch rather than guessing an endpoint.  Name the
          units a switch must keep running and the unauthenticated health endpoint they answer on.
        '';
      }
      {
        assertion = config.security.sudo.enable;
        message = ''
          nixflakes.deployctl needs security.sudo.enable: the gate reaches deployctl through the setuid
          copy of sudo under ${config.security.wrapperDir}, and with sudo disabled that copy does not
          exist, so every command from the build VM fails.
        '';
      }
      {
        assertion = !cfg.submit.enable || cfg.buildKey != "";
        message = ''
          nixflakes.deployctl.buildKey is unset, so deployctl cannot ssh into the build VM: it reads
          what the VM runs, and without a key it can only say it does not know.
        '';
      }
    ];

    users.users.deployer = {
      isNormalUser = true;
      home = "/var/lib/deployer";
      # Locked password: key-only, and ssh keys alone cannot run an interactive shell.
      hashedPassword = "*";
      # shellPackage becomes /run/current-system/sw<shellPath>, and writeShellScriptBin sets no
      # shellPath, so the gate is added explicitly.
      shell = gate // {
        shellPath = "/bin/deployctl-gate";
      };
      openssh.authorizedKeys.keys = lib.optional (cfg.publicKey != "") cfg.publicKey;
    };

    # Scope of that sudo rule: deployctl and nothing else.
    security.sudo.extraConfig = ''
      deployer ALL=(root) NOPASSWD: /run/current-system/sw/bin/deployctl
    '';

    # The gate belongs in the system path because /etc/passwd points deployer's shell there.
    # Nothing else goes in it: `deployctl` names its own interpreter and the tools it shells out to
    # (git, nix, ssh, tar, curl, systemctl), so the gate's bare PATH needs nothing more.
    environment.systemPackages = [
      pkgs.deployctl
      gate
    ];

    environment.etc."deployctl/allowlist".text = lib.concatStringsSep "\n" cfg.allowlist + "\n";

    # One `repo<TAB>ref` line per trusted source, read by deployctl's trust route.  The contents
    # are inside `policyDigest`, so a submitted patch cannot add a trusted source to the rules it
    # is vetted against.
    environment.etc."deployctl/trusted-sources" = {
      text = lib.concatStringsSep "\n"
        (map (t: "${t.repo}\t${t.ref}") cfg.trustedSources) + "\n";
    };

    # What deployctl treats as healthy, read out of /etc like the allowlist.  Both are inside
    # `policyDigest`, so a submitted patch cannot move the probe to something that always answers
    # 200 and call that a green health check.
    environment.etc."deployctl/health-units".text =
      lib.concatStringsSep "\n" cfg.healthUnits + "\n";

    environment.etc."deployctl/health-url".text = cfg.healthUrl + "\n";

    environment.etc."deployctl/build-key".text = lib.optionalString (cfg.buildKey != "") (
      cfg.buildKey + "\n"
    );

    # The baseline deployctl diffs candidate trees against, so a force-reinstall or a rewritten
    # history cannot hide a change to a protected path.
    environment.etc."deployctl/deployed-commit".text = cfg.deployedCommit + "\n";

    # The store path, not its contents: deployctl reads the baseline out of here.
    environment.etc."deployctl/deployed-source".text = lib.optionalString (cfg.deployedSource != null) (
      # Interpolation, not `+`: path + string is path concatenation in Nix.
      "${cfg.deployedSource}\n"
    );

    # Keeps the baseline alive for exactly as long as this generation is reachable.  It is not
    # otherwise referenced by the closure, so `nix-collect-garbage` would collect it and every
    # later deploy would fail on a path that no longer exists.
    system.extraDependencies = lib.optionals (cfg.deployedSource != null) [ cfg.deployedSource ];

    # The submit path's rules, read by deployctl out of /etc.  Each is a definition that exists only
    # when submit is on, so a host without that path leaves deployctl nothing to vet a patch against.
    environment.etc."deployctl/submit-max-bytes" = lib.mkIf cfg.submit.enable {
      text = toString cfg.submit.maxBytes + "\n";
    };

    environment.etc."deployctl/denylist" = lib.mkIf cfg.submit.enable {
      text = lib.concatStringsSep "\n" cfg.submit.denylist + "\n";
    };

    # Belongs to the build, which every route runs, so it does not wait on submit being on.
    environment.etc."deployctl/build-max-jobs" = {
      text = toString cfg.buildMaxJobs + "\n";
    };

    # Computed from the running config, so it moves exactly when a protected setting does.
    environment.etc."deployctl/policy-digest" = lib.mkIf cfg.submit.enable {
      text = cfg.policyDigest + "\n";
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0700 root root -"
      "d ${cfg.stateDir}/log 0700 root root -"
      # Where a submitted patch lands before it is vetted, so the bytes never sit somewhere world
      # readable and two submissions cannot overwrite each other.
      "d ${cfg.stateDir}/inbox 0700 root root -"
    ];

    # The rollback itself is systemd-boot's `default`: the gate pins it to the running generation
    # before switching and releases the pin only after health passes, so a reboot — including the
    # guard's — boots the old generation by itself.  Boot activation rewrites loader.conf from the
    # generation that boots, so no boot-time unit or pending file is needed to heal or undo it.
  };
}
