#!/usr/bin/env python3
"""depcheck.py — Minecraft Fabric modpack/jar dependency compatibility checker.

Resolves every mod's declared depends/breaks/conflicts (from fabric.mod.json /
quilt.mod.json inside each jar, including nested jar-in-jar modules) against
the assembled set using Fabric-style maven version ranges.

Inputs (any combination):
  --mrpack SPEC      pack: local .mrpack path, or Modrinth pack slug
                     (slug downloads the newest release; --pack-version pins a version id)
  --add ID...        extra mod: explicit Modrinth version id (e.g. fs5l9Q1U)
  --auto SLUG...     extra mod by slug: tries newest-to-oldest versions and picks
                     the first whose depends/breaks keep the WHOLE set compatible
  --dir DIR...       local folder(s) of .jar files (mods + optional modrinth.index.json)
  --mc VER           minecraft version when no mrpack is given (e.g. 26.3)
  --loader VER       fabric-loader version when no mrpack is given
  --list             print id/version/depends/breaks of every mod
  --json             machine-readable output

Examples:
  python3 depcheck.py --mrpack everything-voxy --auto sodium-extra better-block-entities --channel any
  python3 depcheck.py --mrpack pack.mrpack --add fs5l9Q1U --dir ~/minecraft/mods
  python3 depcheck.py --dir ~/minecraft/mods --mc 26.3 --mc-loader 0.20.1
"""
import json, sys, os, re, zipfile, io, argparse, urllib.request, urllib.parse

API = "https://api.modrinth.com/v2"
QUAL_RANK = {"alpha": 1, "beta": 2, "rc": 3, "snapshot": 5, "final": 4, "sp": 6}

def http(url, binary=False):
    req = urllib.request.Request(url, headers={"User-Agent": "depcheck"})
    data = urllib.request.urlopen(req).read()
    return data if binary else json.loads(data.decode())

# ---------- maven-style version parsing ----------
class V:
    def __init__(self, s):
        self.raw = str(s)
        parts = re.split(r"[.\-]+", self.raw.split("+")[0])
        self.nums, self.quals = [], []
        for p in parts:
            if p.isdigit() and not self.quals: self.nums.append(int(p))
            else: self.quals.append(p)
    def qkey(self):
        return [(0, int(q), "") if q.isdigit() else (QUAL_RANK.get(q, 5), 0, q) for q in self.quals]
    def cmp(self, o):
        n = max(len(self.nums), len(o.nums))
        a = self.nums + [0]*(n-len(self.nums)); b = o.nums + [0]*(n-len(o.nums))
        if a != b: return -1 if a < b else 1
        ka, kb = self.qkey(), o.qkey()
        if not ka and not kb: return 0
        if not ka: return 1          # release sorts above prereleases
        if not kb: return -1
        n = max(len(ka), len(kb)); ka += [(0,0,"")]*(n-len(ka)); kb += [(0,0,"")]*(n-len(kb))
        return -1 if ka < kb else (1 if ka > kb else 0)
    def prefix_match(self, bound):   # ranges ending '-' (0.9.3- matches 0.9.3-beta.1)
        n = len(bound.nums)
        return self.nums[:n] == bound.nums or self.cmp(bound) >= 0

def match_token(tok, v):
    tok = tok.strip()
    if tok in ("*", "x", ""): return True
    if tok.startswith("~"): return v.prefix_match(V(tok[1:]))   # fabric "~26.3" = same series
    for op in (">=", "<=", ">", "<", "="):
        if tok.startswith(op):
            body = tok[len(op):]; bound = V(body)
            if op == "=":  return v.cmp(bound) == 0
            if op == ">=": return v.prefix_match(bound) if body.endswith("-") else v.cmp(bound) >= 0
            if op == "<=": return v.cmp(bound) <= 0
            if op == ">":  return v.cmp(bound) > 0
            if op == "<":  return v.cmp(bound) < 0
    if "x" in tok:                    # dotted wildcard 0.9.x
        head = re.sub(r"[.\-]?x.*", "", tok); b = V(head)
        return v.nums[:len(b.nums)] == b.nums
    return v.cmp(V(tok)) == 0

