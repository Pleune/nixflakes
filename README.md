## Setting up with Lanzaboote (secure-boot)

1. Disable secure boot and install NixOS
2. Install system from this flake e.g. `sudo nixos-rebuild switch --flake .#surface`
3. Generate secure boot keys with `sudo sbctl create-keys`
4. Enroll the keys with `sudo sbctl enroll-keys`
5. Reboot

## Bootstrap fresh system (WSL)

```bash
nix shell nixpkgs#git --extra-experimental-features "nix-command flakes"
git clone https://git.pleunetowne.com/mitchpleune/nixflakes.git && cd nixflakes
sudo nixos-rebuild switch --flake .#wsl
```

Then from a new tab, confirm that NixOS still works with `nixos -d nixos -u mitch`. If so, restart WSL

```powershell
wsl --shutdown
```

Then Re-open your nix tab, and transfer the repo over to the new user directory

```bash
sudo mv /home/nixos/nixflakes .
sudo chown -R $USER:users nixflakes/
sudo rm -rf /home/nixos
```

## Running custom Neovim
```bash
nix run git+https://git.pleunetowne.com/mitchpleune/nixflakes.git#mitchvim --option substituters "https://nix.pleunetowne.com/?trusted=1"
```

## Agent sandbox

`agent-sandbox` runs an executable with Pi's shared development-sandbox policy:

```bash
agent-sandbox some-command --some-option 'an argument'
agent-sandbox bash -c 'some-command | another-command'
```

Arguments are forwarded unchanged, not interpreted as shell syntax. Aliases,
functions, pipelines, and redirections require an explicit shell. This does not
provide sudo-style privilege escalation. No command exits with status 64; a
missing executable exits with 127 and a non-executable command with 126. Sandbox
setup errors fail closed, without running the command on the host.

The prefix command is installed alongside Pi by the Home Manager configuration.
With this flake's overlay, packages can also be sandboxed at installation time:

```nix
# NixOS
environment.systemPackages = [
  pkgs.agent-sandbox
  (pkgs.agent-sandbox.wrap pkgs.some-package)
];

# Home Manager
home.packages = [ (pkgs.agent-sandbox.wrap pkgs.some-package) ];
```

The wrapped package retains every executable name in its selected `bin` output,
including executable symlink aliases. Each entry invokes the original executable
by absolute path inside the sandbox. Non-bin assets and the usual profile outputs
are projected into the wrapper; metadata such as `mainProgram` is retained.
Separate non-bin output attributes remain accessible. Packages without executable
files in the selected bin output fail the build with an explanatory error.
Use `wrapped.unwrapped` to access the original package. `wrapped.override` applies
to the original package and rewraps it; `wrapped.overrideAttrs` adjusts the wrapper
itself (customize the original before wrapping to change its build).

The policy keeps cwd writable, provides an ephemeral `/tmp/pi-home` and XDG
folders, filters PATH/environment, shares networking, and exposes host GPUs.
GPU access binds `/dev/dri` plus any host `/dev/kfd` and `/dev/nvidia*` nodes,
and replaces `/sys` with a tmpfs holding only the read-only `/sys/dev`,
`/sys/bus`, `/sys/class`, and `/sys/devices` views, so Vulkan, EGL, VA-API,
ROCm, and CUDA work while debugfs, securityfs, and firmware stay out. Every
binding is guarded on the host path existing, so GPU-less hosts and drivers
without `/dev/dri` (NVIDIA without `nvidia-drm`) are unaffected. Device access
still follows host node permissions, and driver userspace comes from the
already-visible `/run/opengl-driver`. It forwards the existing
`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GOOGLE_API_KEY`, `MISTRAL_API_KEY`,
`DEEPSEEK_API_KEY`, and `XAI_API_KEY` allowlist.

Git identity follows the host: `~/.config/git` (or a legacy `~/.gitconfig`) is
mounted read-only at the same path inside the jail, so `user.name`, `user.email`,
`delta` settings, and ignore/attributes files work unchanged. The mount is
read-only, so `git config --global` inside the sandbox fails instead of rewriting
host configuration. Pass `--global` writes belong on the host. Pi-specific state mounts and the RTK
PATH addition are **not** added by the generic launcher. The underlying jail
builder may cache generated passwd/group files in host `~/.local/share/jail.nix`
during setup; command HOME itself remains ephemeral. Nix-profile executable
paths are resolved; PATH directories resolving inside the host home are dropped.
As with Pi, the jail builder supplies coreutils ahead of the caller's PATH.

This is a permissive development sandbox, **not a hermetic secret boundary**:
much of the host filesystem (including the Nix store) is readable, the network is
available, the GPU is usable, and starting in a home directory exposes that cwd
read-write. Do not start it in your entire home directory when you want home
isolation. Desktop
entries and service launchers are not rewritten; direct original store paths
remain usable outside the sandbox. GUI programs and commands needing additional
credentials, host sockets, or persistent state may not work with this policy.

Build just the launcher without activating Home Manager:

```bash
nix build --no-link .#legacyPackages.x86_64-linux.agent-sandbox
```

The build-time layout checks and host-side runtime checks can be run separately:

