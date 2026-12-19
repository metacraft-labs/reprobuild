#!/usr/bin/env python3
"""wire-cache-into-build-scripts.py — A3 P5 wiring tool.

Injects the cache-helper prelude + postlude into each R4-R9 build-*.sh
script. The injection points are:

  PRELUDE: right after the last ``OUT_ABS="$(cd "$OUT" && pwd)"`` (or
           equivalent) assignment so $OUT_ABS is set when the cache
           prelude runs.

  POSTLUDE: at end-of-file, after the last meaningful line.

The injection is idempotent: marker lines bracket the inserted blocks; a
second invocation detects the marker and skips. ``--refresh`` instead
re-renders the prelude and postlude of every script that carries the
auto-wired marker, from PHASE_TABLE, and ``--check`` reports (exit 1) every
such script whose blocks differ from what PHASE_TABLE renders, without
writing. Both also hold the hand-wired R4 scripts, which they do not render,
to the key file's order: the prelude drops an earlier run's
``.cache-key.hex`` before anything else, and only a restored cache hit or
the postlude writes the new one. Every mode refuses (exit 1) a PHASE_TABLE
entry whose script does not exist, a wired script without an entry, an
``--only`` that names neither, and an earlier-phase key file named by fixed
path that no wired script writes (FIXED_OUTPUT_PRODUCERS): each would key a
phase on a file nothing produces.

Inputs:
  Each invocation handles the build-*.sh scripts under
  recipes/bootstrap/{tcc-chain,kernel,systemd}/scripts. Pass --dry-run to
  preview without writing, --only to restrict to named scripts.

Per-script knobs are embedded in this file (see PHASE_TABLE). Each
script's prelude is its cache identity block, so each entry names what
reaches the build beyond what cache-helper.sh keys for every phase
(recipes/cache/CACHE-KEY-SCHEMA.md, "Determination rules per R4-R9
phase"):
  - the package-name + version and the toolchain-name + version;
  - ``inputs``: every recipe file the build consumes -- the vendored
    archives it unpacks, the patches it applies, the helper scripts it
    runs -- as shell expressions in the script's own variables. Their
    content enters the provider revision with the script's;
  - ``deps``: the ``.cache-key.hex`` of every earlier phase whose output
    the build uses, as shell expressions in the script's own variables.
    A missing key file stops the build; it is never dropped;
  - ``env``: environment variables the build reads beyond the ones
    cache-helper.sh keys for every phase (CACHE_BUILD_ENV_VARS and the
    exported variables CACHE_BUILD_ENV_PATTERNS matches). A variable
    that neither names reaches the build without entering its key;
  - whether the script writes a single output file (like build-hex0.sh)
    or a directory (everything else).
"""

import argparse
import re
import sys
from collections import namedtuple
from pathlib import Path

Phase = namedtuple("Phase", "pkg version tool tool_version inputs deps env shape")


def phase(pkg, version, tool, tool_version, inputs=(), deps=(), env=(),
          shape="dir"):
    return Phase(pkg, version, tool, tool_version, tuple(inputs),
                 tuple(deps), tuple(env), shape)


def vendor(name):
    """A vendored archive or patch in the phase's vendor directory."""
    return "${VENDOR_ABS}/" + name


def key_of(var):
    """The key file of the earlier phase whose output directory is $var."""
    return "${" + var + "}/.cache-key.hex"


# The R7 phases build with the cc wrapper and the binutils that their
# scripts name by fixed path. The wrapper is not a cached phase of its own:
# it is a file the build runs (its content is an input), and it compiles
# with the gcc 15.2 and glibc phases' outputs, whose keys it therefore
# carries in.
R7_WRAPPER = "/tmp/r7-build/wrapper/bin/gcc-glibc"
R7_TOOLCHAIN_DEPS = (
    "/tmp/r5-build/gcc152/.cache-key.hex",
    "/tmp/r6-build/glibc/.cache-key.hex",
    "/tmp/r5-build/binutils-final/.cache-key.hex",
)


def r7_phase(pkg, version, tarball, deps=()):
    return phase(pkg, version, "gcc-wrapper", "1.0",
                 inputs=("/tmp/r7-src/" + tarball, R7_WRAPPER),
                 deps=R7_TOOLCHAIN_DEPS + tuple(deps))


