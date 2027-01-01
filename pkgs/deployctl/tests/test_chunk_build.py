"""Regression tests for tools/chunk-build.py segment planning.

The planner splits a toplevel drv graph into build segments keyed by each
heavy package's top derivation, so every package builds with its own cores
setting (per-package HEAVY_SETTINGS table, CUDA variants throttled).  The
pure logic is exercised through the injectable `read`/`is_cuda` seams —
synthetic graphs, no real store needed (decoupled, not mocked).
"""
import os
import sys
import tempfile
import importlib.util

_spec = importlib.util.spec_from_file_location(
    "chunk_build",
    os.path.join(os.path.dirname(__file__), "..", "..", "..", "tools", "chunk-build.py"))
cb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cb)

HEX = "0" * 32


def _drv(dirpath, name, i=0):
    # store-shaped basenames (drv_name strips the hash prefix); the file body
    # is real text so cores_for() can sniff CUDA from it like a real drv.
    path = os.path.join(dirpath, f"{HEX[:-1]}{i}-{name}.drv")
    with open(path, "w") as f:
        f.write("")
    return path


def _graph(edges, dirpath):
    """edges: {drv_name: [dep names]} -> (drv_path, (outs, ins)) read fn.

    Paths carry a CUDA marker in their *text* when the name says cuda.
    """
    paths = {n: _drv(dirpath, n.replace("cuda:", ""), i)
             for i, n in enumerate(edges)}
    for n, path in paths.items():
        if "cuda:" in n:
            with open(path, "w") as f:
                f.write("Derive(...cudatoolkit...)\n")
    def read(p):
        name = [n for n in paths if paths[n] == p][0]
        return [p.replace(".drv", "-out")], [paths[d] for d in edges[name]]
    return paths, read


class TestCoresFor:
    def test_cuda_variant_gets_the_throttled_setting(self):
        with tempfile.TemporaryDirectory() as d:
            p = _drv(d, "onnxruntime-1.32.0")
            with open(p, "w") as f:
                f.write("Derive(.../cudatoolkit-12/x.drv...)\n")
            assert cb.cores_for(p, "4") == "4"   # CUDA ort repro-fails at cores 8

    def test_non_cuda_package_gets_the_full_setting(self):
        with tempfile.TemporaryDirectory() as d:
            p = _drv(d, "onnxruntime-1.32.0")
            assert cb.cores_for(p, "4") == "8"

    def test_torch_is_always_throttled(self):
        with tempfile.TemporaryDirectory() as d:
            p = _drv(d, "python3.14-torch-2.15.0")
            assert cb.cores_for(p, "4") == "4"   # ninja OOM-killed cc1plus

    def test_rustc_wrapper_is_not_heavy(self):
        with tempfile.TemporaryDirectory() as d:
            p = _drv(d, "rustc-wrapper-1.0")
            assert cb.cores_for(p, "9") == "9"   # falls through to fallback

    def test_unmatched_falls_back_to_the_cli_heavy_cores(self):
        with tempfile.TemporaryDirectory() as d:
            p = _drv(d, "weird-thing-1.0")
            assert cb.cores_for(p, "6") == "6"


class TestSegments:
    def test_each_heavy_drv_is_its_own_segment_in_dependency_order(self):
        with tempfile.TemporaryDirectory() as d:
            edges = {
                "libfoo-1": [],
                "cuda:opencv-4.14.0": ["libfoo-1"],
                "cuda:onnxruntime-1.32.0": ["cuda:opencv-4.14.0", "libfoo-1"],
                "toplevel": ["cuda:onnxruntime-1.32.0"],
            }
            paths, read = _graph(edges, d)
            queue = set(paths.values())
            heavy_all, closure, segments, light = cb.plan_segments(queue, queue, read=read)
            assert [s["name"] for s in segments] == ["opencv-4.14.0", "onnxruntime-1.32.0"]
            assert [s["cores"] for s in segments] == ["4", "4"]  # CUDA variants
            assert [cb.drv_name(x) for x in light] == ["libfoo-1", "toplevel"]

    def test_per_package_settings_differ_between_variants(self):
        with tempfile.TemporaryDirectory() as d:
            edges = {
                "onnxruntime-1.32.0": [],          # non-CUDA -> cores 8
                "cuda:onnxruntime-1.32.0": [],     # CUDA      -> cores 4
                "python3.14-torch-2.15.0": [],     # torch     -> cores 4 always
            }
            paths, read = _graph(edges, d)
            queue = set(paths.values())
            _ha, _cl, segments, _li = cb.plan_segments(queue, queue, read=read)
            cores = sorted(s["cores"] for s in segments)
            assert cores == ["4", "4", "8"]   # CUDA ort 4, torch 4, plain ort 8

    def test_heavy_input_closure_stays_out_of_the_light_pass(self):
        with tempfile.TemporaryDirectory() as d:
            edges = {
                "cuda:opencv-4.14.0": [],
                "cuda:onnxruntime-1.32.0": ["cuda:opencv-4.14.0"],
                "toplevel": ["cuda:onnxruntime-1.32.0", "cheap-1"],
                "cheap-1": [],
            }
            paths, read = _graph(edges, d)
            queue = set(paths.values())
            _ha, closure, _segs, light = cb.plan_segments(queue, queue, read=read)
            assert cb.drv_name(paths["cuda:opencv-4.14.0"]) in [cb.drv_name(x) for x in closure]
            assert sorted(cb.drv_name(x) for x in light) == ["cheap-1", "toplevel"]

    def test_the_toplevel_drv_never_rides_the_light_pass(self):
        # a system config realized in the full-cores pre-pass would build every
        # package at once; main() realizes it last, alone, so plan_segments
        # drops it from the light list when told which drv is the toplevel.
        with tempfile.TemporaryDirectory() as d:
            edges = {
                "cuda:onnxruntime-1.32.0": [],
                "toplevel": ["cuda:onnxruntime-1.32.0", "cheap-1"],
                "cheap-1": [],
            }
            paths, read = _graph(edges, d)
            queue = set(paths.values())
            _ha, _cl, _segs, light = cb.plan_segments(queue, queue, read=read,
                                                      top=paths["toplevel"])
            assert [cb.drv_name(x) for x in light] == ["cheap-1"]

    def test_the_light_pass_is_batched_under_the_argument_limit(self):
        # one nix-store --realise over a whole system's light drvs (thousands of
        # paths) dies with OSError [Errno 7] Argument list too long.
        drvs = [f"/nix/store/{HEX}-pkg-{i}.drv" for i in range(1000)]
        batches = cb.light_batches(drvs, batch=300)
        assert [len(b) for b in batches] == [300, 300, 300, 100]
        assert sum((len(b) for b in batches), 0) == 1000
        assert batches[0] == drvs[:300] and batches[-1] == drvs[900:]
        assert cb.light_batches([], batch=300) == []