def spec_ok(spec, v):
    """list = OR of alternatives; string = OR of comma clauses; clause = AND of interval tokens."""
    for alt in (spec if isinstance(spec, list) else [spec]):
        ok = True
        for clause in str(alt).split(","):
            for tok in clause.split():
                if not match_token(tok, v): ok = False; break
            if not ok: break
        if ok: return True
    return False

# ---------- jar metadata (incl. jar-in-jar) ----------
def read_meta(data):
    try: z = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile: return None
    fm = None
    for mf in ("fabric.mod.json", "quilt.mod.json"):
        if mf in z.namelist():
            fm = json.loads(z.read(mf), strict=False)
            fm = fm.get("quilt_metadata", fm) if mf == "quilt.mod.json" else fm
            break
    nested = {}
    for name in z.namelist():
        if name.endswith(".jar") and name.startswith(("META-INF/jars/", "META-INF/jarjar/")):
            try:
                nzf = zipfile.ZipFile(io.BytesIO(z.read(name)))
                for mf in ("fabric.mod.json", "quilt.mod.json"):
                    if mf in nzf.namelist():
                        nfm = json.loads(nzf.read(mf), strict=False)
                        nfm = nfm.get("quilt_metadata", nfm) if mf == "quilt.mod.json" else nfm
                        if nfm.get("id"): nested[nfm["id"]] = nfm.get("version") or "?"
            except Exception: pass
    if fm is None: return None
    return {"id": fm.get("id"), "version": fm.get("version"),
            "depends": fm.get("depends") or fm.get("depends_on") or {},
            "breaks": (fm.get("breaks") or {}) | (fm.get("conflicts") or {}),
            "nested": nested}

class Mod:
    def __init__(self, source, data):
        self.source = source
        meta = read_meta(data)
        self.id = meta and meta["id"]; self.version = (meta or {}).get("version") or "?"
        self.depends = (meta or {}).get("depends", {}); self.breaks = (meta or {}).get("breaks", {})
        self.nested = (meta or {}).get("nested", {})

# ---------- sources ----------
def mrpack_data(spec, cache, pack_version=None, mc=None):
    """Returns (index dict, {})."""
    if spec.endswith(".mrpack") and os.path.exists(spec):
        z = zipfile.ZipFile(spec)
        return json.loads(z.read("modrinth.index.json"), strict=False), {}
    vv = http(f"{API}/project/{spec}/version?algorithm=recent")
    vv = [v for v in vv if v.get("dependencies")] or vv
    if mc:                                  # packs' newest release may target older MC
        vv = [v for v in vv if mc in v["game_versions"]] or vv
    vv.sort(key=lambda v: v["date_published"])
    chosen = next((v for v in reversed(vv) if v["id"] == pack_version), vv[-1]) if pack_version else vv[-1]
    url = chosen["files"][0]["url"]
    os.makedirs(cache, exist_ok=True)
    dest = os.path.join(cache, os.path.basename(urllib.request.unquote(url)) if hasattr(urllib.request,"unquote") else url.split("?")[0].split("/")[-1])
    data = http(url, binary=True)
    z = zipfile.ZipFile(io.BytesIO(data))
    return json.loads(z.read("modrinth.index.json"), strict=False), {}

def download_modrinth_version(spec, cache, mc=None, loaders=("fabric",), channel="default"):
    if re.fullmatch(r"[A-Za-z0-9]{8}", spec):
        vv = http(f"{API}/version/{spec}")
    else:                                   # slug -> newest matching version
        vv = newest_mod_version(spec, mc, loaders, channel)
    os.makedirs(cache, exist_ok=True)
    url = next(f["url"] for f in vv["files"])
    name = urllib.parse.unquote(url.split("/")[-1])
    dest = os.path.join(cache, name)
    if os.path.exists(dest):
        return vv, open(dest, "rb").read()
    data = http(url, binary=True)
    with open(dest, "wb") as fh: fh.write(data)
    return vv, data

