{ config, lib, pkgs, ... }:

# Host-local deploy: every fleet host CI drives carries `deployctl` and publishes the
# probes the guarded switch reads.  The CI job copies the closure from the buildvm cache,
# then one ssh runs `deployctl --toplevel <path> --sha <rev>`: pin the running generation,
# switch, poll health, and roll back (and purge) if the new system never becomes healthy.
#
# Containers (the LXC fleet) have no ESP, so `bootPin = false` there: no loader pin and no
# timed reboot — a container's reboot is the host's decision — while the switch-back
# rollback stays.  Bare-metal hosts keep the pin and the guard.

let cfg = config.nixflakes.deploy; in
{
  options.nixflakes.deploy = {
    enable = lib.mkEnableOption "host-local deployctl with rollback (the verb CI drives over ssh)";

    healthUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "forgejo" ];
      description = "systemd units that must be active for the switch to count as healthy";
    };

    healthUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "http://127.0.0.1:3000/api/health";
      description = "endpoint answering 2xx/3xx when the host is healthy (null = no endpoint)";
    };

    healthCommand = lib.mkOption {
      type = lib.types.str;
      default = "true";
      example = "curl -fsS http://127.0.0.1:8080/healthz";
      description = "shell command standing in when there is no unit or endpoint to probe";
    };

    guardMinutes = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "minutes until the guard reboot fires if the switch never confirms health";
    };

    bootPin = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "whether this host's next boot is ours to choose (false on containers: no ESP)";
    };

    healthRetries = lib.mkOption {
      type = lib.types.int;
      default = 24;
      description = "health polls after the switch before declaring the new system sick";
    };

    healthWait = lib.mkOption {
      type = lib.types.int;
      default = 5;
      description = "seconds between health polls";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ pkgs.deployctl ];

    environment.etc = {
      # Every file is read once by deployctl at startup (`read_first_line` / `path_list_file`);
      # an empty health-units list is fine because healthCommand always answers as the fallback.
      "deployctl/health-units".text = lib.concatLines cfg.healthUnits;
      "deployctl/health-cmd".text = cfg.healthCommand + "\n";
      "deployctl/boot-pin".text = lib.boolToString cfg.bootPin + "\n";
      "deployctl/guard-minutes".text = toString cfg.guardMinutes + "\n";
      "deployctl/health-retries".text = toString cfg.healthRetries + "\n";
      "deployctl/health-wait".text = toString cfg.healthWait + "\n";
    } // lib.optionalAttrs (cfg.healthUrl != null) {
      "deployctl/health-url".text = cfg.healthUrl + "\n";
    };
  };
}
