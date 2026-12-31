{ jail-nix }:
final: prev:
let
  # CUDA support is opt-in per package set (nixpkgs.config.cudaSupport).  Only
  # touch the opencv derivations when it is ON: the flags below change opencv's
  # hash, and an unconditional override would rebuild even the stock CPU opencv
  # that cache.nixos.org already serves.  Acceptance tests force cudaSupport
  # false on their node, so they get the untouched (substitutable) packages.
  withCuda = final.config.cudaSupport or false;
  # Upstream nixpkgs breakage (lock 2026-12): the new python-metadata-check hook
  # fails for cmake-format ("No package metadata found") because the wheel
  # metadata name does not match pname. The check is informational only, so
  # drop the hook for these two packages instead of waiting for an upstream fix.
  dropMetadataCheck = pkg:
    pkg.overrideAttrs (finalAttrs: {
      nativeBuildInputs = builtins.filter
        (d: ! (builtins.tryEval (d.name or "")).success || (d.name or "") != "python-metadata-check-hook.sh")
        (finalAttrs.nativeBuildInputs or [ ]);
    });
  # https://github.com/LibreOffice/core/blob/a383d7afa4e82bea728ecddf1bc44bbd9fd0eddb/sc/qa/unit/functions_array.cxx#L26
  # https://github.com/NixOS/nixpkgs/issues/398633
  libreofficeOverrides =
    libreoffice:
    libreoffice.override (old: {
      unwrapped = old.unwrapped.overrideAttrs (oldUW: {
        postPatch = (oldUW.postPatch or "") + ''
          sed -i '/CPPUNIT_TEST.testDubiousArrayFormulasFODS/d' sc/qa/unit/functions_array.cxx
        '';
      });
    });
  cudacodecOff = old: {
    cmakeFlags =
      (old.cmakeFlags or [ ])
      ++ [
        "-DBUILD_opencv_cudacodec=OFF"
        "-DWITH_NVCUVID=OFF"
      ];
  };