# The earlier-phase outputs that phases name by fixed path, each with the
# wired script that writes its key file when that path is its output
# directory (these scripts take their output directory as an argument). An
# R7 phase's own output is the fixed prefix its script installs to. A fixed
# dependency no wired script writes would stop every build that names it,
# so --check refuses one.
FIXED_OUTPUT_PRODUCERS = {
    "/tmp/r5-build/gcc152": "build-gcc-15.2.sh",
    "/tmp/r6-build/glibc": "build-glibc.sh",
    "/tmp/r5-build/binutils-final": "build-binutils-tcc.sh",
}


# The variables kbuild takes from the environment that change what it
# builds: the build stamps and version suffix, the extra compiler,
# assembler, host-tool and userprog flags, the toolchain choice (LLVM,
# LLVM_IAS, CROSS_COMPILE), the configuration it reads (KCONFIG_CONFIG,
# KBUILD_KCONFIG) and whether it records absolute source paths. ARCH is not
# among them: the script passes it on make's command line, which overrides
# the environment.
KERNEL_ENV = ("KBUILD_BUILD_TIMESTAMP", "KBUILD_BUILD_USER",
              "KBUILD_BUILD_HOST", "KBUILD_BUILD_VERSION", "KCFLAGS",
              "KCPPFLAGS", "KAFLAGS", "KRUSTFLAGS", "LOCALVERSION",
              "HOSTCFLAGS", "HOSTCXXFLAGS", "HOSTLDFLAGS", "HOSTLDLIBS",
              "HOSTRUSTFLAGS", "USERCFLAGS", "USERLDFLAGS", "LLVM",
              "LLVM_IAS", "CROSS_COMPILE", "KCONFIG_CONFIG",
              "KBUILD_KCONFIG", "KBUILD_ABS_SRCTREE")

# musl's configure reads these two from the environment as well: the
# prefix of the tools it builds with, and the compiler runtime it links.
MUSL_ENV = ("CROSS_COMPILE", "LIBCC")

