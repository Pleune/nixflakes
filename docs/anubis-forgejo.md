# Anubis bot gate in front of Forgejo

`platforms/git.nix` runs Anubis (https://anubis.techaro.lol) as a
proof-of-work bot gate between the public edge and Forgejo on the git
container.

## Topology

```
OPNsense HAProxy (SNI forward for git.pleunetowne.com, unchanged)
  -> nginx      :3000   TLS, PT-Git.crt/key via agenix
  -> anubis     127.0.0.1:8923   PoW gate (plain HTTP)
  -> forgejo    127.0.0.1:3001   PROTOCOL=http (loopback only)
```

The forward-facing port stays **3000**, so the HAProxy forwarder on OPNsense
does not change. SSH (2223) bypasses the gate entirely. The firewall only
opens 3000; Forgejo's 3001 is never reachable from outside the container.

Anubis itself cannot terminate TLS (its listener is plain HTTP only), which
is why nginx owns :3000 with the same PT-Git cert Forgejo used to hold.

## Fail-open

nginx defines `upstream forgejo_gate` with anubis as the primary server and
Forgejo as a `backup`. If anubis dies or wedges (health-check failure 3x in
30 s), nginx talks to Forgejo directly: the gate can never take the site
down by itself. Flip to fail-closed by deleting the backup line.

## ALLOW rules (policy.extraBots, appended after anubis' defaults)

- Git smart-HTTP (`/info/refs`, `/git-upload-pack`, `/git-receive-pack`,
  `/git-upload-archive`) with a git-family UA, `Git-Protocol: version=2`
  and gzip `Accept-Encoding`. Anubis >= 1.28's bundled `clients/git.yaml`
  rule is broken (it demands `Cache-Control: no-cache`, which git only sends
  on the first request — upstream issue #2068), so this replaces it.
  Requires git protocol v2 (git >= 2.26).
- `git-lfs/*` UA (LFS batch/upload endpoints live outside the smart-HTTP
  paths).
- `/runner/api/*` — Actions runners hold long-lived connections and cannot
  solve PoW.
- Any request with an `Authorization` header (API tokens, basic auth).
- `POST /login/oauth/access_token` — server-to-server OIDC exchanges.

Everything anonymous and browser-shaped hits the PoW challenge (difficulty
4). To require proof for anonymous clones too, delete the smart-HTTP rule;
to protect the API as well, delete the Authorization rule.

## Ops notes

- `systemctl status anubis-forgejo nginx` on the git container; anubis logs
  challenges with the remote IP.
- `/robots.txt` is served by anubis (`SERVE_ROBOTS_TXT=true`), so the
  honeypot/iocaine bait links are unaffected — the gate only challenges,
  iocaine still gets its poisoned crawler visits *after* a bot passes PoW.
- Changing this file only takes effect after the git host is rebuilt
  (`nixos-rebuild switch` on it or the deploy flow).

## CEL primitives in anubis 1.29 (cel-go v0.32)

- `headers` is `map(string, string)`; header key checks (`"X" in headers`) are valid
  string-in-map CEL. **Substring matching via `in` is NOT supported** in this cel-go
  (`found no matching overload for '@in' applied to '(string, string)'`) — use
  `.contains(...)` instead. Standard string macros (`endsWith`, `startsWith`) work.
- Policy expressions compile at anubis startup, so a bad expression fails unit
  activation and deploy-rs rolls the whole switch back (host stays on the old
  generation). Validate policies by running the pinned anubis binary with
  `--policy <file> --target http://127.0.0.1:1 --bind 127.0.0.1:<port>` before deploying.

## Secret ownership for nginx TLS

`nginx.service` runs as `User=services.nginx.user` — the master is **not** root —
so `PT-Git.crt`/`PT-Git.key` agenix secrets must set
`owner = config.services.nginx.user`. agenix's default mode 0600 means ownership
is the only read path. A wrong owner surfaces as
`nginx-pre-start: [emerg] cannot load certificate "/run/agenix/PT-Git.crt"` and a
dead port 3000 (OPNsense HAProxy then answers 503 "No server is available").
