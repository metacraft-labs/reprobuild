import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

package emcc:
  provisioning:
    nixPackage "nixpkgs#emscripten", executablePath = "bin/emcc",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Nix is emcc's only realization, on purpose. There is no Scoop or
    # archive realization: the obvious candidates (Scoop's `emscripten`
    # manifest and the emsdk source archive) unpack emsdk, the installer
    # DRIVER, and emcc exists only after `emsdk install latest`, a mutable
    # download nothing declares. An archive realization's executable must be
    # the tool itself or a launcher that runs it, never an installer or
    # build driver, and a package with no prebuilt archive for a host
    # declares no archive realization for it. Upstream's prebuilt bundle (`wasm-binaries`) is not a drop-in
    # replacement either: its `emscripten/emcc` runs only with a python3 and
    # with its LLVM, Binaryen and Node located through a `.emscripten`
    # config, `EM_*` variables or PATH, and no archive realization here
    # supplies those to a build action today (a record's `env` reaches only
    # home profiles, and the script launcher kind is refused). No verified
    # bundle-plus-runtime set, nor a contribution for one, exists yet.
    # Do not re-add emsdk: path tool provisioning would again see the Nix
    # arm's `emcc` and the archive arm's `emsdk` and refuse `uses: "emcc"`
    # as naming two programs (tests/unit/t_emcc_realizations_name_emcc.nim).