PHASE_TABLE = {
    # R4 scripts — manually wired (their own prelude markers, so --refresh
    # leaves them alone) but kept here for completeness.
    "build-hex0.sh": phase(
        "hex0", "stage0-posix-Release_1.9.1", "stage0-posix", "Release_1.9.1",
        inputs=[vendor("hex0-seed.AMD64.bin"),
                vendor("minimal-bootstrap-sources.tar.gz")],
        shape="single-file"),
    "build-stage0-posix.sh": phase(
        "stage0-posix", "Release_1.9.1", "stage0-posix", "Release_1.9.1",
        inputs=[vendor("minimal-bootstrap-sources.tar.gz")],
        # The script itself takes a hex0 found in its own output
        # directory by content (--input) instead of this key file.
        deps=['$(dirname "${HEX0}")/.cache-key.hex']),
    "build-mescc-tools.sh": phase(
        "mescc-tools", "Release_1.9.1", "stage0-posix", "Release_1.9.1",
        inputs=[vendor("minimal-bootstrap-sources.tar.gz")],
        deps=[key_of("STAGE0_ABS")]),
    "build-mes.sh": phase(
        "mes", "0.27.1", "mescc-tools", "Release_1.9.1",
        inputs=[vendor("mes-0.27.1.tar.gz"), vendor("nyacc-1.09.1.tar.gz")],
        deps=[key_of("MESCC_TOOLS_ABS")]),
    "build-tcc.sh": phase(
        "tinycc-bootstrappable", "ea3900f6", "mes", "0.27.1",
        inputs=[vendor("tinycc-bootstrappable.tar.gz")],
        deps=[key_of("MES_ABS"), key_of("MESCC_TOOLS_ABS")]),

    # R5 scripts.
    "build-tcc-shim.sh": phase(
        "tcc-shim", "0.1", "tcc", "boot",
        inputs=[vendor("tinycc-bootstrappable.tar.gz")],
        # $BUILD_ABS is the R4 build root: the tcc and mes phases' outputs.
        deps=["${BUILD_ABS}/tcc/.cache-key.hex",
              "${BUILD_ABS}/mes/.cache-key.hex"],
        shape="dir-shim"),
    "build-tinycc-mes.sh": phase(
        "tinycc-mes", "0.9.27", "mes", "0.27.1",
        inputs=[vendor("tinycc-mes.tar.gz"), "${_script_dir}/_synth-mes-libc.sh"],
        # $MES_SHARE_ABS is <mes output>/share/mes-0.27.1.
        deps=[key_of("SHIM_ABS"), "${MES_SHARE_ABS%/share/*}/.cache-key.hex"]),
    "build-tinycc-musl.sh": phase(
        "tinycc-musl", "0.9.27", "tinycc", "musl",
        inputs=[vendor("tinycc-mes.tar.gz")],
        deps=[key_of("TINYCC_MES_ABS"), key_of("MUSL_TCC_ABS")]),
    "build-binutils-tcc.sh": phase(
        "binutils", "2.46.0", "tinycc-musl", "0.9.27",
        inputs=[vendor("binutils-2.46.0.tar.xz"),
                "${PATCHES_ABS}/deterministic.patch",
                "${PATCHES_ABS}/fix-tinycc-attribute.patch"],
        deps=[key_of("TINYCC_MUSL_ABS")]),
    "build-gcc-4.6.sh": phase(
        "gcc", "4.6.4", "tinycc-musl-binutils", "1",
        inputs=[vendor("gcc-core-4.6.4.tar.gz"), vendor("gmp-4.3.2.tar.gz"),
                vendor("mpfr-2.4.2.tar.gz"), vendor("mpc-1.0.3.tar.gz"),
                "${PATCHES_ABS}/no-system-headers.patch"],
        deps=[key_of("TINYCC_MUSL_ABS"), key_of("BINUTILS_ABS")]),
    "build-gcc-4.6-cxx.sh": phase(
        "gcc-cxx", "4.6.4", "gcc", "4.6.4",
        inputs=[vendor("gcc-core-4.6.4.tar.gz"), vendor("gcc-g++-4.6.4.tar.gz"),
                vendor("gmp-4.3.2.tar.gz"), vendor("mpfr-2.4.2.tar.gz"),
                vendor("mpc-1.0.3.tar.gz"),
                "${PATCHES_ABS}/no-system-headers.patch"],
        deps=[key_of("GCC46_ABS"), key_of("MUSL_ABS"), key_of("BINUTILS_ABS")]),
    "build-musl-tcc.sh": phase(
        "musl", "1.2.5", "tinycc-musl", "0.9.27",
        inputs=[vendor("musl-1.2.6.tar.gz"), vendor("musl-sigsetjmp.patch")],
        deps=[key_of("SHIM_ABS")], env=MUSL_ENV),
    "build-musl-gcc.sh": phase(
        "musl-gcc", "1.2.5", "gcc", "4.6.4",
        inputs=[vendor("musl-1.2.6.tar.gz")],
        deps=[key_of("GCC46_ABS"), key_of("BINUTILS_ABS"),
              key_of("TINYCC_MUSL_ABS")], env=MUSL_ENV),
    "build-gcc-10.4.sh": phase(
        "gcc", "10.4.0", "gcc-4.6-cxx", "4.6.4",
        inputs=[vendor("gcc-10.4.0.tar.xz"), vendor("gmp-6.2.1.tar.xz"),
                vendor("mpfr-4.2.2.tar.xz"), vendor("mpc-1.3.1.tar.gz"),
                vendor("isl-0.24.tar.bz2")],
        deps=[key_of("GCC46CXX_ABS"), key_of("MUSL_ABS"),
              key_of("BINUTILS_ABS")]),
    "build-gcc-15.2.sh": phase(
        "gcc", "15.2.0", "gcc-10.4", "10.4.0",
        inputs=[vendor("gcc-15.2.0.tar.xz"), vendor("gmp-6.3.0.tar.xz"),
                vendor("mpfr-4.2.2.tar.xz"), vendor("mpc-1.3.1.tar.gz"),
                vendor("isl-0.24.tar.bz2")],
        deps=[key_of("GCC104_ABS"), key_of("MUSL_ABS"), key_of("BINUTILS_ABS")]),

    # R6 scripts.
    "build-linux-headers.sh": phase(
        # Built with the host gcc (host_gcc in the toolchain identity), so
        # no earlier phase.
        "linux-headers", "6.6.142", "gcc", "10.4.0",
        inputs=[vendor("linux-6.18.7.tar.xz")]),
    "build-glibc.sh": phase(
        "glibc", "2.42", "gcc-10.4", "10.4.0",
        inputs=[vendor("glibc-2.42.tar.xz"), "${_script_dir}/_r6_glibc_shasums.sh"],
        deps=[key_of("GCC_ABS"), key_of("BINUTILS_ABS"),
              key_of("LINUX_HEADERS_ABS")]),
    # An exec wrapper, not a build: never wired (see
    # tests/integration/binary_cache/t_a3_r5_r9_static_smoke.sh).
    "build-cc-wrapper-glibc.sh": phase(
        "gcc-wrapper-glibc", "1.0", "gcc-15.2", "15.2.0",
        deps=[key_of("GCC_15_2_ABS"), key_of("GLIBC_ABS")]),

    # R7 scripts.
    "build-libxcrypt.sh": r7_phase(
        "libxcrypt", "4.4.36", "libxcrypt-4.5.2.tar.xz"),
    "build-bash.sh": r7_phase("bash", "5.2", "bash-5.3.tar.gz"),
    "build-coreutils.sh": r7_phase(
        "coreutils", "9.5", "coreutils-9.11.tar.xz"),
    # util-linux also builds on the ncurses in /tmp/r7-build/ncurses
    # (NCURSES_CFLAGS, NCURSES_LIBS), but that ncurses is built by hand:
    # no wired script writes its key file, and a --dep-key-file on it would
    # stop every util-linux build. Until a wired build-ncurses.sh exists,
    # util-linux's key does not cover it (CACHE-KEY-SCHEMA.md, "Known gaps").
    "build-util-linux.sh": r7_phase(
        "util-linux", "2.41", "util-linux-2.42.tar.xz"),
    "build-linux-pam.sh": r7_phase(
        "linux-pam", "1.6", "Linux-PAM-1.5.3.tar.xz",
        deps=["/tmp/r7-build/libxcrypt/.cache-key.hex"]),
    "build-shadow.sh": r7_phase(
        "shadow", "4.16", "shadow-4.19.4.tar.xz",
        deps=["/tmp/r7-build/libxcrypt/.cache-key.hex",
              "/tmp/r7-build/pam/.cache-key.hex"]),

    # R8 scripts.
    "build-linux-kernel.sh": phase(
        # Built with the host gcc (host_gcc in the toolchain identity), so
        # no earlier phase; the config snapshot is a recipe file it reads.
        "linux-kernel", "6.6.142", "gcc-wrapper", "1.0",
        inputs=[vendor("linux-6.6.142.tar.xz"), "${CONFIG_ABS}"],
        env=KERNEL_ENV),

    # R9 scripts: deferred, never wired yet (see the static smoke gate).
    "build-systemd.sh": phase(
        "systemd", "257.9", "gcc-wrapper", "1.0",
        deps=[key_of("CC_WRAPPER_ABS")]),
    "build-initramfs.sh": phase(
        "initramfs", "1.0", "userspace-chain", "1.0",
        deps=[key_of("ROOTFS_ABS")]),
    "build-minimal-initramfs.sh": phase(
        "minimal-initramfs", "1.0", "userspace-chain", "1.0",
        deps=[key_of("ROOTFS_ABS")]),
}