```bash
nix build --no-link .#legacyPackages.x86_64-linux.agent-sandbox.tests.layout
sandbox=$(nix build --no-link --print-out-paths .#legacyPackages.x86_64-linux.agent-sandbox)
fixture=$(nix build --no-link --print-out-paths .#legacyPackages.x86_64-linux.agent-sandbox.tests.fixture)
bash=$(nix eval --raw .#legacyPackages.x86_64-linux.runtimeShell)
python3 pkgs/agent-sandbox/test.py "$sandbox" "$fixture" "$bash"
```

Runtime tests require working Bubblewrap/user namespaces and should be launched
from the repository, not from all of HOME.

## Inference stack (ai + llm)

`ai` runs Strata (`nixflakes.services.strata` in `platforms/ai.nix`), serving the Gyro-M
quant OpenAI- and Anthropic-compatible on `http://ai.home.pleunetowne.com:8080/v1`. It
serves the LAN without an API key (`allowUnauthenticated`), so `allowedHosts` names the
domain callers use and `openFirewall` opens the port. The first start downloads the quant
into `/var/lib/strata` and builds the memory-mapped pack, so the first converge after a
deploy is slow.

`llm` hosts Hermes Agent (`services.hermes-agent`, via the upstream flake's NixOS module
imported in `platforms/llm.nix`): the `hermes` CLI on the system PATH, state under
`/var/lib/hermes`, and `hermes serve` on `127.0.0.1:9119` for Hermes Desktop. Hermes does
not run a model itself; its `strata` provider points at the endpoint above.

```bash
nix build --no-link .#packages.x86_64-linux.hermes-agent
nix build --no-link .#nixosConfigurations.llm.config.system.build.toplevel
```

The `hermes-agent` input is pinned to the unmerged PR branch
`github:NousResearch/hermes-agent/pull/152542/head`: that head commit is the only place
`nix/pm-packages.nix` version-gates the patchelf PR672 backport, which otherwise applies a
0.19.x-only patch to this repo's patchelf 0.15.2 and fails every pm tool package. Switch
the url back to `github:NousResearch/hermes-agent` once the PR lands on main.

## Matrix homeserver (`matrix`)

`matrix` runs a Tuwunel homeserver (`services.matrix-tuwunel` — Rust + RocksDB, the maintained
Conduit successor; Synapse's Python+Postgres footprint is overkill for a homelab container) on
`https://matrix.pleunetowne.com`. nginx on that FQDN serves Element Web (pre-configured to talk to
this homeserver), the `/.well-known/matrix/client` + `/server` discovery files (`client` carries
the CORS header the spec asks for), and proxies `/_matrix`, websockets included, to Tuwunel on
loopback. Federation rides on 443 because `/.well-known/matrix/server` delegates
`matrix.pleunetowne.com` to port 443, so 443 is the only opened port: 8448 stays closed and
`forceSSL`'s port-80 redirect is unreachable.

Registration is token-gated: the secret `matrix_registration.env.age` holds a systemd-style env
line `TUWUNEL_GLOBAL__REGISTRATION__TOKEN=<token>` fed to Tuwunel through `environmentFile`. A
token *file* would not work (`DynamicUser` cannot read a root-owned agenix path) and `settings`
would write the token into the world-readable `tuwunel.toml` in the Nix store. The token must
exist before boot — Tuwunel refuses to start with registration enabled and no token. TLS uses the
usual `PT-Matrix.crt/key` agenix pair.

The package carries two workarounds (`platforms/matrix.nix` comment): nixpkgs' cargo setup hook
always exports `AWS_LC_SYS_USE_SYSTEM=1` and a `JEMALLOC_OVERRIDE` pointing at a nonexistent
sentinel, while nixpkgs' per-crate fixes for those only apply to the legacy `buildRustCrate` path.
So `aws-lc` is re-added to Tuwunel's `buildInputs`, and the `jemalloc`/`ldap` build features are
turned off.

```bash
nix build --no-link .#nixosConfigurations.matrix.config.system.build.toplevel
```

Before deploy: provision the `matrix.home.pleunetowne.com` container, point
`matrix.pleunetowne.com` DNS at it, and add `PT-Matrix.crt/key` plus
`matrix_registration.env.age` to the secrets repo, each encrypted for the container's host key —
`nas.matrix` in `secrets.nix`, next to the other container deploy keys.

## Deploy to all nix homelab components
```bash
# optional update
nix flake update

# builds and deploys to every nix host
nix develop . -c deploy
```

## Deploy `ai` from the Hermes agent
`ai` runs the Hermes agent, and that agent's shell is a qemu guest (`buildvm`) rather than the host.
It clones and edits this flake there, then asks for a switch through the `deploy-ai` gate, which
builds in the guest, health-probes, switches, and rolls itself back on failure. No `nixos-rebuild` on
`ai`. See [docs/hermes-agent-flake-deploy.md](docs/hermes-agent-flake-deploy.md) for the design and
limits, [docs/buildvm-ai-setup.md](docs/buildvm-ai-setup.md) for the operator steps, and
`skills/deploy-ai/SKILL.md` for the agent-side instructions.

## Errata
`nix build --rebuild nixpkgs#gitMinimal` tests sometimes randomly fail on ZFS. higher disk priority and higher ulimit seems to help, but does not fix it.

## TODO

- Change VMs to be very swappy since most times swap will be ram-compressed-cached and very fast

# Notes

If font is broken after an update:
```bash
rm -r ~/.cache/fontconfig
fc-cache -vr
```
