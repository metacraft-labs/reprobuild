## ``sqlite`` -- SQLite, the engine's on-disk index store.
##
## A library, not a tool: reprobuild's images link it. Its realizations
## (Package-Model.md §"Environment-provided library prefixes", approved by
## Zahary Karadjov, 2026-11-02):
##
##   * path mode, natively: the prefix ``SQLITE_PREFIX`` names -- what the flake's
##     dev shell and the Nix package export -- checked and hashed by the
##     engine at every resolution (``environmentPrefix`` below);
##   * nix mode: ``nixpkgs#sqlite^*`` (every output) from the canonical
##     nixpkgs pin, so a recipe that compiles against SQLite (CPython's
##     ``_sqlite3``) also receives ``sqlite3.h`` and ``sqlite3.pc`` from the
##     ``dev`` output;
##   * ``--target``: the sibling source recipe built for the target, never
##     either arm above (both are the build host's).
##
## The selector is ``sqlite``, the name of the catalog's source recipe (``packages/source/sqlite``), which a ``--target`` build resolves to.

import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

package sqlite:
  provisioning:
    # Path mode: no `headers`. Reprobuild links libsqlite3 and compiles
    # against none of its headers, and the dev shell's `SQLITE_PREFIX` is
    # nixpkgs' `sqlite.out`, which ships none (they are in `.dev`). This arm
    # checks exactly what that consumer needs, and deliberately still does
    # not supply headers.
    environmentPrefix "SQLITE_PREFIX", libraries = @["libsqlite3"]
    # Nix mode: every output (`^*`), with the HEADER as the declared path.
    # The library alone left a consumer that compiles against SQLite (an
    # autotools probe for `sqlite3.h`) to luck: `nixpkgs#sqlite`'s default
    # outputs carry no `lib/libsqlite3.so`, so the resolver fell back to
    # realizing every output and the header arrived only as a side effect.
    # Naming every output asks for `dev` directly; `resolveNixTool` threads
    # each output's `include/`, `lib/` and `lib/pkgconfig` onto CPATH,
    # LIBRARY_PATH and PKG_CONFIG_PATH, and refuses by name a realization
    # without `include/sqlite3.h` (the mechanism `zstd_dev.nim` documents).
    nixPackage "nixpkgs#sqlite^*", executablePath = "include/sqlite3.h",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