def newest_mod_version(slug, mc, loaders, channel="default"):
    vs = http(f"{API}/project/{slug}/version?algorithm=recent")
    vs = [v for v in vs if (not mc or mc in v["game_versions"])
          and (not loaders or any(l in v["loaders"] for l in loaders))
          and (channel == "latest" or v.get("version_type", "default") == channel or channel == "any")]
    vs.sort(key=lambda v: v["date_published"])
    if not vs: raise ValueError(f"no {mc}/{loaders} build found for '{slug}'")
    return vs[-1]

def compatible_versions(slug, mc, loaders, channel="any"):
    try:
        vs = http(f"{API}/project/{slug}/version?algorithm=recent")
    except urllib.error.HTTPError:
        return []                                   # unknown slug -> unresolved, not a crash
    vs = [v for v in vs if (not mc or mc in v["game_versions"])
          and (not loaders or any(l in v["loaders"] for l in loaders))
          and (channel == "latest" or channel == "any" or v.get("version_type", "default") == channel)]
    vs.sort(key=lambda v: v["date_published"], reverse=True)   # newest first
    return vs

def version_violates(candidate_mod, current_mods, provided, mc=None, loader=None):
    """True if candidate's constraints clash with current_mods (either direction)."""
    byid = {m.id: m for m in current_mods if m.id}
    for dep_id, spec in candidate_mod.depends.items():
        if dep_id == "java": continue
        if dep_id == "minecraft":
            if mc and not spec_ok(spec, V(mc)): return True
            continue
        if dep_id == "fabricloader":
            if loader and not spec_ok(spec, V(loader)): return True
            continue
        other = byid.get(dep_id)
        if other is not None:
            if not spec_ok(spec, V(other.version)): return True
        elif dep_id not in provided: return True
    for brk_id, spec in candidate_mod.breaks.items():
        other = byid.get(brk_id)
        if other is not None and spec_ok(spec, V(other.version)): return True
    for m in current_mods:
        if m.id == candidate_mod.id: continue
        spec = m.breaks.get(candidate_mod.id)
        if spec is not None and spec_ok(spec, V(candidate_mod.version)): return True
    return False