PRELUDE_MARKER_START = "# ---- A3 P5 cache prelude (auto-wired) ----"
PRELUDE_MARKER_END = "# ---- /A3 P5 cache prelude --------------------"
POSTLUDE_MARKER_START = "# ---- A3 P5 cache postlude (auto-wired) ----"
POSTLUDE_MARKER_END = "# ---- /A3 P5 cache postlude -------------------"

# A phase's .cache-key.hex names the finished output beside it, and the
# next phase reads it as its --dep-key-file. So the prelude drops an earlier
# run's key before anything else, and only a restored cache hit, or the
# postlude once the build has finished, writes the new one: a build that
# removes and recreates its output directory cannot lose it, and a build
# that fails leaves none behind.
KEY_FILE_COMMENT = (
    "# The key file names the finished output beside it: a restored cache\n"
    "# hit or the postlude writes it, so drop an earlier run's key first.\n")


def render_identity_flags(spec, indent):
    """The flag lines of the identity block's ``cache_phase_prepare`` call,
    each ending in a line continuation, then the call's ``|| exit $?``."""
    flags = [
        f"--package-name={spec.pkg}",
        f"--package-version={spec.version}",
        f"--toolchain-name={spec.tool}",
        f"--toolchain-version={spec.tool_version}",
    ]
    flags += [f'--input="{path}"' for path in spec.inputs]
    flags += [f"--env={name}" for name in spec.env]
    flags += [f'--dep-key-file="{path}"' for path in spec.deps]
    lines = "".join(f"{indent}{flag} \\\n" for flag in flags)
    return lines + f"{indent}|| exit $?\n"


