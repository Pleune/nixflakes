#!/usr/bin/env python3
"""Chunk a build: heavy packages get low cores, everything else gets full cores.

Walks the toplevel derivation graph, collects drvs whose outputs are NOT valid
(= the build queue), and splits it into segments keyed by each heavy package's
TOP DERIVATION (HEAVY_SETTINGS, CUDA variants throttled):

  1. light pre-pass — the dependency cone minus the heavy closure, full cores,
     one invocation;
  2. one segment per heavy drv, topologically ordered (CUDA opencv before CUDA
     ort), each its own `nix-store --realise` with its own `--option cores`;
  3. toplevel at full cores.

`cores` is a RUNTIME option, so splitting the queue across invocations changes
zero derivation hashes — cache hit rates untouched.

Usage: chunk-build.py <toplevel.drv | flake-installable> [heavy_cores=4] [light_cores=12] [--run]
  A toplevel .drv path is walked directly; anything else (e.g.
  '.#nixosConfigurations.immich.config.system.build.toplevel') is resolved
  to its .drv via `nix eval --raw …drvPath`.  With --run the emitted
  commands are executed in order (light pass, heavy segments, toplevel).
"""
import json, os, re, subprocess, sys

# Per-package build settings, keyed by the drv's top derivation name.
# `cores` = proven-safe parallelism on the 8 GiB buildvm; `cuda` = setting when
# the drv actually references CUDA (the drv text mentions nvcc/cudatoolkit),
# since CUDA translation units are the memory-heavy ones.  Evidence: torch
# cc1plus OOM-killed at high cores and passed at 4 (w15); CUDA ort repro-failed
# at cores 8 (nvcc internal error on CUTLASS/TMA kernels) and passed at 4
# ([3492/3492], 0 kills); CUDA opencv passed at 4.  llvm/rustc/node have no
# cores-8 evidence (they always substituted from cache) -> stay at 4.
# Deliberately narrow: only compilers/links with multi-GB *within-package*
# parallelism (ninja/cmake/make -j), not cheap wrappers named rustc-*/llvm-*.
HEAVY_SETTINGS = {
    r"^python3\.\d+-torch\b":       {"cores": 4, "cuda": 4},  # ninja -j6 OOM-killed cc1plus in torch_cpu @ [1806/3415]
    r"^python3\.\d+-torchvision\b": {"cores": 8, "cuda": 4},  # small C++ ext build
    r"^onnxruntime\b":              {"cores": 8, "cuda": 4},  # CUDA xqa: multi-GB cicc at once; cores 8 repro-fails
    r"^opencv\b":                   {"cores": 8, "cuda": 4},  # two concurrent compiles OOM-froze guest; CUDA nvcc heavy
    r"^llvm-\d":                    {"cores": 4, "cuda": 4},  # LLVM link: GBs resident per parallel link
    r"^rustc-\d":                   {"cores": 4, "cuda": 4},  # rust codegen units (excludes rustc-wrapper)
    r"^node\d|^node_v":             {"cores": 4, "cuda": 4},  # V8 build
}

def cores_for(drv_path, fallback, text=None):
    """the package-appropriate cores setting for one heavy drv."""
    name = drv_name(drv_path)
    for pat, s in HEAVY_SETTINGS.items():
        if re.match(pat, name):
            raw = text if text is not None else open(drv_path).read()
            return str(s["cuda"] if "cuda" in raw.lower() else s["cores"])
    return str(fallback)

OUT_TUPLE_RE = re.compile(r'\("([^"]*)","(/nix/store/[^"]+)","[^"]*","[^"]*"')
IN_RE = re.compile(r'"/nix/store/[^"]+\.drv"')

