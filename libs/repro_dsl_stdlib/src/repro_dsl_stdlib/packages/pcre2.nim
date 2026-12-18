## DSL-port M9.R.10a — stdlib provisioning stub for ``pcre2``.
##
## Lifted from the M9.R.10a exec-name audit pass: this package surfaces
## as a ``nativeBuildDeps`` / ``buildDeps`` entry on one or more source
## recipes under ``recipes/packages/source/``. The stub registers the
## canonical name + a Nix provisioning channel so the resolver can find
## a usable adapter under ``--tool-provisioning=from-source`` /
## ``--tool-provisioning=nix``.
##
## TODO(M9.R.10b+): widen the channel set (scoop on Windows, tarball
## as a universal fall-through). The stub keeps the audit test green
## by registering the name + a single nix channel; richer provisioning
## arrives when the recipe actually needs to build on the corresponding
## host.

import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

package `pcre2`:
  provisioning:
    # pcre2 in nixpkgs declares outputs `bin, dev, out, doc, man, devdoc`
    # with `outputsToInstall = [bin, man]`, so the default `nixpkgs#pcre2`
    # selector realizes neither `lib/libpcre2-8.so` (in `out`) nor
    # `pcre2.h` and `libpcre2-8.pc` (in `dev`). M9.R.14f.3 pinned the
    # selector to `.out`, which found the library but left a consumer
    # compiling against pcre2 under `--tool-provisioning=nix` with no
    # header and no `.pc` file. `^*` realizes every output, and
    # `resolveNixTool` threads each one's `include/`, `lib/` and `lib/pkgconfig` onto CPATH,
    # LIBRARY_PATH and PKG_CONFIG_PATH. The HEADER is the declared path, so
    # a realization without it is refused by name at resolution time (the
    # mechanism `zstd_dev.nim` documents).
    nixPackage "nixpkgs#pcre2^*", executablePath = "include/pcre2.h",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