def render_prelude(spec):
    pkg_name = spec.pkg
    # ``dir-shim`` scripts (e.g. build-tcc-shim.sh) use ``SHIM_ABS`` instead
    # of ``OUT_ABS``. Alias upfront so the cache-helper sees what it expects.
    alias_block = ""
    if spec.shape == "dir-shim":
        alias_block = 'OUT_ABS="${SHIM_ABS:-${OUT_ABS:-}}"\n'

    flags = render_identity_flags(spec, "    ")
    block = f'''{PRELUDE_MARKER_START}
{alias_block}
_script_dir="$(cd "$(dirname "${{BASH_SOURCE[0]}}")" && pwd)"
_repo_root="$(cd "${{_script_dir}}/../../../.." && pwd)"
# shellcheck source=/dev/null
source "${{_repo_root}}/recipes/cache/scripts/cache-helper.sh"

{KEY_FILE_COMMENT}rm -f "${{OUT_ABS}}/.cache-key.hex"
if cache_repro_binary_cache_client_bin >/dev/null 2>&1; then
  # The identity covers what reaches the build: each --input's content,
  # the environment (cache-helper.sh) and each earlier phase's key, whose
  # missing key file stops the build rather than drop the dependency.
  cache_phase_prepare "${{BASH_SOURCE[0]}}" "${{OUT_ABS}}" \\
{flags}  echo "[cache] {pkg_name} cache-entry-key=${{CACHE_KEY_HEX}}"
  if [[ "${{CACHE_HIT}}" == "1" ]]; then
    if [[ -d "${{OUT_ABS}}/prefix" ]]; then
      cp -a "${{OUT_ABS}}/prefix/." "${{OUT_ABS}}/"
      rm -rf "${{OUT_ABS}}/prefix"
      echo "${{CACHE_KEY_HEX}}" > "${{OUT_ABS}}/.cache-key.hex"
      echo "[cache hit] {pkg_name} from cache"
      exit 0
    fi
    rm -rf "${{OUT_ABS}}/prefix"
  fi
fi
{PRELUDE_MARKER_END}
'''
    return block


def render_postlude_block(r7):
    """The postlude, marker to marker: publish the finished output, then
    record its key beside it for the phases that build on it."""
    if r7:
        return f'''{POSTLUDE_MARKER_START}
if [ -n "${{CACHE_KEY_HEX:-}}" ]; then
  cache_phase_publish "${{OUT_ABS}}" || true
  echo "${{CACHE_KEY_HEX}}" > "${{OUT_ABS}}/.cache-key.hex"
fi
{POSTLUDE_MARKER_END}
'''
    return f'''{POSTLUDE_MARKER_START}
if [[ -n "${{CACHE_KEY_HEX:-}}" ]]; then
  cache_phase_publish "${{OUT_ABS}}"
  echo "${{CACHE_KEY_HEX}}" > "${{OUT_ABS}}/.cache-key.hex"
fi
{POSTLUDE_MARKER_END}
'''


def render_postlude(spec):
    return "\n" + render_postlude_block(r7=False)


def find_prelude_insert_pos(lines):
    """Return the line index AFTER which the prelude should be inserted.

    Looks for ``OUT_ABS=`` (or ``SHIM_ABS=``) assignment near the top.
    Falls back to ``mkdir -p "$OUT"`` or ``mkdir -p "$SHIM_OUT"``."""
    last_out_abs = -1
    last_mkdir_out = -1
    for i, line in enumerate(lines):
        if (line.startswith("OUT_ABS=") or line.startswith("SHIM_ABS=")) \
                and i < 80:
            last_out_abs = i
        if ('mkdir -p "$OUT"' in line or
            'mkdir -p "$SHIM_OUT"' in line) and i < 80:
            last_mkdir_out = i
    if last_out_abs >= 0:
        return last_out_abs + 1
    if last_mkdir_out >= 0:
        return last_mkdir_out + 1
    return -1


