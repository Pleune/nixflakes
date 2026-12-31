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

Everything anonymous and browser-shaped hits the PoW challenge. To require
proof for anonymous clones too, delete the smart-HTTP rule; to protect the
API as well, delete the Authorization rule.

## Bot hardening (thresholds + argon2id)

Anubis ships *no* thresholds with our policy (`{bots} // policy.settings`),
so without the `policy.settings.thresholds` block below it falls back to
`DefaultThresholds` = `legacy-anubis-behaviour` (`weight > 0`, algorithm
`fast`, difficulty = env `DIFFICULTY`). `fast` is a hex-nibble SHA-256 PoW
solvable in milliseconds — headless scraper farms pass instantly (upstream
issue #1153). That is why the thresholds are explicit here:

- `bot-suspicion` (`weight >= 20`) → CHALLENGE `argon2id` difficulty 6.
  Memory-hard: each solve costs real CPU **and RAM**, so a botnet scaling
  out scales its own bill. ~2^6 expected hashes; seconds-to-tens-of-seconds
  on desktop-class hardware (docs recommend argon2id 4 for humans / 6 for
  bots).
- `browser-challenge` (`weight > 0`) → CHALLENGE `argon2id` difficulty 4 —
  a real browser on a phone solves in a few seconds.
- Weight sources: default rules (`generic-browser` Mozilla/Opera +10, AI
  crawler DENYs) plus `weigh-bot-user-agents` +20 for bot/crawler/scrapy/
  headless/requests/okhttp/java-shaped UAs. curl/wget stay cheap for ops;
  missing UA is DENIED by the default `bot/no-user-agent` rule.
- `COOKIE_EXPIRATION_TIME=2h` (env flag `--cookie-expiration-time`): a
  solved challenge buys 2 hours, not the default 7 days, so returning bots
  pay repeatedly while humans re-solve rarely.

Algorithm is policy-only (there is no CLI/env flag for it); `DIFFICULTY` in
`settings` is just the fallback difficulty. Verify policy changes against
the pinned anubis binary in a sandbox before deploying (startup compiles
all CEL and fails activation otherwise).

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