# ---------- index parsing ----------
def index_files(index, cache):
    deps = index.get("dependencies") or {}
    mc = deps.get("minecraft") or (index.get("gameVersions") or [None])[0]
    loader = deps.get("fabric-loader") or (index.get("loaderVersions") or {}).get("fabric-loader")
    jars = {}
    for f in index.get("files", []):
        path = f.get("path", "")
        if not path.endswith(".jar"): continue
        env = (f.get("env") or {})
        dl = f.get("downloads") or []
        url = dl[0] if dl and isinstance(dl[0], str) else (dl[0]["url"] if dl else None)
        if url is None: continue
        os.makedirs(os.path.join(cache, os.path.dirname(path) or "."), exist_ok=True)
        dest = os.path.join(cache, path)
        if not os.path.exists(dest):
            with open(dest, "wb") as fh: fh.write(http(url, binary=True))
        jars[path] = open(dest, "rb").read()
    return mc, loader, jars

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mrpack", help="local .mrpack path or Modrinth pack slug")
    ap.add_argument("--pack-version", help="pack version id (with slug)")
    ap.add_argument("--add", nargs="*", default=[], help="modrinth version ids (explicit)")
    ap.add_argument("--auto", nargs="*", default=[], help="mod slugs: pick newest version that keeps the whole set compatible")
    ap.add_argument("--dir", nargs="*", default=[], help="local dirs of jars")
    ap.add_argument("--mc", help="minecraft version override")
    ap.add_argument("--mc-loader", help="fabric-loader version override")
    ap.add_argument("--channel", default="default", choices=["default","latest","any"],
                    help="version type preferred when resolving slugs")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--cache", default=os.path.join(os.path.expanduser("~"), ".cache", "depcheck"))
    args = ap.parse_args()

    index, mc, loader = None, args.mc, args.mc_loader
    mods = []
    if args.mrpack:
        index, _ = mrpack_data(args.mrpack, args.cache, args.pack_version, args.mc)
        imc, iloader, jars = index_files(index, args.cache)
        mc = mc or imc; loader = loader or iloader
        mods += [Mod(p, d) for p, d in jars.items()]
    for d in args.dir:
        for root, _, files in os.walk(d):
            for fn in files:
                if fn.endswith(".jar"):
                    m = Mod(os.path.join(root, fn), open(os.path.join(root, fn), "rb").read())
                    if m.id: mods.append(m)
    for spec in args.add:
        vv, data = download_modrinth_version(spec, args.cache, mc, ("fabric",), args.channel)
        m = Mod(f"modrinth:{vv['id']}", data)
        if m.id: mods.append(m)

    unresolved = []
    if args.auto:
        base = [m for m in mods if m.id]
        for slug in args.auto:
            prov = {}
            for m in base:
                for nid, nver in m.nested.items():
                    if nid not in prov or V(nver).cmp(V(prov[nid])) > 0: prov[nid] = nver
            have = {m.id: m.version for m in base}
            chosen, already = None, False
            for vv in compatible_versions(slug, mc, ("fabric",), args.channel):
                _, data = download_modrinth_version(vv["id"], args.cache, mc, ("fabric",), args.channel)
                cm = Mod(f"modrinth:{vv['id']}", data)
                if not cm.id: continue
                if cm.id in have:
                    print(f"auto: {slug} already in set ({have[cm.id]})"); already = True; break
                if not version_violates(cm, base, prov, mc, loader):
                    chosen = (vv, cm); break
            if chosen:
                base.append(chosen[1]); mods.append(chosen[1])
                print(f"auto: {slug} -> {chosen[1].version} (version id {chosen[0]['id']})")
            elif not already:
                unresolved.append(slug)

    if unresolved:
        print("UNRESOLVED (no version keeps the set compatible):", ", ".join(unresolved))
        sys.exit(1)

    byid = {}
    for m in mods:
        if m.id: byid[m.id] = m           # later sources win (--add/--dir override pack)
    final = list(byid.values())
    provided = {}
    for m in final:
        for nid, nver in m.nested.items():
            if nid not in provided or V(nver).cmp(V(provided[nid])) > 0: provided[nid] = nver

    problems, notes = [], []
    for m in final:
        for dep_id, spec in m.depends.items():
            if dep_id in ("java",): continue
            if dep_id == "minecraft":
                if mc and not spec_ok(spec, V(mc)):
                    problems.append(f"{m.id} {m.version}: needs minecraft {spec!r}, target is {mc}")
                continue
            if dep_id == "fabricloader":
                if loader and not spec_ok(spec, V(loader)):
                    problems.append(f"{m.id} {m.version}: needs fabric-loader {spec!r}, target is {loader}")
                continue
            other = byid.get(dep_id)
            if other:
                if not spec_ok(spec, V(other.version)):
                    problems.append(f"{m.id} {m.version}: needs {dep_id} {spec!r}, found {other.version}")
            elif dep_id in provided:
                if not spec_ok(spec, V(provided[dep_id])):
                    notes.append(f"{m.id} {m.version}: wants nested {dep_id} {spec!r}, embedded {provided[dep_id]} (not enforced by loader)")
            else:
                problems.append(f"{m.id} {m.version}: MISSING dependency '{dep_id}' (needs {spec!r})")
        for brk_id, spec in m.breaks.items():
            other = byid.get(brk_id)
            if other and spec_ok(spec, V(other.version)):
                problems.append(f"{m.id} {m.version}: BREAKS {brk_id} {spec!r}, found {other.version}")

    if args.list:
        for m in sorted(final, key=lambda m: m.id or ""):
            print(f"{m.id} {m.version}  <- {m.source}")
            for k, v in m.depends.items(): print(f"    depends {k}: {v}")
            for k, v in m.breaks.items(): print(f"    breaks {k}: {v}")
    if args.json:
        print(json.dumps({"mc": mc, "loader": loader, "mods": {m.id: m.version for m in final},
                          "problems": problems, "notes": notes}, indent=1))
    else:
        print(f"{len(final)} mods, minecraft {mc}, fabric-loader {loader}")
        for n in notes: print("NOTE:", n)
        if problems:
            print(f"CONFLICTS ({len(problems)}):")
            for p in problems: print("  -", p)
            sys.exit(1)
        print("OK: all depends/breaks satisfied")

if __name__ == "__main__":
    main()
