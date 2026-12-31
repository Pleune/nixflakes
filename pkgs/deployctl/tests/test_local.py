"""Host-local deploy: the fleet-host verb CI drives over root ssh.

The closure arrives already `nix copy`ed from the buildvm cache, so these scenarios start from
`--toplevel` and exercise what a fleet host does with it: the guarded switch, the generation
ledger purge, the boot-pin opt-out for hosts with no ESP, and the `--rollback` re-entry.
"""

import os
from pathlib import Path

from support import World, captured, outcome, refusal


class LocalWorld(World):
    def setup_method(self):
        super().setup_method()

    def local(self, sha="cafef00d1234"):
        toplevel = self.deploy_toplevel()
        self.tool.local_mode = True
        self.tool.toplevel = toplevel
        self.tool.sha = sha
        return toplevel


class TestLocalDeploy(LocalWorld):
    def test_healthy_local_deploy_records_confirms_and_cancels_guard(self):
        toplevel = self.local()
        captured(self.tool.run_local)

        assert self.running == os.path.realpath(toplevel)
        assert Path(self.tool.state, "commit").read_text().strip() == "cafef00d1234"
        assert Path(self.tool.state, "toplevel").read_text().strip() == os.path.realpath(toplevel)
        log = Path(self.tool.state, "refs.log").read_text().strip().split("\n")
        assert len(log) == 1 and log[0].split("\t")[1] == "cafef00d1234"

        # The tail runs as a transient unit marked --local, and local mode never sshes anywhere:
        # the host itself answers the health probes.
        assert self.saw("systemd-run") and self.saw("--local") and self.saw("--switch-toplevel")
        assert not self.saw("ssh ")
        # The boot pin walked forward only after health confirmed it.
        assert "default nixos-new" in Path(self.tool.boot_conf).read_text()
        assert self.profile_links[-1] == os.path.realpath(toplevel)
        assert not os.path.exists(self.schedule_path)          # guard stood down
        assert not os.path.exists(Path(self.tool.state, "pending-commit"))
        assert not os.path.exists(Path(self.tool.state, "rollback-previous"))

    def test_local_deploy_refuses_when_the_current_host_is_already_unhealthy(self):
        self.local()
        self.healthy = False
        with refusal() as err:
            self.tool.run_local()
        assert "CURRENT system is already unhealthy" in err.getvalue()
        assert self.running == self.gen_old                   # nothing was switched
        assert not self.saw("systemd-run")                    # refusal precedes the handoff

    def test_allow_current_unhealthy_switches_when_the_switch_is_the_fix(self):
        # The git-runner1 case: the probe names gitea-runner units the new system replaces.
        # The waiver skips only the pre-switch gate — the post-switch confirmation still
        # decides, so a switch that does not fix the break still rolls back.
        toplevel = self.local()
        self.healthy = False
        self.after_switch_healthy = True
        self.tool.allow_current_unhealthy = True
        out = captured(self.tool.run_local)
        assert "proceeding despite an unhealthy current system" in out
        assert self.running == os.path.realpath(toplevel)     # the switch happened
        assert Path(self.tool.state, "commit").read_text().strip() == "cafef00d1234"

    def test_allow_current_unhealthy_does_not_waive_the_post_switch_confirmation(self):
        toplevel = self.local()
        self.tool.link_profile(toplevel)                       # the switch lands as a generation
        self.healthy = False                                   # sick before, and still sick after
        self.after_switch_healthy = False
        self.tool.allow_current_unhealthy = True
        with outcome() as err:
            self.tool.run_local()
        assert self.running == self.gen_old                    # rolled back despite the waiver
        assert "rolled back" in err.getvalue()

    def test_sick_new_system_is_rolled_back_and_purged_from_the_ledger(self):
        toplevel = self.local()
        # A previous deploy linked this closure as a generation; it is now the bad one.
        self.tool.link_profile(toplevel)
        assert self.profile_links == [os.path.realpath(toplevel)]
        self.after_switch_healthy = False

        with outcome() as err:
            self.tool.run_local()
        assert self.running == self.gen_old                   # switched back
        assert self.profile_links == []                        # bad generation purged (deploy-rs lesson)
        assert "purged failed generation" in err.getvalue()
        assert "rolled back" in err.getvalue()
        assert "default nixos-old" in Path(self.tool.boot_conf).read_text()
        assert self.saw("shutdown -c")                         # rolled-back-and-healthy stands the guard down

    def test_manual_rollback_returns_to_the_recorded_generation(self):
        toplevel = self.local()
        # The state a failed deploy would leave behind: the bad system running, the ledger holding
        # it, and the rollback pointer naming the good one.
        self.tool.record_rollback(self.gen_old)
        self.tool.link_profile(toplevel)
        self.running = os.path.realpath(toplevel)

        captured(self.tool.do_rollback)
        assert self.running == self.gen_old
        assert self.profile_links == []
        assert "default nixos-old" in Path(self.tool.boot_conf).read_text()

    def test_manual_rollback_refuses_without_a_recorded_generation(self):
        self.local()
        with refusal() as err:
            self.tool.do_rollback()
        assert "no previous generation recorded" in err.getvalue()

    def test_local_deploy_refuses_a_path_that_is_not_a_system_toplevel(self):
        self.tool.local_mode = True
        self.tool.toplevel = self.sibling("not-a-toplevel")   # CI `nix copy` missed the closure
        self.tool.sha = "cafef00d1234"
        with refusal() as err:
            self.tool.run_local()
        assert "is not a system toplevel" in err.getvalue()
        assert "nix copy" in err.getvalue()

    def test_local_deploy_requires_a_commit_to_record(self):
        self.local()
        self.tool.sha = ""
        with refusal() as err:
            self.tool.run_local()
        assert "--toplevel requires --sha" in err.getvalue()
        assert self.running == self.gen_old

    def test_local_deploy_demands_a_published_health_probe(self):
        self.local()
        for probe in (self.tool.health_units_file, self.tool.health_url_file,
                      self.tool.health_cmd_file):
            try:
                os.remove(probe)
            except FileNotFoundError:
                pass
        with refusal() as err:
            self.tool.run_local()
        assert "no health probe published" in err.getvalue()
        assert "nixflakes.deploy" in err.getvalue()

    def test_health_command_stands_in_for_a_host_with_no_url(self):
        self.local()
        os.remove(self.tool.health_url_file)
        Path(self.tool.health_cmd_file).write_text("true\n")
        assert self.tool.api_answer() == "ok"
        assert self.saw("true")

    def test_units_alone_are_health_with_no_endpoint_or_command(self):
        """The git-runner1 fleet shape: `healthUnits` configured, nothing HTTP.  api_answer
        documents `''` for "no endpoint configured", and health_problems used to index that
        empty string (`answer[0]`) and crashed the deploy instead of calling the host healthy."""
        self.local()
        Path(self.tool.health_url_file).unlink(missing_ok=True)
        Path(self.tool.health_cmd_file).unlink(missing_ok=True)
        assert self.tool.api_answer() == ""
        assert self.tool.health_problems() == []

    def test_first_deploy_to_a_wrapperless_host_uses_the_toplevel_wrapper(self):
        """The migration shape: the *running* system predates deployctl, so the gate wrapper is
        not in /run/current-system yet — but the closure being deployed has an executable
        `sw/bin/deployctl`.  gate_binary must take that instead of refusing the first deploy."""
        import sys
        import tempfile
        import support
        toplevel = self.local()
        wrapper = Path(toplevel) / "sw" / "bin" / "deployctl"
        wrapper.parent.mkdir(parents=True, exist_ok=True)
        wrapper.write_text("#!/bin/sh\nexit 0\n")
        wrapper.chmod(0o755)
        missing = str(Path(tempfile.mkdtemp()) / "deployctl")
        saved = support.deployctl.GATE_WRAPPER
        support.deployctl.GATE_WRAPPER = missing
        try:
            assert support.deployctl.gate_binary(missing + ".py", toplevel) == str(wrapper)
        finally:
            support.deployctl.GATE_WRAPPER = saved


class TestUnpinnedHost(LocalWorld):
    """An LXC container has no ESP: `nixflakes.deploy.bootPin = false` opts the host out of
    the boot pin and the timed reboot, keeping the switch-back rollback instead."""

    def setup_method(self):
        World.setup_method(self, DEPLOYCTL_BOOT_PIN="false\n")

    def test_host_without_a_boot_pin_skips_guard_pin_and_proves_nothing(self):
        toplevel = self.local()
        captured(self.tool.run_local)

        assert self.running == os.path.realpath(toplevel)
        assert not self.saw("reboot --when")                   # an unarmed guard cannot walk anything back
        assert not self.saw("switch-to-configuration boot")    # no loader entry installed
        assert "default nixos-*" in Path(self.tool.boot_conf).read_text()  # loader untouched
        assert Path(self.tool.state, "commit").read_text().strip() == "cafef00d1234"
        assert self.saw("systemd-run")                         # the switch tail still survives ssh death
