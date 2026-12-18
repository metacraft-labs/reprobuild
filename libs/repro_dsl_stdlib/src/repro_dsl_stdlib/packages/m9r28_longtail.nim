## DSL-port M9.R.28.4 — long-tail filesystem-utility deps.
##
## Stubs for the buildDep / nativeBuildDep selectors referenced by the
## M9.R.27.4 long-tail recipes (shadow-utils, sudo, parted, e2fsprogs,
## dosfstools, gdisk, cryptsetup, lvm2, btrfs-progs). Each is a
## single-channel nix stub; richer provisioning arrives when (and if)
## a sibling from-source recipe is authored later.
##
## M9.R.29.1 — the macro layer's ``stringLiteral`` helper falls back to
## ``node.repr`` for non-string-literal arguments. Passing ``nixpkgsRev =
## NixpkgsRev`` (a top-level ``const``) therefore emitted the literal
## identifier ``"NixpkgsRev"`` into the nix invocation and the build
## failed with ``error: hash 'NixpkgsNarHash' is not SRI``. Inline the
## values per the sibling stubs (``audit.nim``, ``libxcrypt.nim``, ...).

import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

# ``ncurses``, ``readline`` and ``zlib`` are LIBRARIES a recipe compiles
# against (CPython's ``_curses``, ``readline`` and ``zlib`` modules, among
# others), and nixpkgs splits each of them: the shared libraries are in
# ``out``, the headers and ``.pc`` files in ``dev``. These arms used to name
# the default output with a library as the identifying path, so a consumer
# under ``--tool-provisioning=nix`` got ``libncurses.so`` but no
# ``ncurses.h``, and an autotools configure skipped the feature SILENTLY: the
# build succeeded without the module.
#
# Each arm now names EVERY output (``^*``) and declares a HEADER as its
# ``executablePath`` -- the mechanism ``zstd_dev.nim`` and ``zlib_dev.nim``
# document:
#
#   * ``resolveNixTool`` threads every realized output's ``include/`` onto
#     CPATH, its ``lib/`` onto LIBRARY_PATH and its ``lib/pkgconfig`` onto
#     PKG_CONFIG_PATH, so ``<dev>/include``, ``<out>/lib`` and
#     ``<dev>/lib/pkgconfig`` all reach the consuming action;
#   * the resolver searches every realized output for the declared path and
#     refuses a realization that lacks it, by name, at resolution time
#     ("nix package realized outputs without include/ncurses.h") instead of
#     handing the configure an empty include channel.
#
# ``zlib``'s arm is now the same realization as ``zlib-dev``'s. The nixpkgs
# versions at the canonical pin (ncurses 6.5, readline 8.3p1, zlib 1.3.1)
# are not older than the catalog's source recipes of the same libraries.
# ``tests/integration/t_stdlib_nix_library_packages_supply_headers.nim``
# compiles, links and runs a configure-style probe against each.

package `ncurses`:
  provisioning:
    nixPackage "nixpkgs#ncurses^*", executablePath = "include/ncurses.h",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `popt`:
  provisioning:
    nixPackage "nixpkgs#popt", executablePath = "lib/libpopt.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `readline`:
  provisioning:
    nixPackage "nixpkgs#readline^*",
      executablePath = "include/readline/readline.h",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `zlib`:
  provisioning:
    nixPackage "nixpkgs#zlib^*", executablePath = "include/zlib.h",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `lzo`:
  provisioning:
    nixPackage "nixpkgs#lzo", executablePath = "lib/liblzo2.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `libgcrypt`:
  provisioning:
    nixPackage "nixpkgs#libgcrypt", executablePath = "lib/libgcrypt.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `json-c`:
  provisioning:
    nixPackage "nixpkgs#json_c", executablePath = "lib/libjson-c.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `device-mapper`:
  provisioning:
    nixPackage "nixpkgs#lvm2.lib", executablePath = "lib/libdevmapper.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `util-linux`:
  provisioning:
    nixPackage "nixpkgs#util-linux", executablePath = "lib/libblkid.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `pam`:
  provisioning:
    nixPackage "nixpkgs#linux-pam", executablePath = "lib/libpam.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `libbsd`:
  ## shadow-utils' configure tests for ``readpassphrase()`` which
  ## glibc lacks; libbsd provides it.
  provisioning:
    nixPackage "nixpkgs#libbsd.dev", executablePath = "lib/pkgconfig/libbsd-overlay.pc",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `libmd`:
  ## libmd ships ``libmd.so`` which libbsd's runtime depends on
  ## (libbsd's DT_NEEDED includes libmd.so.0; the autoconf-style
  ## ``-lbsd`` link probe in shadow-utils therefore needs the libmd
  ## library on LIBRARY_PATH too, otherwise the linker fails with
  ## ``cannot find -lmd``).
  provisioning:
    nixPackage "nixpkgs#libmd", executablePath = "lib/libmd.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `libcap`:
  ## shadow-utils' helpers (``newuidmap``, ``newgidmap``) link against
  ## libcap for fine-grained capability management.
  provisioning:
    nixPackage "nixpkgs#libcap", executablePath = "lib/libcap.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `libaio`:
  ## Linux native AIO userspace library (libaio.so + libaio.h);
  ## lvm2 reaches for it for bcache async I/O.
  provisioning:
    nixPackage "nixpkgs#libaio", executablePath = "lib/libaio.so",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `gettext`:
  ## gettext provides ``msgfmt`` (compile .po → .mo locale catalogs)
  ## referenced by shadow-utils, sudo, parted, e2fsprogs, util-linux
  ## as a nativeBuildDep for translation files. The nix store ships
  ## the runtime libintl.so + the msgfmt binary in the same package.
  provisioning:
    nixPackage "nixpkgs#gettext", executablePath = "bin/msgfmt",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