def find_r7_prefix(lines):
    """Hardcoded-prefix scripts (R7+) use ``--prefix=/tmp/r7-build/<pkg>``.

    Returns the prefix path string, or None if not found."""
    for line in lines:
        m = re.search(r'--prefix=(/tmp/r\d+-build/\S+)', line)
        if m:
            return m.group(1).rstrip('"\'\\')
    return None


def render_prelude_r7(spec, prefix_path):
    pkg_name = spec.pkg
    flags = render_identity_flags(spec, "      ")
    block = f'''{PRELUDE_MARKER_START}
# Hardcoded-prefix R7+ wiring: prefix derived from --prefix= line.
__R7_OUT_ABS="{prefix_path}"
{KEY_FILE_COMMENT}rm -f "$__R7_OUT_ABS/.cache-key.hex"
__R7_REPO_ROOT="$(cd "$(dirname "${{BASH_SOURCE[0]}}")/../../../.." && pwd 2>/dev/null || echo "")"
if [ -n "$__R7_REPO_ROOT" ] && [ -f "$__R7_REPO_ROOT/recipes/cache/scripts/cache-helper.sh" ]; then
  # shellcheck source=/dev/null
  . "$__R7_REPO_ROOT/recipes/cache/scripts/cache-helper.sh"
  if cache_repro_binary_cache_client_bin >/dev/null 2>&1; then
    OUT_ABS="$__R7_OUT_ABS"
    mkdir -p "$OUT_ABS"
    # The identity covers what reaches the build: each --input's content,
    # the environment (cache-helper.sh) and each earlier phase's key, whose
    # missing key file stops the build rather than drop the dependency.
    cache_phase_prepare "${{BASH_SOURCE[0]}}" "$OUT_ABS" \\
{flags}    echo "[cache] {pkg_name} cache-entry-key=${{CACHE_KEY_HEX}}"
    if [ "${{CACHE_HIT}}" = "1" ]; then
      if [ -d "$OUT_ABS/prefix" ]; then
        cp -a "$OUT_ABS/prefix/." "$OUT_ABS/"
        rm -rf "$OUT_ABS/prefix"
        echo "${{CACHE_KEY_HEX}}" > "$OUT_ABS/.cache-key.hex"
        echo "[cache hit] {pkg_name} from cache"
        exit 0
      fi
      rm -rf "$OUT_ABS/prefix"
    fi
  fi
fi
{PRELUDE_MARKER_END}
'''
    return block


def render_postlude_r7():
    return "\n" + render_postlude_block(r7=True)


def find_r7_prelude_insert_pos(lines):
    """For R7+ scripts: insert right after the ``set -e`` line near top."""
    for i, line in enumerate(lines):
        if line.strip().startswith("set -e") and i < 5:
            return i + 1
    # Fallback: after shebang
    return 1


def already_wired(content):
    return (PRELUDE_MARKER_START in content) or \
           ("cache_phase_prepare " in content)


R7_OUT = re.compile(r'^__R7_OUT_ABS="([^"]+)"', re.M)


def key_file_producers(scripts):
    """Each fixed output directory a wired script writes its key file
    into, mapped to that script; ``scripts`` maps a script's name to its
    content."""
    producers = {}
    for name, content in scripts.items():
        out = R7_OUT.search(content)
        if out and already_wired(content):
            producers[out.group(1)] = name
    for out, name in FIXED_OUTPUT_PRODUCERS.items():
        if name in scripts and already_wired(scripts[name]):
            producers[out] = name
    return producers


def unwritten_dep_key_files(spec, producers):
    """The earlier-phase key files ``spec`` names by fixed path that no
    wired script writes. A dependency named in the script's own variables
    is the caller's to supply, and is not judged here."""
    unwritten = []
    for dep in spec.deps:
        if not dep.startswith("/"):
            continue
        directory, _, base = dep.rpartition("/")
        if base != ".cache-key.hex" or directory not in producers:
            unwritten.append(dep)
    return unwritten


def block_span(content, start_marker, end_marker, begin=0):
    """(start, end) of the block from ``start_marker`` through the end of
    the line holding ``end_marker``; None without the start marker, and
    (start, -1) without the end marker."""
    start = content.find(start_marker, begin)
    if start < 0:
        return None
    end = content.find(end_marker, start)
    if end < 0:
        return (start, -1)
    newline = content.find("\n", end)
    return (start, len(content) if newline < 0 else newline + 1)