def parse(drv_path):
    """return (output_paths, input_drv_paths) for classic or structured drvs.

    Classic drvs list outputs as header tuples ("name","path","hash","size")
    and inputs as ("/x.drv",["outs"]) tuples — match structurally so builder
    script paths and escaped in-script strings can't leak in.
    """
    raw = open(drv_path).read()
    if raw.startswith("Derive("):
        header = raw.splitlines()[0]
        outs = [p for (_n, p) in OUT_TUPLE_RE.findall(header)]
        inputs = [m[1:-1] for m in IN_RE.findall(header)]
        return outs, inputs
    try:
        j = json.loads(raw)
    except Exception:
        return [], []
    drvs = j.get("derivations", j)
    outs, ins = [], []
    for d in drvs.values():
        if not isinstance(d, dict):
            continue
        o = d.get("outputs") or {}
        for v in (o.values() if isinstance(o, dict) else o):
            if isinstance(v, dict) and "path" in v:
                outs.append(v["path"])
        ins.extend(d.get("inputDrvs") or d.get("dependencies") or [])
    return outs, ins

def drv_name(drv_path):
    return os.path.basename(drv_path).split("-", 1)[1].rsplit(".drv", 1)[0]

def is_valid(path):
    return os.path.exists(path)  # local VM: existence == valid

def walk(drv_path, seen, queue, all_drvs, read=parse, valid=is_valid):
    """DFS the drv graph; `queue` = drvs needing a build.

    read/valid are injectable so tests can drive synthetic graphs without a
    real store (decoupled, not mocked — production calls use the defaults).
    """
    if drv_path in seen:
        return
    seen.add(drv_path)
    outs, ins = read(drv_path)
    all_drvs.add(drv_path)
    # prune cached subtrees — nothing below a valid drv needs building
    if outs and all(valid(p) for p in outs):
        return
    queue.add(drv_path)
    for inp in ins:
        walk(inp, seen, queue, all_drvs, read=read, valid=valid)

LIGHT_BATCH = 300          # drvs per `nix-store --realise` — keeps argv sane

def plan_segments(queue, all_drvs, read=parse, cores_fn=None, heavy_cores="4", top=None):
    """the pure planning step: heavy closure -> per-package segments + light list.

    Returns (heavy_all, closure, segments, light).  `read`/`cores_fn` injectable
    so tests drive synthetic graphs (decoupled, not mocked); production main()
    uses the defaults — read=parse and cores_fn=cores_for(d, heavy_cores).
    `top` (the toplevel drv) is excluded from the light list: it is realized
    last, on its own, so a system config never gets built in the full-cores
    pre-pass alongside its own packages.
    """
    if cores_fn is None:
        cores_fn = lambda d: cores_for(d, heavy_cores)

    pats = [(p, re.compile(p)) for p in HEAVY_SETTINGS]
    # Classify against the FULL tree, not just the build queue: already-valid
    # heavy outputs (torch/ort from an earlier run) must be rooted too, or an
    # enabled GC deletes them before the light phase finishes.
    heavy_all = [d for d in sorted(all_drvs) if any(rx.search(drv_name(d)) for (_p, rx) in pats)]
    heavy_all_set = set(heavy_all)
    heavy = [d for d in heavy_all if d in queue]          # heavy drvs to build
    # Heavy drvs that are (transitive) inputs of the heavy set — CUDA opencv is
    # a direct input of CUDA ort, python3-torch wraps torch.  They must NOT go
    # into the full-cores pre-pass; they get built as dependencies of the heavy
    # chunk, at heavy cores.
    closure, stack = set(heavy), list(heavy)
    while stack:
        for inp in read(stack.pop())[1]:
            if inp in heavy_all_set and inp not in closure:
                closure.add(inp)
                stack.append(inp)
    # Segments keyed by top derivation: every heavy drv is its own build
    # segment (its own `nix-store --realise` invocation, its own cores).
    # Ordered so a segment's heavy inputs are built by their own segments
    # first — CUDA opencv before CUDA ort, python3-torch before torchvision.
    hdeps = {d: [i for i in read(d)[1] if i in closure] for d in sorted(closure)}
    segments, done, left = [], set(), dict(hdeps)
    while left:
        ready = [d for d, ds in left.items() if all(x in done for x in ds)]
        if not ready:                       # Nix graphs are acyclic; safety valve
            ready = sorted(left)
        for d in ready:
            segments.append({"drv": d, "name": drv_name(d), "cores": cores_fn(d)})
        done.update(ready)
        left = {d: ds for d, ds in left.items() if d not in done}
    light = [d for d in sorted(queue) if d not in closure and d != top]
    return heavy_all, closure, segments, light


