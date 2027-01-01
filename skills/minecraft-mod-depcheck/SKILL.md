---
name: minecraft-mod-depcheck
description: Use when assembling Minecraft modpacks — resolves mod version compatibility from jar metadata.
---

# Minecraft mod dependency checker

`scripts/depcheck.py` (stdlib-only, no deps) assembles a Fabric mod set and verifies every
mod's declared `depends`/`breaks`/`conflicts` from its own `fabric.mod.json` (or
`quilt.mod.json`), including nested jar-in-jar modules (`META-INF/jars/`). Version ranges
use Fabric/maven semantics: `~26.3` series match, `>=0.9.3-beta.3` prerelease ordering,
`0.9.x` wildcards, exact pins, `+mc26.3` build-metadata suffix ignored.

## Usage

```
python3 scripts/depcheck.py --mrpack <slug-or-.mrpack> [--pack-version ID]
    [--add <version-id> ...] [--auto <mod-slug> ...] [--dir <folder> ...]
    [--mc VER] [--mc-loader VER] [--channel default|latest|any] [--list] [--json]
```

- `--mrpack` Modrinth pack slug downloads the newest release's `.mrpack` (its jar files are
  fetched to the cache dir, default `~/.cache/depcheck`). `--pack-version` pins a version id
  (packs' newest release can target an older MC — check `game_versions` first).
- `--auto <slug>` picks the **newest version whose constraints keep the whole set
  compatible**: iterates newest→oldest for the pack's MC + fabric and takes the first pass.
  Use `--channel any` to include beta builds. Reports the chosen version id per slug.
- `--add <id>` adds an exact Modrinth version id (8-char, from `/project/<slug>/version`).
- `--dir` checks a real installed mods folder (jars + optional `modrinth.index.json`).
- Exit 0 = compatible; exit 1 prints per-mod CONFLICTS lines (loader-style messages).

## Notes

- Non-enforced nested `depends` mismatches print as NOTE, not conflict (the loader merges
  jar-in-jar classpaths and does not enforce nested deps — e.g. lithium wanting
  mixinextras >=0.5.5 while shipping 0.5.4 works fine).
- `--auto` resolves greedily in argument order; an earlier pick can box out a later slug —
  unresolved slugs are listed at exit, retry with `--add` exact ids for the pinned ones.
- Modrinth API is `https://api.modrinth.com/v2`, no auth; jar JSON needs
  `json.loads(..., strict=False)` (control chars in bytecode-adjacent files).