def render_auto_prelude(content, prelude_text, spec):
    """The prelude PHASE_TABLE renders for an auto-wired script, in the
    shape its current prelude has (the OUT_ABS hook or the R7 prefix, which
    the build's own ``--prefix=`` line names)."""
    if "__R7_OUT_ABS=" in prelude_text:
        body = content.replace(prelude_text, "", 1)
        prefix = find_r7_prefix(body.splitlines(keepends=True))
        if prefix is None:
            return None
        return render_prelude_r7(spec, prefix)
    return render_prelude(spec)


# Any wired script's prelude and postlude, the auto-wired (P5) ones and the
# hand-wired R4 (P3/P4) ones alike.
ANY_PRELUDE = re.compile(
    r"^# ---- A3 P\d cache prelude.*?^# ---- /A3 P\d cache prelude[^\n]*\n?",
    re.M | re.S)
ANY_POSTLUDE = re.compile(
    r"^# ---- A3 P\d cache postlude.*?^# ---- /A3 P\d cache postlude[^\n]*\n?",
    re.M | re.S)
KEY_FILE_WRITE = re.compile(r'>\s*"[^"\n]*/\.cache-key\.hex"')
KEY_FILE_DROP = re.compile(r'^\s*rm -f "[^"\n]*/\.cache-key\.hex"\s*$', re.M)


def key_file_lifecycle_errors(content):
    """What keeps a wired script from naming only a finished output in its
    key file: its prelude must drop an earlier key before the client check,
    write the key only on a restored cache hit (right before ``exit 0``),
    and its postlude must write it once the build has finished."""
    prelude = ANY_PRELUDE.search(content)
    postlude = ANY_POSTLUDE.search(content)
    if prelude is None or postlude is None:
        return ["cache_phase_prepare outside a cache prelude/postlude pair"]
    errors = []
    text = prelude.group(0)
    drop = KEY_FILE_DROP.search(text)
    client = text.find("cache_repro_binary_cache_client_bin")
    if drop is None or (client >= 0 and drop.start() > client):
        errors.append("prelude does not drop an earlier .cache-key.hex "
                      "before the client check")
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if KEY_FILE_WRITE.search(line):
            following = [rest.strip() for rest in lines[i + 1:i + 4]]
            if "exit 0" not in following:
                errors.append("prelude writes .cache-key.hex before the "
                              "build (outside a restored cache hit): "
                              + line.strip())
    if not KEY_FILE_WRITE.search(postlude.group(0)):
        errors.append("postlude does not write .cache-key.hex after the build")
    return errors


def refresh_one(path, spec, write):
    """Re-render the auto-wired prelude and postlude of ``path`` from
    ``spec``.

    Returns (status, note): ``current`` when both already match,
    ``refreshed`` / ``stale`` when either differs (written only when
    ``write``), ``skipped`` for a script without the auto-wired marker."""
    with open(path, "r", encoding="utf-8") as f:
        content = f.read()
    span = block_span(content, PRELUDE_MARKER_START, PRELUDE_MARKER_END)
    if span is None:
        if "cache_phase_prepare " in content:
            errors = key_file_lifecycle_errors(content)
            if errors:
                return ("error", "; ".join(errors))
            return ("skipped", "manually wired; edit its identity block by hand")
        return ("skipped", "not wired")
    start, end = span
    if end < 0:
        return ("error", "prelude start marker without its end marker")
    prelude = render_auto_prelude(content, content[start:end], spec)
    if prelude is None:
        return ("error", "R7 prelude without a --prefix= line")
    post_span = block_span(content, POSTLUDE_MARKER_START,
                           POSTLUDE_MARKER_END, end)
    if post_span is None or post_span[1] < 0:
        return ("error", "auto-wired prelude without its postlude")
    post_start, post_end = post_span
    postlude = render_postlude_block(r7="__R7_OUT_ABS=" in prelude)
    rendered = (content[:start] + prelude + content[end:post_start] +
                postlude + content[post_end:])
    if rendered == content:
        return ("current", "identity block and postlude match PHASE_TABLE")
    if not write:
        return ("stale", "identity block or postlude differs from PHASE_TABLE")
    with open(path, "w", encoding="utf-8") as f:
        f.write(rendered)
    return ("refreshed", "identity block and postlude re-rendered")