in
{
  # opencv_contrib's cudacodec module probes for the CUDA *driver* library
  # (libcuda.so) through the legacy FindCUDA path, which finds nothing in a
  # CUDA-13-era toolkit layout: build fails with CUDA_CUDA_LIBRARY=NOTFOUND.
  # No platform here decodes video through NVVC, so drop the module entirely.
  # Each interpreter's package set instantiates its OWN opencv4, so the
  # disable must reach every python set — immich ML resolves opencv4 through
  # python314Packages (pytorchWithCuda pins 3.14), not python3Packages.
  opencv =
    if withCuda then prev.opencv.overrideAttrs cudacodecOff else prev.opencv;
  python3Packages =
    if withCuda then
      prev.python3Packages.override {
        overrides = self: super: { opencv4 = super.opencv4.overrideAttrs cudacodecOff; };
      }
    else
      prev.python3Packages;
  python313Packages =
    if withCuda then
      prev.python313Packages.override {
        overrides = self: super: { opencv4 = super.opencv4.overrideAttrs cudacodecOff; };
      }
    else
      prev.python313Packages;
  python314Packages =
    if withCuda then
      prev.python314Packages.override {
        overrides = self: super: { opencv4 = super.opencv4.overrideAttrs cudacodecOff; };
      }
    else
      prev.python314Packages;
  # Interpreter-level is the ONLY place that reaches packages built against
  # `python.override { ... }` fixed points: immich-ml is exactly that, and such
  # a re-derived fixed point starts from the interpreter's packageOverrides
  # argument, silently skipping every python314Packages-level overlay.
  # With CUDA off there is nothing to fix, so hand back the untouched
  # interpreter and keep its package set hash identical to cache.nixos.org.
  python3 =
    if withCuda then
      prev.python3.override {
        packageOverrides =
          self: super:
          ((prev.python3.packageOverrides or (_: _: { })) self super)
          // { opencv4 = super.opencv4.overrideAttrs cudacodecOff; };
      }
    else
      prev.python3;
  python314 =
    if withCuda then
      prev.python314.override {
        packageOverrides =
          self: super:
          ((prev.python314.packageOverrides or (_: _: { })) self super)
          // { opencv4 = super.opencv4.overrideAttrs cudacodecOff; };
      }
    else
      prev.python314;
  # CUDA 13 regression (nixpkgs 2026-12): cccl stopped bundling the NVTX headers, and
  # nixpkgs' CUDA-enabled onnxruntime does not add the split-out `nvtx` package to its CUDA
  # inputs, so contrib_ops/cuda/moe/qmoe_offload.cc fails with
  # `nvtx3/nvToolsExt.h: No such file or directory`.  Hand it the header package ourselves.
  onnxruntime =
    if withCuda then
      prev.onnxruntime.overrideAttrs (finalAttrs: old: {
        buildInputs = (old.buildInputs or [ ]) ++ [ final.cudaPackages.nvtx ];
        # nixpkgs 2026-12 regression (onnxruntime 1.32.0): the CUDA postFixup runs
        # `remove-references-to -t <cuda_nvcc> libonnxruntime_providers_cuda.so` but
        # nativeBuildInputs never supplies the tool, so stdenv's implicit-hook PATH
        # lookup fails with "remove-references-to: command not found".  Same shape as
        # torch/source/default.nix, which does pass removeReferencesTo.  Upstream fix
        # pending; drop with the lock that carries it.
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ final.removeReferencesTo ];
      })
    else
      prev.onnxruntime;
  # nixpkgs 2026-12 regression: vmTools.runInLinuxVM (make-disk-image → buildvm's seed image,
  # and every classic-VM test) boots with `initrd-utils`, which copies libzstd/liblzma into the
  # initrd but not libz — while kmod 34.2 gained a hard NEEDED for libz.so.1.  Every `insmod`
  # inside the VM initrd then dies ("cannot open shared object file: libz.so.1"), ext4/virtiofs
  # never load, the Nix store mount fails and init panics.  (Static kmod can't be used: meson
  # tries to link shared zstd/xz/zlib into the static tools and binutils rejects it.)
  # Fix vmTools' stage-1 script to export LD_LIBRARY_PATH pointing at the zlib/xz/zstd lib dirs;
  # the export string adds those dirs to the stage-1 closure, so makeInitrd packs them into the
  # initrd and ld.so finds libz.so.1.  Remove with the upstream fix.
  vmTools = prev.vmTools.override {
    writeScript = name: text:
      let
        libDirs = prev.lib.concatMapStringsSep ":"
          (p: "${p}/lib")
          (map prev.lib.getLib [ prev.zlib prev.xz prev.zstd ]);
        lines = prev.lib.splitString "\n" text;
        patched = prev.lib.concatStringsSep "\n"
          (prev.lib.singleton (builtins.head lines)
            ++ prev.lib.singleton "export LD_LIBRARY_PATH=${libDirs}"
            ++ prev.lib.tail lines);
      in
      prev.writeScript name (if name == "vm-run-stage1" then patched else text);
  };
  # Upstream nixpkgs breakage (lock 2026-12): the new python-metadata-check hook
  # fails for cmake-format ("No package metadata found") because the wheel
  # metadata name does not match pname. The check is informational only, so
  # drop the hook for these two packages instead of waiting for an upstream fix.
  # (Same hook also killed cmake-language-server indirectly via cmake-format.)
  cmake-format = dropMetadataCheck prev.cmake-format;
  cmake-language-server = dropMetadataCheck prev.cmake-language-server;
  agent-sandbox = final.callPackage ./pkgs/agent-sandbox { inherit jail-nix; };
  #pi-agent = final.callPackage ./pkgs/pi-agent { };
  azure-storage-explorer = final.callPackage ./pkgs/azure-storage-explorer { };
  context-mode = final.callPackage ./pkgs/context-mode { };
  code-review-graph = final.callPackage ./pkgs/code-review-graph { };
  deployctl = final.callPackage ./pkgs/deployctl { };
  trilium-git-sync = final.callPackage ./pkgs/trilium-git-sync { };
  pi-mcp-adapter = final.callPackage ./pkgs/pi-mcp-adapter { };
  pi-subagents = final.callPackage ./pkgs/pi-subagents { };
  pi-ask = final.callPackage ./pkgs/pi-ask { };
  pi-antigravity = final.callPackage ./pkgs/pi-antigravity { };
  pi-antigravity-bridge = final.callPackage ./pkgs/pi-antigravity-bridge { };
  pi-web-search = final.callPackage ./pkgs/pi-web-search { };
  pi-caveman = final.callPackage ./pkgs/pi-caveman { };
  pi-ralph-wiggum = final.callPackage ./pkgs/pi-ralph-wiggum { };
  pi-session-recap = final.callPackage ./pkgs/pi-session-recap { };
  pi-rtk-optimizer = final.callPackage ./pkgs/pi-rtk-optimizer { };
  pi-memory = final.callPackage ./pkgs/pi-memory { };
  pi-hermes-memory = final.callPackage ./pkgs/pi-hermes-memory { };
  pi-quotas = final.callPackage ./pkgs/pi-quotas { };
  billion-context = final.callPackage ./pkgs/billion-context { };
  pi-token-burden = final.callPackage ./pkgs/pi-token-burden { };
  pi-token-speed = final.callPackage ./pkgs/pi-token-speed { };
  pi-tps = final.callPackage ./pkgs/pi-tps { };
  pi-pretty = final.callPackage ./pkgs/pi-pretty { };
  rpiv-ask-user-question = final.callPackage ./pkgs/rpiv-mono/rpiv-ask-user-question { };
  rpiv-btw = final.callPackage ./pkgs/rpiv-mono/rpiv-btw { };
  incus-backup-rustic = final.callPackage ./pkgs/incus-backup-rustic { };
  keepass-unlocker = final.callPackage ./pkgs/keepass-unlocker { };
  logseq = final.callPackage ./pkgs/logseq { };
  logseq-sync = final.callPackage ./pkgs/logseq-sync { };
  wol_api = final.callPackage ./pkgs/wake-on-lan-api { };
  rpiv-todo = final.callPackage ./pkgs/rpiv-mono/rpiv-todo { };
  rpiv-voice = final.callPackage ./pkgs/rpiv-mono/rpiv-voice { };
  rpiv-warp = final.callPackage ./pkgs/rpiv-mono/rpiv-warp { };

  # Strata (Qwen3.8-Flash-Next inference on one GPU).  The CUDA engine and the image encoder are
  # separate derivations so a service can point at them; the `strata` bundle carries both under
  # passthru.engine / passthru.vision.
  strata-engine = final.callPackage ./pkgs/strata/engine.nix { };
  strata-vision = final.callPackage ./pkgs/strata/vision.nix { };
  strata = final.callPackage ./pkgs/strata {
    engine = final.strata-engine;
    vision = final.strata-vision;
  };

  # https://forums.developer.nvidia.com/t/compilation-errors-with-gcc-versions-11-14-and-cuda-toolkit-12-5-12-6-due-to-undefined-builtin-ia32-ldtilecfg-and-builtin-ia32-sttilecfg-etc/308401/2
  # https://github.com/ggml-org/llama.cpp/issues/9473
  # patch does not work when compiling with F16 support, https://github.com/ggml-org/llama.cpp/pull/9509#issuecomment-2661176283
  # TODO: submit PR / issue
  # llama-cpp = prev.llama-cpp.overrideAttrs (old: {
  #   postPatch =
  #     (old.postPatch or "")
  #     + ''
  #       substituteInPlace ggml/src/ggml-impl.h --replace-fail 'defined(__F16C__)' '0'
  #       substituteInPlace ggml/src/ggml.c --replace-fail '// FIXME: required here for quantization functions' '#include <immintrin.h>'
  #     '';
  # });
  #
  # # same as above
  # ollama = prev.ollama.overrideAttrs (old: {
  #   postPatch =
  #     (old.postPatch or "")
  #     + ''
  #       substituteInPlace llama/ggml-impl.h --replace-fail 'defined(__F16C__)' '0'
  #       substituteInPlace llama/ggml.c --replace-fail '// FIXME: required here for quantization functions' '#include <immintrin.h>'
  #     '';
  # });

  # https://github.com/NixOS/nixpkgs/issues/398621
  opencolorio = prev.opencolorio.overrideAttrs (old: {
    postPatch =
      (old.postPatch or "")
      + final.lib.optionalString (final.stdenv.hostPlatform ? gcc.arch) ''
        sed -i '/add_subdirectory(cpu)/d' tests/CMakeLists.txt
      '';
  });

  # fixed by https://github.com/NixOS/nixpkgs/pull/398581
  lib2geom = prev.lib2geom.overrideAttrs (old: {
    postPatch =
      (old.postPatch or "")
      + final.lib.optionalString (final.stdenv.hostPlatform ? gcc.arch) ''
        sed -i 's/SolveQuartic_Evaluate/DISABLED_SolveQuartic_Evaluate/' tests/polynomial-test.cpp
        sed -i 's/ArcIntersection/DISABLED_ArcIntersection/' tests/elliptical-arc-test.cpp
        sed -i 's/EllipseIntersection/DISABLED_EllipseIntersection/' tests/ellipse-test.cpp
        sed -i 's/CoincidingIntersect/DISABLED_CoincidingIntersect/' tests/line-test.cpp
      '';
  });

  libreoffice-still = libreofficeOverrides prev.libreoffice-still;
  libreoffice-qt-still = libreofficeOverrides prev.libreoffice-qt-still;
  libreoffice-qt6-still = libreofficeOverrides prev.libreoffice-qt6-still;
  libreoffice-fresh = libreofficeOverrides prev.libreoffice-still;
  libreoffice-qt-fresh = libreofficeOverrides prev.libreoffice-qt-still;
  libreoffice-qt6-fresh = libreofficeOverrides prev.libreoffice-qt6-still;
  libreoffice-collabora = libreofficeOverrides prev.libreoffice-collabora;

  pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
    (pyFinal: pyPrev: {

      # fakeredis = pyPrev.fakeredis.overridePythonAttrs (old: {
      #   postPatch =
      #     (old.postPatch or "")
      #     + ''
      #       substituteInPlace fakeredis/commands_mixins/scripting_mixin.py \
      #         --replace-fail '"5.1": "lupa.lua51"' '"5.1": "lupa.lua"' \
      #         --replace-fail '"5.2": "lupa.lua52"' '"5.2": "lupa.lua"' \
      #         --replace-fail '"5.3": "lupa.lua53"' '"5.3": "lupa.lua"' \
      #         --replace-fail '"5.4": "lupa.lua54"' '"5.4": "lupa.lua"'
      #     '';
      # });

      fastmcp = pyPrev.fastmcp.overridePythonAttrs (old: {
        doCheck = false;
      });

      # TODO: resubmit my patch as mentioned https://github.com/NixOS/nixpkgs/issues/439898#issuecomment-3441105166
      rapidocr-onnxruntime = pyPrev.rapidocr-onnxruntime.overridePythonAttrs (old: {
        disabledTests = old.disabledTests ++ [
          "test_ort_cuda_warning"
          "test_ort_dml_warning"
        ];
      });
    })
  ];

  paperless-gpt = final.callPackage ./pkgs/paperless-gpt { };
}