def light_batches(light, batch=LIGHT_BATCH):
    """chunk-build: split the light pre-pass into argv-sized groups.

    One `nix-store --realise` over a whole system's light drvs (thousands of
    /nix/store paths) blows the shell argument limit; batch the paths so each
    invocation stays well under ARG_MAX.
    """
    return [light[i:i + batch] for i in range(0, len(light), batch)]


def main():
    argv = [a for a in sys.argv[1:] if a != "--run"]
    run = "--run" in sys.argv
    top = argv[0]
    heavy_cores = argv[1] if len(argv) > 1 else "4"
    light_cores = argv[2] if len(argv) > 2 else "12"
    if not top.endswith(".drv"):
        # flake installable → drvPath (accept-flake-config matches the tier scripts)
        out = subprocess.run(["nix", "eval", "--accept-flake-config", "--no-update-lock-file",
                              "--raw", f"{top}.drvPath"], capture_output=True, text=True, timeout=600)
        if out.returncode != 0 or not out.stdout.startswith("/nix/store/"):
            sys.exit(f"cannot resolve drvPath for {top}: {out.stderr.strip()[:400]}")
        top = out.stdout.strip()
    seen, queue, all_drvs = set(), set(), set()
    walk(top, seen, queue, all_drvs)
    heavy_all, closure, segments, light = plan_segments(queue, all_drvs,
                                                        heavy_cores=heavy_cores, top=top)
    heavy = [d for d in heavy_all if d in queue]
    cmds = []
    for batch in light_batches(light):
        cmds.append({"cmd": f"nix-store --realise {' '.join(batch)} --option cores {light_cores} --option max-jobs 1",
                     "kind": "light"})
    for seg in segments:
        cmds.append({"cmd": f"nix-store --realise {seg['drv']} --option cores {seg['cores']} --option max-jobs 1",
                     "kind": "heavy", "drv": seg["drv"], "name": seg["name"]})
    cmds.append({"cmd": f"nix-store --realise {top} --option cores {light_cores} --option max-jobs 1",
                 "kind": "toplevel"})
    print(json.dumps({"toplevel": top, "queue_size": len(queue),
                      "heavy": heavy,
                      "segments": segments,
                      "heavy_rooted": len(heavy_all),
                      "light_count": len(light), "commands": cmds}, indent=1))
    # GC protection with GC_ROOTS_DIR set: root already-valid heavy outputs
    # first (their subtrees were pruned, so the run never touches them), then
    # root each heavy output the instant the heavy chunk lands — a GC firing
    # during the long light phase cannot delete torch/ort mid-build.
    gc_dir = os.environ.get("GC_ROOTS_DIR")
    helper = os.path.join(os.path.dirname(os.path.abspath(__file__)), "gc-roots.sh")
    if gc_dir:
        for d in heavy_all:
            outs = parse(d)[0]
            if outs and all(is_valid(p) for p in outs):
                for out in outs:
                    subprocess.run(["bash", helper, "acquire", f"heavy-{drv_name(d)}", out])
    if run:
        for c in cmds:
            rc = subprocess.run(c["cmd"], shell=True).returncode
            print(f"chunk-build: exit {rc} for {c['kind']}"
                  + (f" segment {c.get('name')}" if c['kind'] == 'heavy' else ''),
                  file=sys.stderr)
            if rc != 0:
                sys.exit(rc)
            if gc_dir and c["kind"] == "heavy":
                for out in parse(c["drv"])[0]:
                    if is_valid(out):
                        subprocess.run(["bash", helper, "acquire", f"heavy-{c['name']}", out])

if __name__ == "__main__":
    main()