def wire_one(path, spec, dry_run):
    with open(path, "r", encoding="utf-8") as f:
        content = f.read()
    if already_wired(content):
        return ("skipped", "already wired")
    lines = content.splitlines(keepends=True)
    pos = find_prelude_insert_pos(lines)
    if pos >= 0:
        prelude = render_prelude(spec)
        postlude = render_postlude(spec)
        new_lines = lines[:pos] + [prelude] + lines[pos:] + [postlude]
        new_content = "".join(new_lines)
        if dry_run:
            return ("would-wire", f"OUT_ABS hook (+{prelude.count(chr(10))} prelude, "
                                  f"+{postlude.count(chr(10))} postlude lines)")
        with open(path, "w", encoding="utf-8") as f:
            f.write(new_content)
        return ("wired", "OUT_ABS hook")

    # R7+ hardcoded-prefix shape.
    prefix = find_r7_prefix(lines)
    if prefix:
        r7_pos = find_r7_prelude_insert_pos(lines)
        prelude = render_prelude_r7(spec, prefix)
        postlude = render_postlude_r7()
        new_lines = lines[:r7_pos] + [prelude] + lines[r7_pos:] + [postlude]
        new_content = "".join(new_lines)
        if dry_run:
            return ("would-wire", f"R7-prefix hook (prefix={prefix})")
        with open(path, "w", encoding="utf-8") as f:
            f.write(new_content)
        return ("wired", f"R7-prefix hook ({prefix})")

    return ("error", "could not find $OUT_ABS / mkdir / --prefix= hook point")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo-root", required=True)
    parser.add_argument("--dry-run", action="store_true")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--refresh", action="store_true",
                      help="re-render the auto-wired preludes from PHASE_TABLE")
    mode.add_argument("--check", action="store_true",
                      help="exit 1 if an auto-wired prelude or postlude "
                           "differs from PHASE_TABLE, or a hand-wired one "
                           "writes its key file out of order; writes nothing")
    parser.add_argument("--only", action="append", default=[],
                        help="restrict to listed scripts (basename)")
    args = parser.parse_args()
    repo_root = Path(args.repo_root)
    search_dirs = [
        repo_root / "recipes" / "bootstrap" / "tcc-chain" / "scripts",
        repo_root / "recipes" / "bootstrap" / "kernel" / "scripts",
        repo_root / "recipes" / "bootstrap" / "systemd" / "scripts",
    ]
    counts = {}

    def report(status, name, note):
        print(f"{status:>12} {name}: {note}")
        counts[status] = counts.get(status, 0) + 1

    paths = {}
    for d in search_dirs:
        if d.is_dir():
            for path in sorted(d.glob("build-*.sh")):
                paths.setdefault(path.name, path)
    scripts = {name: path.read_text(encoding="utf-8")
               for name, path in paths.items()}
    producers = key_file_producers(scripts)
    for name in args.only:
        if name not in paths and name not in PHASE_TABLE:
            report("error", name, "--only names no build script and no "
                                  "PHASE_TABLE entry")
    for name in PHASE_TABLE:
        if name not in paths and (not args.only or name in args.only):
            report("error", name, "PHASE_TABLE entry for a script that "
                                  "does not exist")
    for name, path in paths.items():
        if args.only and name not in args.only:
            continue
        if name not in PHASE_TABLE:
            if already_wired(scripts[name]):
                report("error", name, "carries cache wiring but has no "
                                      "PHASE_TABLE entry")
            else:
                print(f"SKIP {name}: no PHASE_TABLE entry")
            continue
        unwritten = unwritten_dep_key_files(PHASE_TABLE[name], producers)
        if unwritten:
            report("error", name, "no wired script writes the earlier-phase "
                                  "key file " + ", ".join(unwritten))
            continue
        if args.refresh or args.check:
            status, note = refresh_one(
                path, PHASE_TABLE[name],
                write=args.refresh and not args.dry_run)
        else:
            status, note = wire_one(path, PHASE_TABLE[name], args.dry_run)
        report(status, name, note)
    print("\nTotal: " + str(sum(counts.values())) + "; " +
          "; ".join(f"{k}: {v}" for k, v in sorted(counts.items())))
    if counts.get("error"):
        return 1
    if args.check and counts.get("stale"):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
