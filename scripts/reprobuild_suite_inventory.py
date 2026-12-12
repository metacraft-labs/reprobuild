#!/usr/bin/env python3
"""Generate the M0 reprobuild test-suite inventory.

The default mode is static and quick: it reads the checked-in test edge table,
classifies the current tests, statically detects compiler flows in test bodies,
and writes a markdown report plus JSON details. Detection covers both explicit
compiler commands and calls through the repository's known compilation APIs;
it is deliberately described as static rather than exhaustive.

Use --run-suite in an isolated campaign worktree when a timed baseline is
needed. With --clean-first, that mode removes repo-local build outputs, runs
scripts/run_tests.sh once for the cold pass, and then runs N warm passes while
preserving each runner summary under bench-results.
"""

from __future__ import annotations

import argparse
import contextlib
import ast
import dataclasses
import functools
import hashlib
import json
import math
import os
import platform
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import typing
import warnings
from collections.abc import Callable, Mapping
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from typing import Any


DEFAULT_JSON = Path("benchmarks/reports/reprobuild-suite-m0-inventory.json")
DEFAULT_REPORT = Path("benchmarks/reports/reprobuild-suite-m0-baseline.md")
DEFAULT_SLOW_REVIEWS = Path("benchmarks/reports/reprobuild-suite-m0-slow-reviews.json")

# The human-readable half of the measurement environment. Build-local and
# untracked, for the same reason its JSON counterpart is: a `du` over a
# multi-GiB nimcache, a kernel/glibc version and a set of nix-store paths
# rewrite the document on every build and on every host. The TRACKED
# report keeps only what is stable and points here.
DEFAULT_ENVIRONMENT_REPORT = Path("build/reprobuild-suite-m0-environment.md")

# Paths measured by ``footprint``. Hoisted to a constant because the
# TRACKED report names them (which is stable) without their sizes (which
# are not).
FOOTPRINT_PATHS = (
    "build/bin",
    "build/test-bin",
    "build/nimcache",
    "build/lib",
    ".repro",
    "test-logs/results",
)
GENERATED_RESULTS_DIR = Path("bench-results/reprobuild-suite-m0")
SOURCE_FINGERPRINT_EXCLUDES = {
    DEFAULT_JSON.as_posix(),
    DEFAULT_REPORT.as_posix(),
    DEFAULT_SLOW_REVIEWS.as_posix(),
}
SLOW_REVIEW_CATEGORIES = {
    "product inefficiency",
    "runtime compilation",
    "redundant setup",
    "oversized fixture",
    "justified integration scope",
}

# The Nim compiler COMMANDS that actually run the compiler. ``check`` belongs
# here with ``c``/``cpp``/``js``: it runs the entire front end — parse, import
# resolution, macro expansion, semantic analysis — and stops before code
# generation. That changes what comes OUT of the run, not whether a compiler
# was spawned, and a test that shells out to it pays the same undeclared-input,
# uncached-rebuild, racing-compiler costs the ratchet exists to refuse.
# (Omitting ``check`` was a live hole. Together with the leading-whitespace
# anchor below and the executor-window bug in ``compiler_invocations``, TEN
# declared test sources spawned a real compiler and appeared in neither the
# detected set nor the reviewed baseline.)
# ``cc`` is deliberately NOT here: it is not a Nim command, and the C compiler
# spelled ``cc`` already has its own pattern below.
NIM_COMPILE_VERBS = r"(?:c|cpp|js|compile|check)"

# THE DISCRIMINATOR IS NIM'S SWITCH VOCABULARY. DO NOT "SIMPLIFY" IT BACK TO
# PUNCTUATION.
#
# The problem this solves: the product has a `check` verb too. `repro check
# --mode=pre-push --write-report` is the pre-push hook, and matching it would be
# the exact failure this whole check exists to avoid — flagging a test for
# driving reprobuild. It was a live false positive
# (`t_pre_push_lock_records_unmaterialized_declared_repo`) the first time the
# verb pattern was widened.
#
# The FIRST attempt at a discriminator keyed on the SEPARATOR, on the premise
# that nim spells long options `--name:value` while this repository's CLIs use
# `--name=value`. THAT PREMISE IS FALSE, and the compiler source says so:
# `codetracer-nim/compiler/commands.nim:140` reads
#
#     elif switch[i] in {':', '='}: arg = substr(switch, i + 1)
#
# with the same `{':', '='}` set again at :202. `nim c --out=x src.nim` is a
# perfectly ordinary Nim command line, so a separator-based rule left a body
# spelled `nimExe & " c --out=x src.nim"` undetected — the same walkable bypass,
# one punctuation mark over, reintroduced by the fix for it.
#
# Adding `=` to the separator rule is NOT the fix: that re-admits
# `--mode=pre-push` and trades one defect for the other forever. Punctuation
# cannot separate these two languages because they share it. The NAMES can:
# `--out`, `--nimcache`, `--compileOnly` are nim's vocabulary under EITHER
# separator, and `--mode` / `--write-report` are in it under neither.
#
# The vocabulary below is extracted from the `case switch.normalize` block of
# `processSwitch` in `codetracer-nim/compiler/commands.nim` (lines 648-1215),
# not assembled from memory. Names are stored already-normalized, and
# `_nim_normalize` reproduces `strutils.normalize` exactly — lowercase, drop
# underscores (`codetracer-nim/lib/pure/strutils.nim:313`) — so `--compileOnly`,
# `--compile_only` and `--COMPILEONLY` are all recognised, because nim
# recognises all three.
NIM_SWITCH_NAMES = frozenset("""
    advanced app asm assertions backend benchmarkvm boundchecks cc
    checks cincludes clearnimblepath clib clibdir colors compile
    compileonly compress context cppcompiletonamespace cppdefine cpu cs
    cursorinference deadcodeelim debugger debuginfo declaredlocs
    deepcopy def define defusages doccmd docinternal docroot
    docseesrcurl dynliboverride dynliboverrideall embedsrc errormax eval
    exceptions excessivestacktrace excludepath expandarc expandmacro
    experimental fieldchecks filenames floatchecks forcebuild fullhelp
    gc gencdeps gendeps genmapping genscript header help hint
    hintaserror hints hotcodereloading ic implicitstatic import include
    incremental index infchecks jsbigint64 legacy lib linedir linetrace
    link listcmd listfullpaths mangle maxcalldepthvm maxloopiterationsvm
    memtracker mm multimethods nanchecks newruntime nilchecks nilseqs
    nimbasepattern nimblepath nimcache nimmainprefix no-auto-filter
    noautofilter nocppexceptions noimportdoc nolinking nomain
    nonimblepath objchecks opt os out outdir overflowchecks panics
    parallelbuild passc passl path patterns processing profiler
    profilevm project putenv rangechecks raw refchecks run seqsv2
    showallmismatches shownonexports sinkinference skipcfg skipparentcfg
    skipprojcfg skipusercfg sourcemap spellsuggest stacktrace
    stacktracemsgs staticboundchecks stdinfile stdout stylecheck
    stylechecks suggest symbol symbolfiles taintmode threadanalysis
    threads tlsemulation trace trace-filter tracefilter track trackdirty
    trmacros undef unitsep usages usenimcache verbosity version warning
    warningaserror warnings
""".split())

# Nim's single-letter switch aliases, from the same case block (`of "out", "o"`
# and friends). Kept separate because a BARE `-r` is far too weak a signal on
# its own: these are only accepted when they carry a value (`-d:release`,
# `-o=bin`), which is how a real compile spells them.
NIM_SHORT_SWITCH_LETTERS = frozenset("abcdfghloprtuvwx")


def _nim_normalize(name: str) -> str:
    """`strutils.normalize`: lowercase, drop underscores. Nothing else."""
    return name.replace("_", "").lower()


class NimCompileVerbMatcher:
    """A nim compile verb followed by a switch from NIM'S OWN VOCABULARY.

    Duck-types the ``.search`` of a compiled pattern, because that is the only
    thing ``COMPILER_PATTERNS`` consumers call on it (one call site:
    ``compiler_invocations``). A class rather than one enormous regex
    alternation over 158 names: the membership test is a set lookup, it mirrors
    ``strutils.normalize`` exactly instead of approximating it in regex, and the
    next reader can see what the rule IS.

    The SHAPE is still a regex — quote, optional whitespace, compile verb,
    whitespace, a switch token — and it deliberately says nothing about the
    separator. ``--out:x``, ``--out=x`` and a bare ``--compileOnly`` are all the
    same shape here; which of them is a nim switch is decided by the name.
    """

    _SHAPE = re.compile(
        r"[\"']\s*" + NIM_COMPILE_VERBS + r"\s+(-{1,2})([A-Za-z][\w-]*)([:=]?)"
    )

    def search(self, text: str):
        for match in self._SHAPE.finditer(text):
            dashes, name, separator = match.groups()
            normalized = _nim_normalize(name)
            if len(dashes) == 2:
                if normalized in NIM_SWITCH_NAMES:
                    return match
            elif (
                separator
                and len(normalized) == 1
                and normalized in NIM_SHORT_SWITCH_LETTERS
            ):
                return match
        return None

COMPILER_PATTERNS = [
    ("nim-c", re.compile(r"(?<![\w-])nim\s+c(?:\s|[\"',\]]|$)")),
    ("nim-compile", re.compile(r"(?<![\w-])nim\s+compile(?:\s|[\"',\]]|$)")),
    ("nim-check", re.compile(r"(?<![\w-])nim\s+check(?:\s|[\"',\]]|$)")),
    ("nim-argv", re.compile(r"[\"']nim[\"'].{0,80}[\"']" + NIM_COMPILE_VERBS + r"[\"']")),
    ("nim-variable-argv", re.compile(
        r"\bnim(?:Exe|Bin|Compiler)\b.{0,80}[\"']" + NIM_COMPILE_VERBS + r"[\"']")),
    # Nim commands are often assembled in stages, for example
    # `compileVerb = "c --compileOnly ..."`, then `cmd = nimExe & compileVerb`,
    # then `execCmdEx(cmd)`. The data-flow pass in `compiler_invocations`
    # verifies that this fragment eventually reaches an executor.
    #
    # THE LEADING WHITESPACE IS NOT OPTIONAL TO ALLOW FOR. The compiler path is
    # normally resolved at run time (`findExe("nim")`, `quoteShell(nimExe)`) and
    # concatenated in FRONT of this fragment, which means the fragment almost
    # always begins with a separating space: `nimExe & " c --compileOnly ..."`.
    # An anchor that demanded the verb immediately after the quote therefore
    # missed the repository's most common spelling, not an exotic one.
    #
    # The switch is matched by NAME against nim's own vocabulary (see
    # `NimCompileVerbMatcher`) rather than as the four hard-coded flags it used
    # to be: `" c --threads:on ... --compileOnly ..."` is a real invocation in
    # this tree whose FIRST switch is not among those four. Requiring a nim
    # switch — not merely "a switch" — is what keeps the pattern off
    # `reproBin & " check --mode=pre-push"`.
    ("nim-compile-verb", NimCompileVerbMatcher()),
    ("nimble-build", re.compile(r"(?<![\w-])nimble\s+build(?:\s|[\"',\]]|$)")),
    ("gcc", re.compile(r"(?<![\w-])gcc(?:\s|[\"',\]]|$)")),
    ("g++", re.compile(r"(?<![\w-])g\+\+(?:\s|[\"',\]]|$)")),
    ("clang", re.compile(r"(?<![\w-])clang(?:\s|[\"',\]]|$)")),
    ("clang++", re.compile(r"(?<![\w-])clang\+\+(?:\s|[\"',\]]|$)")),
    ("cc", re.compile(r"(?<![\w-])cc(?:\s|[\"',\]]|$)")),
    ("c++", re.compile(r"(?<![\w-])c\+\+(?:\s|[\"',\]]|$)")),
    ("rustc", re.compile(r"(?<![\w-])rustc(?:\s|[\"',\]]|$)")),
    ("javac", re.compile(r"(?<![\w-])javac(?:\s|[\"',\]]|$)")),
    ("swiftc", re.compile(r"(?<![\w-])swiftc(?:\s|[\"',\]]|$)")),
    ("zig-build", re.compile(r"(?<![\w-])zig\s+build(?:\s|[\"',\]]|$)")),
    ("cargo-build", re.compile(r"(?<![\w-])cargo\s+build(?:\s|[\"',\]]|$)")),
    ("go-build", re.compile(r"(?<![\w-])go\s+build(?:\s|[\"',\]]|$)")),
    ("dotnet-build", re.compile(r"(?<![\w-])dotnet\s+build(?:\s|[\"',\]]|$)")),
    ("cmake-build", re.compile(r"(?<![\w-])cmake\s+--build(?:\s|[\"',\]]|$)")),
    ("make", re.compile(r"(?<![\w-])make(?:\s|[\"',\]]|$)")),
    ("ninja", re.compile(r"(?<![\w-])ninja(?:\s|[\"',\]]|$)")),
    ("dynamic-c-compiler", re.compile(r"\b(?:startProcess|execProcess)\(\s*(?:ccPath|crossGcc)\b")),
    # The add-on gates' static (musl) C toolchain for a guest architecture,
    # resolved by ``tests/e2e/addon/addon_testbed.staticCc(debArch)`` and run
    # by the gate itself (the exec probe's compile, the trace gate's
    # ``<sys/syscall.h>`` preprocessor read).
    ("static-c-compiler", re.compile(r"\bstaticCc\(")),
    ("wix-candle", re.compile(r"\bquoteShell\(candle\)")),
    ("wix-light", re.compile(r"\bquoteShell\(light\)")),
    ("inno-iscc", re.compile(r"\bquoteShell\(iscc\)")),
]

# Public Reprobuild APIs whose successful cold path materializes a Nim-compiled
# artifact. Keep this allow-list tied to authoritative implementation modules:
# importing an unrelated module that happens to export the same spelling must
# never classify a test as a runtime compiler flow.
#
# ``providerCompilePlan`` and ``interfaceLiftPlan`` are intentionally absent.
# They declare commands/build edges but do not execute a compiler. Their
# materializing counterparts below do. The two CLI-support adapters are
# included because their implementation unconditionally enters
# ``compileProfileToRbpi`` before adapting the result.
NIM_RUNTIME_COMPILER_API_MODULES: dict[str, dict[str, str]] = {
    "repro_interface_artifacts": {
        "compileProviderBinary": "repro-compile-provider-binary",
        "extractInterfaceFromModule": "repro-extract-interface",
        "liftInterfaceArtifact": "repro-lift-interface-artifact",
    },
    "repro_profile_compile": {
        "compileProfileBinary": "repro-compile-profile-binary",
        "compileProfileToRbpi": "repro-compile-profile-edge",
    },
    "repro_profile_compile/compile": {
        "compileProfileBinary": "repro-compile-profile-binary",
    },
    "repro_profile_compile/edge": {
        "compileProfileToRbpi": "repro-compile-profile-edge",
    },
    "repro_cli_support/home": {
        "compileAndAdaptHomeProfile": "repro-compile-home-profile",
    },
    "repro_cli_support/infra": {
        "compileAndAdaptSystemProfile": "repro-compile-system-profile",
    },
}

EXECUTOR_PATTERN = re.compile(
    r"\b(execCmdEx|execCmd|execProcess|startProcess|runShell|shellCommand|"
    r"runCommand|runNim|runSuccess|requireSuccess|requireNimSuccess)\b"
)

# ``ARGV_COMPILER_TOKEN`` used to live here. It gated the
# "inside an open executor call" branch of ``compiler_invocations`` on the line
# ALSO looking like an argv list (``"nim", "c",``), which made that branch
# unreachable for the concatenation spelling this repository actually uses and
# hid three real compiler spawns. The gate is now the open call alone, which
# strictly subsumes the old condition, so the constant had no remaining reader
# and is deleted rather than left as decoration.

PLATFORM_PATH_TOKENS = [
    "macos",
    "windows",
    "scoop",
    "launcher-isolation",
    "dotfiles-replacement",
    "system_generations",
    "integration-real",
]

PLATFORM_CONTENT_PATTERNS = [
    re.compile(r"\b(sudo|privileged|firewall|launchd|systemd\s+system|wsl|tart|lima)\b", re.I),
    re.compile(r"\b(real[-_ ]host|disposable[-_ ]vm|_vm\b|vm_)\b", re.I),
]

INTEGRATION_CONTENT_PATTERNS = [
    re.compile(r"\bbuild/bin/repro\b"),
    re.compile(r"\breproBin\b"),
    re.compile(r"\bexecCmdEx\("),
    re.compile(r"\bstartProcess\("),
    re.compile(r"\brunShell\("),
]

# --------------------------------------------------------------------------
# The pure-unit predicate
# --------------------------------------------------------------------------
#
# `pure unit` used to be whatever was left after the other classes had taken
# what they recognized. That is a name, not a safety property, and M4 measured
# what it cost: the residual class admitted 9 sources that spawn subprocesses,
# 48 that mutate the process environment and 4 that touch the network, and both
# groups in which consolidation produced failures were drawn from inside it.
# `execProcess` slipping past the subprocess pattern list is the specific tell —
# a denylist of primitives will miss the next primitive too.
#
# So the direction is inverted. Membership is granted on evidence, not on the
# absence of evidence, and the decisive check is an ALLOWLIST OF IMPORTS: a
# test cannot spawn, listen, dlopen or signal without reaching a module that
# grants it. Naming the modules a pure unit test may use fails closed against
# primitives nobody has thought of, because the new primitive still has to
# arrive through a module, and an unrecognized module is refused rather than
# waved through.
#
# Refusal is a real outcome here: `unclassified` means "this scan cannot show
# the test is safe to share a process", which is the honest answer and keeps
# the entry out of every consolidation group.
#
# The predicate is CLOSED over the test's repository-local file imports, and
# that closure is load-bearing rather than defensive. Until it existed, the
# allowlist only saw the test's own import clause, so a test that reached a
# forbidden primitive through a helper module sitting next to it declared
# nothing and was waved through. Measured on the tree that introduced this
# closure: 31 of 619 `pure unit` sources reach a disqualifier one or more hops
# away, and 20 of them are `libs/repro_lock_gen/tests/`, whose shared fixture
# starts a REAL loopback TCP listener on a background thread. That group was
# a compatible consolidation candidate — same owner, same dependency shape,
# eleven members — and consolidating it would have put eleven independent HTTP
# servers and their threads in one process. This is the same defect shape the
# `requiresReproBinary` scan had before it was replaced by taint propagation
# over the import graph (`scripts/repro_binary_reachability.nim`): a property
# of the whole reachable closure, decided by reading one file.
#
# What the closure does NOT follow, deliberately: a bare library import such
# as `import repro_lock_gen`. Those are the modules under test; following them
# would refuse essentially every test in the repository, because some module
# of almost every library reaches `osproc` or `net` somewhere. The boundary
# this closure draws is "code the test itself pulls in by PATH" — a sibling
# fixture, an `apps/` entry point, another library's `src/` reached
# relatively — which is exactly the code that runs in the test's process at
# module initialization without any library API being called.

PURE_UNIT_FORBIDDEN_MODULES = {
    # Subprocesses.
    "osproc",
    # Sockets, servers, clients, and the process-global async dispatcher.
    "net",
    "nativesockets",
    "asyncnet",
    "asyncdispatch",
    "asynchttpserver",
    "asyncfile",
    "asyncstreams",
    "httpclient",
    "smtp",
    "selectors",
    # Loading code into, or reaching outside, this process.
    "dynlib",
    "posix",
    "winlean",
    "os_proc",
    # Process-wide terminal and fault state.
    "terminal",
    "segfaults",
}

# Stdlib modules a pure unit test may use. Anything outside this set, and
# outside the project's own modules, is UNRECOGNIZED and refuses the entry.
PURE_UNIT_ALLOWED_STDLIB = {
    "algorithm", "assertions", "base64", "bitops", "cmdline", "colors",
    "complex", "cpuinfo", "critbits", "deques", "editdistance", "encodings",
    "enumerate", "enumutils", "exitprocs", "fenv", "hashes", "heapqueue",
    "importutils", "intsets", "isolation", "json", "jsonutils", "lenientops",
    "lists", "locks", "logging", "macrocache", "macros", "math", "md5",
    "memfiles", "monotimes", "objectdollar", "oids", "options", "os",
    "packedsets", "parsecfg", "parsecsv", "parsejson", "parseopt", "parsesql",
    "parseutils", "parsexml", "paths", "pegs", "punycode", "random",
    "rationals", "re", "rdstdin", "registry", "ropes", "sequtils", "sets",
    "sha1", "setutils", "streams", "strbasics", "strformat", "strmisc",
    "strscans", "strtabs", "strutils", "sugar", "syncio", "tables",
    "tempfiles", "times", "typetraits", "unicode", "unidecode", "unittest",
    "uri", "varints", "volatile", "with", "wordwrap", "xmlparser", "xmltree",
    "htmlparser", "typeinfo", "atomics", "genasts", "compilesettings",
    "effecttraits", "since", "sysrand", "dirs", "files", "symlinks",
    "appdirs", "widestrs", "decls", "私", "threading", "cstrutils",
    "strimpl", "envvars", "cpuload", "marshal", "endians", "bitset",
    "sums", "integerops", "vmutils", "stackframes", "formatfloat",
    "dollars", "tasks", "channels", "smartptrs", "sharedlist", "sharedtables",
}

# Symbols that mutate state the whole process shares, or that make module
# initialization depend on how the process was invoked. Each one is a reason a
# case can pass alone and behave differently with neighbours in the binary.
PURE_UNIT_DISQUALIFYING_SYMBOLS = [
    (re.compile(r"\bputEnv\("), "mutates the process environment"),
    (re.compile(r"\bdelEnv\("), "mutates the process environment"),
    (re.compile(r"\bsetCurrentDir\("), "mutates the process working directory"),
    (re.compile(r"\bgetAppFilename\("), "re-enters its own executable"),
    (re.compile(r"\bparamStr\(|\bparamCount\(|\bcommandLineParams\("),
     "module initialization reads the argument vector"),
    (re.compile(r"\bexecProcess\(|\bexecShellCmd\(|\bexecCmd\(|\bstartProcess\(|"
                r"\bexecCmdEx\("), "spawns a subprocess"),
    (re.compile(r"\bcreateThread\(|\bThread\["), "creates threads"),
    (re.compile(r"\baddExitProc\("), "registers a process-wide exit hook"),
    (re.compile(r"\bdisableParamFiltering\("),
     "reconfigures the process-wide unittest protocol"),
    # The peer-cache acceptance case: a fixed, non-zero port is an OS-global
    # name. Two tests in one process cannot both hold it, and the second one
    # fails with an OSError that has nothing to do with what it asserts.
    # `Port(0)` asks the kernel for a free port and is fine.
    (re.compile(r"\bPort\(\s*(?!0\s*\))[A-Za-z0-9_]+\s*\)"),
     "binds a fixed OS-global port"),
    (re.compile(r"\bbindAddr\(|\bjoinGroup\(|\bbindUnix\("),
     "binds an OS-global endpoint"),
]

IMPORT_LINE_RE = re.compile(
    r"(?m)^\s*(?:import|from|include)\s+([^\n#]+)"
)


def imported_module_roots(text: str) -> list[str]:
    """Every module name a source imports, one entry per name.

    Handles `import std/[a, b]`, `import std/a`, `import a, b`,
    `from x import y`, `import a as b`, and quoted relative paths.
    """
    roots: list[str] = []
    for match in IMPORT_LINE_RE.finditer(text):
        clause = match.group(1).strip()
        clause = re.sub(r"\s+as\s+\w+", "", clause)
        clause = re.sub(r"\s+except\b.*$", "", clause)
        # `from x import y` names the module in `x`; `y` is a symbol, not a
        # module, and treating it as one would refuse the file for importing
        # something unrecognized that was never a module at all.
        clause = re.sub(r"\s+import\b.*$", "", clause)
        # Bracket groups FIRST. `import std/[json, os, unittest]` is one
        # clause whose commas belong to the group, so splitting on commas
        # before expanding it yields `std/[json`, `os`, `unittest]` — and the
        # trailing `unittest]` is then an unrecognized module that refuses a
        # perfectly ordinary test. Expand the groups, then split what is left.
        def expand(group: re.Match[str]) -> str:
            prefix = group.group(1)
            for inner in group.group(2).split(","):
                inner = inner.strip()
                if inner:
                    roots.append(prefix + inner)
            return " "

        clause = re.sub(r"([\w/\.]*?)\[([^\]]*)\]", expand, clause, flags=re.S)
        for piece in clause.split(","):
            piece = piece.strip().strip('"')
            if not piece:
                continue
            roots.append(piece)
    return roots


def python_imported_module_names(text: str) -> list[str] | None:
    """Every module a Python source imports, read from its syntax tree.

    `imported_module_roots` is a line regex written for Nim, and a Python
    source keeps much of its prose in docstrings and string constants: run
    over the raw text, a docstring line that begins with "from " is taken for
    `from x import y`, the words after it are recorded as a module, and
    rewording the prose moves the tracked inventory. `ast` sees only code
    (https://docs.python.org/3/library/ast.html#ast.Import and
    #ast.ImportFrom), so string literals and comments cannot contribute.

    The names have the shape the regex produced for the same statements, so
    the verdict reasons of real imports do not change: `import a.b` yields
    `a.b`, `from a.b import c` yields `a.b`, and a relative `from ..a import
    b` yields `..a` (bare dots for `from . import b`). Imports nested in
    function bodies are included, in source order.

    Returns `None` when the text does not parse; the caller refuses such a
    source rather than falling back to the text scan this replaces.

    Warnings are silenced while parsing. `ast.parse` reports an invalid escape
    such as `"\\d"` as a SyntaxWarning, and under `-W error` (or
    `PYTHONWARNINGS=error`) that warning is raised as a SyntaxError, so the
    same source would be recorded as unparseable on one run and scanned on
    another, depending only on how the interpreter was started.
    """
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            tree = ast.parse(text)
    except (SyntaxError, ValueError):
        return None
    found: list[tuple[int, int, str]] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                found.append((node.lineno, node.col_offset, alias.name))
        elif isinstance(node, ast.ImportFrom):
            name = "." * node.level + (node.module or "")
            found.append((node.lineno, node.col_offset, name))
    found.sort(key=lambda entry: (entry[0], entry[1]))
    return [name for _line, _col, name in found]


def module_leaf(name: str) -> str:
    return name.replace("\\", "/").rstrip("/").split("/")[-1]


def project_module_prefixes(root: Path) -> set[str]:
    """Module roots owned by this repository, read from the tree, not guessed."""
    owned = {"repro", "repro_tests"}
    libs = root / "libs"
    if libs.is_dir():
        for entry in libs.iterdir():
            if entry.is_dir():
                owned.add(entry.name)
    return owned


def nim_code_only(text: str) -> str:
    """Blank Nim comments and string literals, preserving offsets.

    Adapted from `scripts/ct_test_surface_addressability.py:nim_code_only`,
    which is the reference implementation and carries the full rationale. The
    short version: this repository writes Nim inside Nim — whole fixture
    modules live in triple-quoted strings — so a scan of the raw bytes answers
    "what does this file MENTION" rather than "what does this file DO".

    Used for code-symbol references, including compiler-flow variable references.
    The import scan below
    deliberately still reads the raw text, because blanking string literals
    also blanks a quoted import path (`import "../../libs/x"`), and losing
    those would silently narrow the very closure this predicate walks.
    Measured at review over the 1,528 `origin/dev` (16a992fd5) test sources,
    with the population stated because an unqualified count here was wrong
    once already (it read "7"). Two readings, both small and both in the same
    direction: the code-only switch changes which disqualifying SYMBOL matches
    in a source's OWN text for 4 sources, and changes the pure-unit VERDICT —
    own file plus closure — for 1. Every one of them is already classified
    `integration` before the purity predicate is reached, so no verdict moves.
    That is not an argument, it is the both-ways set difference: running the
    `origin/dev` and closed predicates over the identical entry list moves 31
    entries `pure unit` -> `unclassified` and ZERO the other way. The gain is
    entirely in the closure arm, where doc comments describe primitives far
    more often.
    """
    out: list[str] = []
    i, n = 0, len(text)
    while i < n:
        ch = text[i]
        if ch == "#":
            if text.startswith("#[", i):  # block comment, nestable in Nim
                depth, j = 1, i + 2
                while j < n and depth > 0:
                    if text.startswith("#[", j):
                        depth += 1
                        j += 2
                    elif text.startswith("]#", j):
                        depth -= 1
                        j += 2
                    else:
                        j += 1
                out.append("".join(c if c == "\n" else " " for c in text[i:j]))
                i = j
                continue
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
            continue
        if text.startswith('"""', i):
            j = text.find('"""', i + 3)
            j = n if j < 0 else j + 3
            out.append("".join(c if c == "\n" else " " for c in text[i:j]))
            i = j
            continue
        if ch == "'" and not (i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_")):
            match = re.match(r"'(\\.[0-9]*|[^'\\])'", text[i:])
            if match:
                out.append(" " * match.end())
                i += match.end()
                continue
        if ch == '"':
            is_raw = i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_")
            j = i + 1
            while j < n and text[j] != "\n":
                if text[j] == '"':
                    if is_raw and text.startswith('""', j):
                        j += 2
                        continue
                    j += 1
                    break
                if not is_raw and text[j] == "\\":
                    j += 2
                    continue
                j += 1
            out.append(" " * (j - i))
            i = j
            continue
        out.append(ch)
        i += 1
    return "".join(out)


_NIM_SOURCE_CACHE: dict[Path, tuple[str, str]] = {}


def _nim_source(path: Path) -> tuple[str, str]:
    """`(raw, code_only)` for a Nim file, memoized.

    Memoized because the closure walk revisits shared fixtures — one
    `loopback_metadata_server.nim` is on the closure of twenty tests — and
    `nim_code_only` is a character-at-a-time scan.
    """
    cached = _NIM_SOURCE_CACHE.get(path)
    if cached is None:
        try:
            raw = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            raw = ""
        cached = (raw, nim_code_only(raw))
        _NIM_SOURCE_CACHE[path] = cached
    return cached


def repo_local_import_edges(root: Path, importer: Path, raw: str) -> list[Path]:
    """In-repository files `importer` pulls in by PATH, one hop.

    Only path-ish clauses resolve here: `./sibling`, `../../other/lib/src/mod`,
    `"../../libs/x/tests/y"`. A bare `import repro_lock_gen` is NOT an edge —
    see the module-level note on where this closure's boundary is drawn and
    why.
    """
    out: list[Path] = []
    seen: set[Path] = set()
    root = root.resolve()
    for name in imported_module_roots(raw):
        candidate = name.strip().strip('"').replace("\\", "/")
        if candidate.startswith(("std/", "pure/", "system/")):
            continue
        if not (candidate.startswith(".") or "/" in candidate):
            continue
        base = importer.parent / candidate
        for form in (base.with_suffix(".nim"), base / (base.name + ".nim")):
            try:
                resolved = form.resolve()
            except OSError:
                continue
            if not resolved.is_file():
                continue
            try:
                resolved.relative_to(root)
            except ValueError:
                # Outside the repository: a vendored or sibling checkout. Not
                # ours to read, and not something a consolidation decision in
                # this repository can act on.
                continue
            if resolved not in seen:
                seen.add(resolved)
                out.append(resolved)
            break
    return out


_IMPORT_CLOSURE_CACHE: dict[Path, tuple[Path, ...]] = {}


def repo_local_import_closure(root: Path, source: Path) -> tuple[Path, ...]:
    """Every in-repository file `source` reaches transitively by path import.

    Excludes `source` itself. Sorted, so a refusal reason names the same file
    on every run and the artifact stays byte-stable.
    """
    source = source.resolve()
    cached = _IMPORT_CLOSURE_CACHE.get(source)
    if cached is not None:
        return cached
    seen: set[Path] = set()
    stack = [source]
    while stack:
        current = stack.pop()
        raw, _code = _nim_source(current)
        for nxt in repo_local_import_edges(root, current, raw):
            if nxt != source and nxt not in seen:
                seen.add(nxt)
                stack.append(nxt)
    result = tuple(sorted(seen))
    _IMPORT_CLOSURE_CACHE[source] = result
    return result


def pure_unit_verdict(
    root: Path, spec: TestSpec, text: str
) -> tuple[bool, str]:
    """Decide whether `spec` is demonstrably safe to share a process.

    Returns `(True, reason)` only on positive evidence. Returns `(False, reason)`
    both for a test shown to be impure AND for one this scan cannot judge; the
    caller must treat the two the same way, because "unknown" and "unsafe" have
    the same consequence for consolidation.

    The scan covers the test's own source AND every in-repository file it
    reaches by path import. A refusal earned in the closure NAMES the file that
    earned it, so the reason is actionable rather than an unexplained
    downgrade.
    """
    owned = project_module_prefixes(root)
    source_path = (root / spec.source).resolve()
    # The caller already has the test's own text; reuse it rather than re-read,
    # so a caller that passes doctored text (a mutation test, for instance)
    # still gets the verdict for the text it passed.
    own_code = nim_code_only(text)
    scan: list[tuple[Path | None, str, str]] = [(None, text, own_code)]
    python_imports: list[str] | None = None
    if spec.language == "python":
        # A Python source's imports are read from its syntax tree, never from
        # the text: see `python_imported_module_names`. Its closure is not
        # walked, because that walk resolves Nim path imports to `.nim` files
        # and a Python import never names one.
        python_imports = python_imported_module_names(text)
        if python_imports is None:
            return False, (
                "cannot be parsed as Python, so its imports are unknown; "
                "refusing to call it pure rather than assuming it is"
            )
    else:
        for member in repo_local_import_closure(root, source_path):
            raw, code = _nim_source(member)
            scan.append((member, raw, code))

    for member, raw, code in scan:
        if member is None:
            through = ""
        else:
            # `as_posix()`, not the Path's native str: this string is RECORDED in
            # benchmarks/reports/reprobuild-suite-m0-inventory-sources.json and
            # then compared against a fresh scan, so an os.sep in it makes the
            # artifact host-specific. It had gone that way — 31 reasons were
            # written with Windows separators and could never match again on the
            # ubuntu-latest runner that is the only place `--check-inventory`
            # runs, so the gate was permanently red through no fault of the tree.
            # Normalising at the source keeps a regeneration from either host
            # byte-identical instead of flipping the file back and forth.
            try:
                through = f" (through `{member.relative_to(root).as_posix()}`)"
            except ValueError:
                through = f" (through `{member.as_posix()}`)"

        for pattern, why in PURE_UNIT_DISQUALIFYING_SYMBOLS:
            if pattern.search(code):
                return False, why + through

        names = (
            python_imports
            if member is None and python_imports is not None
            else imported_module_roots(raw)
        )
        for name in names:
            if name.startswith(".") or "/" in name and name.split("/")[0] in owned:
                continue
            head = name.split("/")[0]
            if head in owned:
                continue
            leaf = module_leaf(name)
            if head == "std" or head == "pure" or head == "system":
                candidate = leaf
            else:
                candidate = head
            if candidate in PURE_UNIT_FORBIDDEN_MODULES:
                return False, (
                    f"imports `{candidate}`, which grants out-of-process reach"
                    + through
                )
            if candidate in PURE_UNIT_ALLOWED_STDLIB:
                continue
            # Relative or vendored path we cannot resolve to a known module.
            if "/" in name or ".." in name:
                continue
            return False, (
                f"imports `{candidate}`, which this scan does not recognize; "
                "refusing to call it pure rather than assuming it is" + through
            )
    return True, "no subprocess, network, process-global mutation or unrecognized import"


@dataclasses.dataclass
class TestSpec:
    source: str
    binary: str
    defines: list[str]
    requires_repro_binary: bool
    target_os: str
    language: str = "nim"
    group: str = ""
    single_reason: str = ""

    @property
    def stem(self) -> str:
        return Path(self.source).stem

    @property
    def owner(self) -> str:
        parts = Path(self.source).parts
        if len(parts) >= 2 and parts[0] == "libs":
            return "/".join(parts[:2])
        if len(parts) >= 2 and parts[0] == "tools":
            return "/".join(parts[:2])
        if len(parts) >= 2 and parts[0] == "tests":
            return "/".join(parts[:2])
        if len(parts) >= 3 and parts[0] == "recipes":
            return "/".join(parts[:3])
        return parts[0] if parts else "."


def rel(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        return path.as_posix()


# An absolute POSIX path of at least two components, not preceded by a word
# character, ``:`` or ``/`` so that ``https://host/path`` and ``a/b/c`` are
# left alone.
ABSOLUTE_PATH_RE = re.compile(r"(?<![\w:/])((?:/[A-Za-z0-9._+~@%-]+){2,})")


def redact_absolute_paths(text: str) -> str:
    """Replace absolute host paths with ``<abs>/<basename>``.

    The tracked inventory must be byte-identical across checkouts. An
    absolute path defeats that for exactly the same reason an embedded
    timestamp does (spec §16.4), and ``$REPO_ROOT`` is not the only source
    of them: ``/nix/store/...`` entries in the recorded environment and the
    ``.so`` path in a loader-failure message are absolute and live outside
    the repository, so a guard that only looks for the repo root sees
    nothing wrong.

    The final component is kept because it is the part that carries signal
    (*which* library failed to load), and it is not host-specific.
    """
    return ABSOLUTE_PATH_RE.sub(
        lambda match: "<abs>/" + match.group(1).rsplit("/", 1)[-1], text
    )


def redact_absolute_paths_deep(value: Any) -> Any:
    """Apply :func:`redact_absolute_paths` to every string in a JSON tree.

    Keys are left alone; they are field names, never paths. This runs as the
    last step before the tracked artifact is written, so the no-absolute-path
    property is enforced by construction rather than by remembering to
    sanitize each new field that someone adds later.
    """
    if isinstance(value, str):
        return redact_absolute_paths(value)
    if isinstance(value, dict):
        return {key: redact_absolute_paths_deep(item) for key, item in value.items()}
    if isinstance(value, list):
        return [redact_absolute_paths_deep(item) for item in value]
    return value


# A ``now_utc()`` helper used to live here and stamped ``metadata.generatedAt``
# into the tracked inventory. It was removed rather than left unused: spec
# §16.4 forbids an embedded build timestamp because it makes the artifact
# differ on every regeneration even when nothing changed, and keeping a
# ready-made timestamp helper around invites exactly that regression.


def git_value(root: Path, *args: str) -> str:
    try:
        return subprocess.check_output(
            ["git", *args], cwd=root, text=True, stderr=subprocess.DEVNULL
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown"


def source_fingerprint(root: Path) -> str:
    """Fingerprint the exact source snapshot used by a timing run.

    Generated M0 reports are excluded so regenerating the report does not
    invalidate its own timing evidence. Every tracked path plus every relevant
    untracked path is hashed from worktree content, including executable and
    symlink state. The result is deliberately independent of HEAD and index
    state, so committing an otherwise identical measured tree does not make
    the checked-in timing evidence stale. Ignored build outputs are omitted.
    """
    digest = hashlib.sha256()
    try:
        raw = subprocess.check_output(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            cwd=root,
        )
    except (OSError, subprocess.CalledProcessError):
        raw = b""
        digest.update(b"GIT-LS-FILES-UNAVAILABLE\0")
    paths = sorted(
        path.decode("utf-8", errors="surrogateescape")
        for path in raw.split(b"\0")
        if path
    )
    for path in paths:
        if path in SOURCE_FINGERPRINT_EXCLUDES:
            continue
        source_path = root / path
        # A tracked deletion remains in git ls-files until it is committed.
        # Omit absent paths so an otherwise identical content snapshot has the
        # same fingerprint before and after that commit.
        if not os.path.lexists(source_path):
            continue
        digest.update(b"PATH\0")
        digest.update(path.encode("utf-8", errors="surrogateescape"))
        digest.update(b"\0")
        try:
            mode = source_path.lstat().st_mode
            if stat.S_ISLNK(mode):
                digest.update(b"SYMLINK\0")
                content = os.readlink(source_path).encode(
                    "utf-8", errors="surrogateescape"
                )
                digest.update(len(content).to_bytes(8, "big"))
                digest.update(content)
            elif stat.S_ISREG(mode):
                digest.update(b"REGULAR\0")
                digest.update(b"EXEC\0" if mode & 0o111 else b"NOEXEC\0")
                content = source_path.read_bytes()
                digest.update(len(content).to_bytes(8, "big"))
                digest.update(content)
            else:
                digest.update(("MODE\0" + oct(mode) + "\0").encode())
        except OSError:
            digest.update(b"MISSING\0")
        digest.update(b"\0")
    return digest.hexdigest()


def checkout_metadata(path: Path) -> dict[str, Any] | None:
    """Describe a Git checkout that contributes source to the suite run."""
    if not path.exists():
        return None
    top_level = git_value(path, "rev-parse", "--show-toplevel")
    if top_level == "unknown":
        return None
    root = Path(top_level)
    status = git_value(root, "status", "--short")
    return {
        "path": str(root),
        "head": git_value(root, "rev-parse", "HEAD"),
        "branch": git_value(root, "branch", "--show-current"),
        "dirty": status not in ("", "unknown"),
        "status": status,
    }


def external_source_checkouts(
    environ: Mapping[str, str] | None = None,
) -> dict[str, dict[str, Any]]:
    """Capture revisions for out-of-tree source consumed by integration tests.

    The CodeTracer subset tests intentionally exercise a real checkout and its
    sibling source producers. Merely recording their filesystem paths is not
    reproducible: those paths can advance independently of reprobuild. Record
    the exact Git state used by every timed run.
    """
    environment = os.environ if environ is None else environ
    candidates: dict[str, Path] = {}
    code_tracer_root = environment.get("CODETRACER_ROOT", "")
    if code_tracer_root:
        root = Path(code_tracer_root).expanduser().absolute()
        candidates["codetracer"] = root
        for name in [
            "codetracer-trace-format-nim",
            "isonim",
            "nim-acp",
            "nim-agent-harbor",
            "nim-agents",
            "nim-everywhere",
        ]:
            candidates[name] = root.parent / name
    elif environment.get("CODETRACER_SRC", ""):
        source = Path(environment["CODETRACER_SRC"]).expanduser().absolute()
        candidates["codetracer"] = source.parent if source.name == "src" else source

    fixture_isonim = environment.get("CODETRACER_TEST_ISONIM_ROOT", "")
    if fixture_isonim:
        source = Path(fixture_isonim).expanduser().absolute()
        candidates["isonim"] = source.parent if source.name == "src" else source

    env_sources = {
        "codetracer-trace-format-nim": ("CODETRACER_TRACE_FORMAT_NIM_SRC",),
        "io-mon": ("IO_MON_SRC",),
        "runquota": ("RUNQUOTA_SRC",),
        "nim-cli-spec": ("CLI_SPEC_SRC",),
        "nim-entrypoints": ("ENTRYPOINTS_SRC",),
        "nim-exec-protocols": ("EXEC_PROTOCOLS_SRC",),
        "nim-confutils": ("CONFUTILS_SRC",),
        "nim-shm-gset": ("SHM_GSET_SRC",),
        "nim-stackable-hooks": (
            "NIM_STACKABLE_HOOKS_SRC",
            "STACKABLE_HOOKS_SRC",
        ),
        "reprobuild-test-adapters": ("REPRO_TEST_ADAPTERS_SRC",),
        "test-certificates-tools": ("TEST_CERTIFICATES_TOOLS_SRC",),
        "reprobuild-ct-test-runner": ("REPRO_CT_TEST_RUNNER_SRC",),
    }
    for name, env_names in env_sources.items():
        value = next(
            (environment.get(env_name, "") for env_name in env_names
             if environment.get(env_name, "")),
            "",
        )
        if value and name not in candidates:
            candidates[name] = Path(value).expanduser().absolute()

    result: dict[str, dict[str, Any]] = {}
    for name, candidate in candidates.items():
        metadata = checkout_metadata(candidate)
        if metadata is not None:
            result[name] = metadata
    return result


# The environment variables the inventory records, each with the KIND of
# value it may record for it. Every document this script writes is written to
# be read by someone else: the inventory is committed, and the build-local
# detail and reports are what a measurement is shared with. So a value is
# copied only when its kind makes it a plain fact about the run that cannot
# carry a credential, and only when the value has that kind's shape:
#
# ``count``         a decimal count: parallelism, test threads, build cores.
# ``flag``          a switch such as ``1`` or ``true``.
# ``path``          an absolute path of a temporary directory or of a sibling
#                   source checkout: a location, not a credential. The
#                   checkouts are also recorded, by revision, under
#                   ``sourceCheckouts``.
# ``nix-settings``  Nix settings inline, in ``nix.conf`` syntax. They are
#                   how a forge credential reaches Nix (``access-tokens``),
#                   so only the setting NAMES are recorded, never a value.
#
# A value without its kind's shape is recorded as set, with the value left
# out, so an unexpected value never reaches a report verbatim. A variable
# added here has to name its kind, and no kind copies a value unchecked.
TRACKED_ENVIRONMENT: dict[str, str] = {
    "TMPDIR": "path",
    "TMP": "path",
    "TEMP": "path",
    "REPROBUILD_MAX_PARALLELISM": "count",
    "REPROBUILD_TEST_THREADS": "count",
    "REPROBUILD_TEST_WARM_REUSE": "flag",
    "REPROBUILD_BENCH_LIVE": "flag",
    "NIX_BUILD_CORES": "count",
    "NIX_CONFIG": "nix-settings",
    "CODETRACER_ROOT": "path",
    "CODETRACER_SRC": "path",
    "CODETRACER_TEST_ISONIM_ROOT": "path",
    "CODETRACER_TRACE_FORMAT_NIM_SRC": "path",
    "CODETRACER_RESULTS_SRC": "path",
    "IO_MON_SRC": "path",
    "RUNQUOTA_SRC": "path",
    "CLI_SPEC_SRC": "path",
    "ENTRYPOINTS_SRC": "path",
    "EXEC_PROTOCOLS_SRC": "path",
    "CONFUTILS_SRC": "path",
    "SHM_GSET_SRC": "path",
    "NIM_STACKABLE_HOOKS_SRC": "path",
    "STACKABLE_HOOKS_SRC": "path",
    "REPRO_TEST_ADAPTERS_SRC": "path",
    "TEST_CERTIFICATES_TOOLS_SRC": "path",
    "REPRO_CT_TEST_RUNNER_SRC": "path",
}

# The shape a value of each copying kind must have to be recorded. A path is
# absolute (``/``, ``\``, ``~/`` or a drive letter first) and holds no
# control character and no ``=``, ``@`` or ``:`` past the drive letter: no
# ``scheme://``, no ``user:secret@``, no ``name = value``. An empty value is
# recorded as it is, whatever the kind.
ENVIRONMENT_VALUE_SHAPES: dict[str, re.Pattern[str]] = {
    "count": re.compile(r"[0-9]{1,6}"),
    "flag": re.compile(r"0|1|true|false|yes|no|on|off", re.IGNORECASE),
    "path": re.compile(r"(?:[A-Za-z]:|~)?[/\\][^\x00-\x1f\x7f-\x9f  =@:]*"),
}

# A Nix setting name: lowercase words joined by hyphens (``access-tokens``,
# ``extra-substituters``, ``http2``). Text of any other shape in the name
# position of a line is not recorded.
NIX_SETTING_NAME_RE = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*")
# The two directives that read another file instead of setting a value.
NIX_CONFIG_DIRECTIVES = ("include", "!include")
# Nix ends a line only at ``\n`` and splits it only at these.
NIX_CONFIG_TOKEN_SEPARATORS_RE = re.compile(r"[ \t\r]+")


def is_recordable_nix_setting_name(text: str) -> bool:
    """Whether ``text`` may stand in a ``settingNames`` record."""
    return text in NIX_CONFIG_DIRECTIVES or bool(NIX_SETTING_NAME_RE.fullmatch(text))


def nix_setting_names(text: str) -> list[str]:
    """The setting names in ``nix.conf``-syntax ``text``, never their values.

    The line grammar is the one Nix applies to ``NIX_CONFIG``: a line ends at
    ``\\n`` only, ``#`` starts a comment, tokens are separated by spaces, tabs
    and carriage returns, a setting is ``name = value``, and ``include`` /
    ``!include`` read another file. The directive is recorded, not the file
    it names. Splitting anywhere Nix does not would turn part of a value into
    a "name" (``access-tokens = x\\r<token> = y`` is ONE setting to Nix).
    """
    names: set[str] = set()
    for line in text.split("\n"):
        tokens = [
            token
            for token in NIX_CONFIG_TOKEN_SEPARATORS_RE.split(line.split("#", 1)[0])
            if token
        ]
        if not tokens:
            continue
        if tokens[0] in NIX_CONFIG_DIRECTIVES:
            names.add(tokens[0])
        elif (
            len(tokens) >= 2
            and tokens[1] == "="
            and NIX_SETTING_NAME_RE.fullmatch(tokens[0])
        ):
            names.add(tokens[0])
    return sorted(names)


def recorded_environment(environ: Mapping[str, Any]) -> dict[str, Any]:
    """What the inventory records of each ``TRACKED_ENVIRONMENT`` variable.

    A value of its kind's shape is recorded as is; ``NIX_CONFIG`` becomes
    ``{"set": true, "settingNames": [...]}``; any other value becomes
    ``{"set": true, "valueWithheld": "not a <kind>"}``.

    ``environ`` is a process environment, or the ``environment`` record of a
    run read back from an earlier inventory (``load_previous_timing``). A
    record this function wrote passes through unchanged, and anything else
    found there is reduced by the same rules, so a run carried forward
    never brings a value back.
    """
    record: dict[str, Any] = {}
    for name, kind in TRACKED_ENVIRONMENT.items():
        if name not in environ:
            continue
        value = environ[name]
        if kind == "nix-settings":
            if isinstance(value, str):
                names = nix_setting_names(value)
            else:
                earlier = value.get("settingNames") if isinstance(value, dict) else None
                names = sorted(
                    {
                        item
                        for item in (earlier if isinstance(earlier, list) else [])
                        if isinstance(item, str) and is_recordable_nix_setting_name(item)
                    }
                )
            record[name] = {"set": True, "settingNames": names}
            continue
        shape = ENVIRONMENT_VALUE_SHAPES.get(kind)
        if isinstance(value, str) and (
            value == "" or (shape is not None and shape.fullmatch(value))
        ):
            record[name] = value
        else:
            record[name] = {"set": True, "valueWithheld": f"not a {kind}"}
    return record


def describe_recorded_environment_value(value: Any) -> str:
    """One line for a ``recorded_environment`` value in a markdown table."""
    if not isinstance(value, dict):
        return str(value)
    if "settingNames" in value:
        names = ", ".join(value.get("settingNames") or []) or "none"
        return f"set; value not recorded; settings: {names}"
    return f"set; value not recorded ({value.get('valueWithheld', 'withheld')})"


def runtime_metadata(
    environ: Mapping[str, str] | None = None,
) -> dict[str, Any]:
    environment = os.environ if environ is None else environ
    tools: dict[str, str] = {"python": f"Python {platform.python_version()}"}
    for name, command in {
        "git": ["git", "--version"],
        "nim": ["nim", "--version"],
        "nix": ["nix", "--version"],
    }.items():
        try:
            output = subprocess.check_output(
                command,
                # The version is the first line on stdout. Diagnostics go to
                # stderr and may quote the configuration the tool started
                # with: Nix warns about a mangled NIX_CONFIG by repeating
                # part of it, credential included.
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=10,
            )
            lines = output.splitlines()
            tools[name] = lines[0].strip() if lines else "unavailable"
        except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
            tools[name] = "unavailable"
    # ``argv``, ``cwd`` and ``pythonExecutable`` are deliberately absent.
    # They are absolute host paths (a scratch job directory, a nix store
    # interpreter path) that differ per developer and per invocation while
    # carrying no information about the suite. Recording them rewrote the
    # tracked artifact on every regeneration, which is the same defect
    # spec §16.4 forbids for an embedded build timestamp: it defeats
    # byte-level comparison of the artifact.
    return {
        "pythonVersion": platform.python_version(),
        "host": {
            "platform": platform.platform(),
            "machine": platform.machine(),
            "logicalCpuCount": os.cpu_count(),
        },
        "tools": tools,
        "environment": recorded_environment(environment),
        "sourceCheckouts": external_source_checkouts(environment),
    }


def parse_string_seq(src: str) -> list[str]:
    return re.findall(r'"((?:\\"|[^"])*)"', src)


def nim_unescape(text: str) -> str:
    """Undo the escapes ``strutils.escape`` writes for the generator's
    ``group`` / ``singleReason`` literals (ASCII text only)."""
    out: list[str] = []
    i = 0
    while i < len(text):
        ch = text[i]
        if ch == "\\" and i + 1 < len(text):
            nxt = text[i + 1]
            if nxt == "x" and i + 3 < len(text):
                out.append(chr(int(text[i + 2 : i + 4], 16)))
                i += 4
                continue
            out.append({"n": "\n", "t": "\t", "r": "\r"}.get(nxt, nxt))
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def hosting_binary(root: Path, spec: TestSpec) -> str:
    """The repo-relative binary that carries ``spec``'s cases.

    Test-Binary-Grouping M2: a grouped source is compiled into
    ``build/test-bin/<group>``, not into its own ``spec.binary``. When that
    group failed to compile, ``scripts/test_group_fallback.py`` builds the
    source's own binary instead, so the group binary is preferred when it
    exists, the source's own when only that exists, and the group's path is
    reported as the missing one when neither does.
    """
    if not spec.group or not spec.binary:
        return spec.binary
    group_binary = (PurePosixPath(spec.binary).parent / spec.group).as_posix()
    if (root / group_binary).exists() or not (root / spec.binary).exists():
        return group_binary
    return spec.binary


# Where the recipe writes each group's generated module
# (``ct_test_nim_unittest/grouping.GroupModuleDir``).
GROUP_MODULE_DIR = "build/test-groups"

_GROUP_IMPORT_RE = re.compile(r'^import\s+"([^"]+)"\s*$', re.M)


def group_module_members(root: Path, group: str) -> set[str] | None:
    """The repo-relative sources the generated module of ``group`` imports.

    That module is the group binary's only compile input, so the sources it
    imports are exactly the members the binary carries. ``None`` when the
    module is absent: nothing can then be said about membership.
    """
    module = root / GROUP_MODULE_DIR / f"{group}.nim"
    try:
        text = module.read_text(encoding="utf-8")
    except OSError:
        return None
    members: set[str] = set()
    for target in _GROUP_IMPORT_RE.findall(text):
        path = PurePosixPath(GROUP_MODULE_DIR, target + ".nim")
        parts: list[str] = []
        for part in path.parts:
            if part == "..":
                if parts:
                    parts.pop()
            elif part != ".":
                parts.append(part)
        members.add("/".join(parts))
    return members


def built_binary_for(root: Path, spec: TestSpec) -> str | None:
    """The built binary that carries ``spec``'s cases, or ``None``.

    A single source is built when its own binary exists. A grouped source
    is built only when its GROUP binary exists AND the group's generated
    module imports it: the group binary is what the suite builds for it, so
    a missing group binary is a build defect even when a single-file binary
    of the same source happens to be on disk.
    """
    if not spec.binary:
        return None
    if not spec.group:
        return spec.binary if (root / spec.binary).is_file() else None
    group_binary = (PurePosixPath(spec.binary).parent / spec.group).as_posix()
    if not (root / group_binary).is_file():
        return None
    members = group_module_members(root, spec.group)
    if members is None or spec.source not in members:
        return None
    return group_binary


# Quarantine reason for a grouped source that contributes no case to the
# catalog of the group binary carrying it.
NO_MEMBER_CASES_STATUS = "no-member-cases"


def member_catalog(outcome: dict[str, Any], source: str) -> dict[str, Any]:
    """A group binary's catalog narrowed to one member's cases: the rows whose
    ``file`` is the member's file name (the ``--list-json`` ``file`` field is
    the declaring module's file name).

    The result may be an ``ok`` catalog of zero cases; that is the probe's
    fact and is what the disk cache stores. ``classify_member_outcomes``
    turns it into the inventory's verdict.
    """
    if outcome.get("status") != "ok":
        return outcome
    name = PurePosixPath(source).name
    cases = [
        case
        for case in outcome.get("cases") or []
        if PurePosixPath(str(case.get("file") or "").replace("\\", "/")).name == name
    ]
    return {**outcome, "cases": cases}


def classify_member_outcomes(
    root: Path, specs: list[TestSpec], results: dict[str, dict[str, Any]]
) -> dict[str, dict[str, Any]]:
    """Report a grouped source that declares no case as ``no-member-cases``.

    On its own such a source builds a binary that registers nothing, which
    the probe quarantines as ``no-protocol-support``. Inside a group the
    binary enumerates its other members, so the member's narrowed catalog is
    an ``ok`` of zero rows; counting that as ``catalog`` with 0 cases would
    silently move the source out of the pinned quarantine. Applied after the
    cache is written, so the cache keeps holding only ``ok`` probe results.
    """
    classified = dict(results)
    for spec in specs:
        outcome = results.get(spec.source)
        if (
            outcome is None
            or outcome.get("status") != "ok"
            or outcome.get("cases")
            or hosting_binary(root, spec) == spec.binary
        ):
            continue
        classified[spec.source] = {
            "status": NO_MEMBER_CASES_STATUS,
            "detail": (
                f"{hosting_binary(root, spec)} enumerates, and none of its "
                f"cases is declared by {PurePosixPath(spec.source).name} on "
                "this host"
            ),
        }
    return classified


def parse_repro_tests(root: Path) -> tuple[list[TestSpec], list[TestSpec]]:
    text = (root / "repro_tests.nim").read_text(encoding="utf-8")
    spec_re = re.compile(
        r"TestSpec\(\s*"
        r'source:\s*"([^"]+)",\s*'
        r'binary:\s*"([^"]+)",\s*'
        r"defines:\s*@\[(.*?)\],\s*"
        r"requiresReproBinary:\s*(true|false),\s*"
        # Optional so a table (or a test fixture) written before the field
        # existed still parses. Non-capturing: the inventory does not record
        # it, and the group numbers below stay as they were.
        r"(?:requiresMonitorShim:\s*(?:true|false),\s*)?"
        r"extraPassC:\s*@\[(.*?)\],\s*"
        r"extraPassL:\s*@\[(.*?)\],\s*"
        r"targetOs:\s*(\w+),\s*"
        r"selfInterposes:\s*(true|false)"
        # Test-Binary-Grouping M2. Optional so that a table (or a test
        # fixture) written before the two fields existed still parses, as
        # all-single.
        r'(?:,\s*group:\s*"((?:\\.|[^"\\])*)"'
        r'(?:,\s*singleReason:\s*"((?:\\.|[^"\\])*)")?)?\s*\)',
        re.S,
    )
    nim_specs = [
        TestSpec(
            source=m.group(1),
            binary=m.group(2),
            defines=parse_string_seq(m.group(3)),
            requires_repro_binary=m.group(4) == "true",
            target_os=m.group(7),
            group=nim_unescape(m.group(9) or ""),
            single_reason=nim_unescape(m.group(10) or ""),
        )
        for m in spec_re.finditer(text)
    ]

    # A silent under-parse is the dangerous failure here, not a crash. The
    # regex pins every field of the TestSpec literal, so ADDING a field to the
    # generated table stops it matching — and the caller then writes a baseline
    # containing whatever few entries still matched, which reads as "coverage
    # lost" for every test that did not. That is how a field addition once
    # emptied the checked-in baseline from 1357 rows to 18.
    #
    # `TestSpec(` occurrences are counted independently of the field-level
    # regex, so the two disagree exactly when the literal's shape has drifted
    # from this parser. Fail with the specific numbers rather than proceeding.
    declared = text.count("TestSpec(")
    # EXACT, because a tolerance of one is a blind spot exactly one entry wide
    # and something walked through it. This read `< declared - 1`, justified as
    # "the type definition itself contains one `TestSpec(`-free declaration" --
    # but a declaration containing no `TestSpec(` is not counted by
    # `text.count("TestSpec(")` in the first place, so the slack was subtracting
    # for something it never added.
    #
    # What it cost: a hand-written entry that omitted the trailing
    # `selfInterposes` field did not match the regex, and because `re.S` makes
    # the lazy `.*?` cross newlines, the match that started at that entry ran on
    # and swallowed the NEXT one whole. One entry in, one entry lost -- the
    # shortfall was exactly 1, the guard stayed silent, and the vanished test
    # then surfaced downstream as "COVERAGE LOST" against a baseline that was
    # right all along.
    if declared and len(nim_specs) != declared:
        raise SystemExit(
            f"parse_repro_tests: matched {len(nim_specs)} TestSpec literals but "
            f"repro_tests.nim contains {declared}. The literal's field list has "
            f"changed and this parser's regex no longer matches it. Update the "
            f"regex in parse_repro_tests to match the generated shape — do NOT "
            f"regenerate the baseline from a partial parse, which silently "
            f"discards coverage for every test that failed to match."
        )

    py_specs: list[TestSpec] = []
    py_match = re.search(r"const\s+pythonTestPaths\*:\s*seq\[string\]\s*=\s*@\[(.*?)\]", text, re.S)
    if py_match:
        for source in parse_string_seq(py_match.group(1)):
            py_specs.append(
                TestSpec(
                    source=source,
                    binary="",
                    defines=[],
                    requires_repro_binary=False,
                    target_os="soAny",
                    language="python",
                )
            )
    refuse_repeated_test_rows(nim_specs, py_specs)
    return nim_specs, py_specs


REPRO_TESTS_REGENERATE_COMMAND = "nim r scripts/generate_test_edges.nim"


def refuse_repeated_test_rows(nim_specs: list[TestSpec],
                              py_specs: list[TestSpec]) -> None:
    """Refuse a `repro_tests.nim` that lists a test source, or a binary, twice.

    `repro.nim` registers one compile edge per `TestSpec` row, and that edge's
    id is a hash of its command line (`defaultToolActionId`). Two rows with the
    same source, binary and defines therefore make two edges with ONE id, and
    every `repro` command that loads the recipe then stops with nothing more
    than `duplicate graph node id: project:action:nim-c-<hash>`, which names
    neither the row nor the file. That is how v0.2.34's release build failed:
    a commit added the `t_launcher_rematerialize_replaces_atomically` row
    twice, the generator would never have written it that way, and nothing
    between the commit and the release read the table for repeats.

    Two rows with the same binary and different sources are the same defect
    one step later: two edges that declare one output.

    The table is generated (`scripts/generate_test_edges.nim` emits one row per
    discovered source), so a repeat is a hand edit or a text merge, never a
    regeneration. This is the rule `inventory_source_projection` and
    `parse_static_case_counts` already apply to the artifacts derived from this
    table, applied to the table itself; every gate reads it through
    `parse_repro_tests`, so `just lint` refuses the commit that introduces one.
    """
    problems: list[str] = []

    def repeats(values: list[str]) -> list[str]:
        seen: set[str] = set()
        repeated: list[str] = []
        for value in values:
            if value in seen and value not in repeated:
                repeated.append(value)
            seen.add(value)
        return repeated

    for source in repeats([spec.source for spec in nim_specs]):
        problems.append(f"test source {source!r} has more than one TestSpec row")
    for binary in repeats([spec.binary for spec in nim_specs]):
        sources = sorted({spec.source for spec in nim_specs
                          if spec.binary == binary})
        if len(sources) < 2:
            continue  # one source repeated: already reported above
        problems.append(f"binary {binary!r} is written by more than one row "
                        f"(sources: {', '.join(sources)})")
    for source in repeats([spec.source for spec in py_specs]):
        problems.append(f"Python test {source!r} is listed more than once in "
                        "pythonTestPaths")
    if problems:
        raise SystemExit(
            "parse_repro_tests: repro_tests.nim repeats a row:\n  " +
            "\n  ".join(problems) +
            "\nEach row becomes a build edge whose id is derived from its "
            "command line, so a repeated row is a duplicate graph node and "
            "every repro command that loads repro.nim fails; two rows that "
            "write one binary are two edges declaring one output. The table is "
            "generated; a repeat comes from a hand edit or a text merge. "
            f"Regenerate it: {REPRO_TESTS_REGENERATE_COMMAND}"
        )


# ---------------------------------------------------------------------------
# The undeclared-source gate.
#
# WHY IT IS SEPARATE FROM THE OTHER TWO. `--check-static-case-counts` and
# `--check-inventory` both answer "has the suite description gone stale?", and
# both derive the set they compare from `repro_tests.nim`. That file is
# generated by `scripts/generate_test_edges.nim` from a filesystem walk, so
# everything the walk does not pick up is outside BOTH gates by construction --
# not reported as missing, not reported at all. A test file that exists but was
# never enrolled is therefore never built, never run, and never missed, and the
# gates stay green the entire time.
#
# That is not hypothetical. `apps/repro-harvest-apt/tests/t_c2_signature.nim`
# (6 cases) and `recipes/sandbox-tools/test_sandbox_tools.nim` (12 cases) sat
# in the tree in exactly that state; both pass when run by hand.
#
# WHY IT WAS DELIBERATELY WIDER THAN THE GENERATOR, AND WHAT CHANGED. The
# obvious implementation -- reimplement the generator's accept predicates here
# and compare -- could not work, and the sandbox-tools orphan is the proof: it
# was excluded by the generator's SHAPE rule (`recipes/packages/source/<pkg>/`
# only), so a faithful copy of that rule would have excluded it here too and
# the gate would have agreed, confidently, with the blind spot it exists to
# find. A gate that reproduces a NARROWER rule it is auditing can only ever
# report that the rule was applied.
#
# So the rule below is the broad one: a test-shaped file in a test directory is
# a test. What has changed is that `scripts/generate_test_edges.nim` no longer
# holds a narrower one. Its five per-root shape predicates are gone, replaced
# by this same rule (`isTestShapedSource` / `walkAcceptsSource` there), because
# the alternative was a gate reporting an orphan that regenerating cannot
# enrol -- a gate demanding a fix the contributor cannot perform, which is the
# one failure mode the rest of this machinery exists to avoid. The two rules
# agreed on the tree as it stood and on nothing else: `tests/unit/test_foo.nim`
# and `libs/<name>/<sub>/tests/t_foo.nim` were both accepted here and refused
# there, and nothing stopped one being added.
#
# That does NOT make this gate a copy in the sense the paragraph above warns
# about. The warning is about inheriting a narrower rule's blind spot, and
# there is no narrower rule left to inherit. What this gate still measures
# independently is everything that is not shape: whether `repro_tests.nim` was
# regenerated at all, whether a candidate was dropped further down the
# generator (`discoverTests` drops a binary-stem collision with only a stderr
# line), and whether bundle membership is bookkept correctly.
#
# And the agreement between the two IMPLEMENTATIONS -- one Nim, one Python --
# is measured rather than assumed: see `--check-shape-parity` below.
#
# There is no allowlist. Every candidate the rule produces is accounted for,
# and the gate prints the live figure on every run, which is the authoritative
# one; a number written here would be a baseline for a set that moves whenever
# anyone adds a test.
#
# WHAT IT DOES NOT COVER. Python tests (`pythonTestPaths`) are out of scope
# here; `run_tests.sh` finds those with its own `find tests -name 'test_*.py'`
# and so does not have this defect. Shell test scripts under `tests/` ARE
# covered: any shell test script not referenced across `repro_tests.nim`,
# `Justfile`, `.github/`, `scripts/`, or `tests/` must be recorded in
# `scripts/uninvoked-shell-tests-baseline.txt` as accepted debt.

DECLARED_SOURCE_ROOTS = ("tests", "libs", "tools", "recipes", "apps")

DECLARED_SOURCE_SKIP_PREFIXES = (
    # Spec exhibits and staged trees. Their per-fixture `tests/t_*.nim` files
    # mimic real test binaries and cannot compile against the live engine --
    # `DeclaredSourceSkipPrefixes` in the generator skips them for the same
    # reason, and
    # this is the one place the two rules must agree, because the alternative
    # is ~741 permanent false positives.
    "tests/fixtures/",
)

DECLARED_SOURCES_REGENERATE_COMMAND = "nim r scripts/generate_test_edges.nim"
UNINVOKED_SHELL_TESTS_BASELINE_PATH = Path(
    "scripts/uninvoked-shell-tests-baseline.txt"
)



def _is_test_shaped_source(rel: str) -> bool:
    """Does `rel` look like a reprobuild Nim test source?

    Broad on purpose -- see the block comment above. A `.nim` file whose stem
    starts with `t_` or `test_`, living either inside a directory named
    `tests` or anywhere under `recipes/` (where the recipes' own convention
    puts `test_<pkg>_source.nim` beside the recipe, with no `tests/` dir).

    The `tests`-directory requirement is what keeps ordinary library modules
    that happen to start with `test_` out of it --
    `libs/ct_test_interface/src/ct_test_interface/test_execution_extension.nim`
    is a module, not a test, and lives under `src/`.
    """
    if not rel.endswith(".nim"):
        return False
    stem = rel.rsplit("/", 1)[-1][: -len(".nim")]
    if not (stem.startswith("t_") or stem.startswith("test_")):
        return False
    segments = rel.split("/")
    if segments[0] == "recipes":
        return len(segments) >= 3
    return "tests" in segments[:-1]


def walk_test_shaped_sources(root: Path) -> list[str]:
    """Every test-shaped Nim source in the tree, repo-relative, sorted."""
    found: list[str] = []
    for top in DECLARED_SOURCE_ROOTS:
        base = root / top
        if not base.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            rel_dir = Path(dirpath).relative_to(root).as_posix()
            if any(
                rel_dir == prefix.rstrip("/") or rel_dir.startswith(prefix)
                for prefix in DECLARED_SOURCE_SKIP_PREFIXES
            ):
                dirnames[:] = []
                continue
            dirnames[:] = [d for d in dirnames if d not in (".git", "nimcache")]
            for name in filenames:
                rel = name if rel_dir == "." else rel_dir + "/" + name
                if _is_test_shaped_source(rel):
                    found.append(rel)
    return sorted(found)


def bundled_test_sources(root: Path, nim_specs: list[TestSpec]) -> list[str]:
    """Sources folded into a shared pure-unit bundle binary.

    A bundle member is DECLARED -- its cases are carried by the bundle's own
    TestSpec, and emitting it as its own spec as well is the double-count the
    generator's `bundledMembers()` guard exists to prevent -- so it must not
    be reported as an orphan.

    Recognition is delegated to `bundle_member_paths`, which this file already
    uses for exactly this question when it counts cases. A second copy of the
    rule here could disagree with the one that does the counting, and then one
    of the two would be wrong about which tests exist.
    """
    members: set[str] = set()
    for spec in nim_specs:
        for member in bundle_member_paths(
            root, spec.source, read_text(root / spec.source)
        ):
            members.add(member)
    return sorted(members)
 
 
def load_uninvoked_shell_tests_baseline(path: Path) -> set[str]:
    """Read uninvoked shell tests baseline, ignoring comments and blank lines."""
    if not path.is_file():
        return set()
    entries: set[str] = set()
    for line in read_text(path).splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        entries.add(stripped)
    return entries


def walk_shell_test_scripts(root: Path) -> list[str]:
    """Every shell test script under tests/ (*.sh), repo-relative, sorted."""
    base = root / "tests"
    if not base.is_dir():
        return []
    found: list[str] = []
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = [
            d for d in dirnames if d not in (".git", "nimcache", "build")
        ]
        rel_dir = Path(dirpath).relative_to(root).as_posix()
        for name in filenames:
            if name.endswith(".sh"):
                found.append(name if rel_dir == "." else rel_dir + "/" + name)
    return sorted(found)


def find_unreferenced_shell_scripts(
    root: Path, shell_scripts: list[str], baseline_path: Path | None = None
) -> tuple[list[str], list[str]]:
    """Detect unreferenced shell test scripts across repro_tests.nim, Justfile, .github/, scripts/, tests/.

    A script is unreferenced if its basename is not present in any other file
    across those locations, excluding directories like .git, nimcache, build,
    and excluding the baseline file and the script itself.
    """
    if not shell_scripts:
        return [], []

    target_files: list[Path] = []
    for single in ("repro_tests.nim", "Justfile"):
        f = root / single
        if f.is_file():
            target_files.append(f)

    for dname in (".github", "scripts", "tests"):
        dp = root / dname
        if dp.is_dir():
            for dirpath, dirnames, filenames in os.walk(dp):
                dirnames[:] = [
                    d for d in dirnames if d not in (".git", "nimcache", "build")
                ]
                for name in filenames:
                    target_files.append(Path(dirpath) / name)

    resolved_baseline = (
        baseline_path.resolve()
        if baseline_path and baseline_path.is_file()
        else None
    )

    target_contents: list[tuple[Path, str]] = []
    for tf in target_files:
        try:
            resolved_tf = tf.resolve()
        except OSError:
            continue
        if resolved_baseline and resolved_tf == resolved_baseline:
            continue
        try:
            content = tf.read_text(encoding="utf-8", errors="replace")
            target_contents.append((resolved_tf, content))
        except OSError:
            pass

    unreferenced: list[str] = []
    referenced: list[str] = []

    for rel_path in shell_scripts:
        candidate_path = (root / rel_path).resolve()
        candidate_name = Path(rel_path).name
        is_ref = False
        for tf_path, content in target_contents:
            if tf_path == candidate_path:
                continue
            if candidate_name in content:
                is_ref = True
                break
        if is_ref:
            referenced.append(rel_path)
        else:
            unreferenced.append(rel_path)

    return sorted(unreferenced), sorted(referenced)


# ---------------------------------------------------------------------------
# The shape-parity gate.
#
# WHAT IT MEASURES. `_is_test_shaped_source` above and `isTestShapedSource` in
# `scripts/generate_test_edges.nim` are one rule with two implementations in
# two languages. Nothing about writing the same words twice makes them stay the
# same words, and the consequence of a drift is not symmetric:
#
#   * generator narrower than gate -> this gate reports an orphan and tells the
#     contributor to regenerate, and regenerating does not enrol it. The
#     contributor cannot clear the gate.
#   * generator wider than gate -> a file is built and run that the gate never
#     considers, which is only harmless until it is not.
#
# HOW. The generator classifies a synthetic corpus of path SHAPES and checks
# the verdicts in. This gate rebuilds the same corpus from the same lists and
# classifies it with its own rule. Any row the two answer differently is named.
#
# WHY A SYNTHETIC CORPUS AND NOT THE TREE. The tree is what the two already
# agree on -- they agreed before this check existed. A divergence appears when
# someone adds a file of a shape neither rule has seen, and the corpus contains
# those shapes today so the disagreement is caught when the RULE is edited
# rather than when the first file lands on it.
#
# WHY AN ARTIFACT AND NOT A SUBPROCESS. Shelling out to `nim r` would put a
# multi-minute Nim compile inside a pre-push hook, and a gate that costs a
# compile is a gate people learn to bypass.
#
# NON-VACUITY. Three ways this could report green while proving nothing, each
# refused explicitly below: the artifact could be absent (fatal, not skipped);
# the two corpora could have drifted apart, so that the rows compared are not
# the rows either side thinks it is classifying (fatal, and reported as "this
# run proves nothing" rather than as agreement); and either side could have
# answered one way for every single row, which compares nothing (fatal).

SHAPE_PARITY_PATH = Path("scripts/reprobuild-test-shape-parity.tsv")

SHAPE_PARITY_REGENERATE_COMMAND = "nim r scripts/generate_test_edges.nim"

# These four lists MUST equal `CorpusRoots` / `CorpusMiddles` / `CorpusStems` /
# `CorpusExts` in scripts/generate_test_edges.nim, and the product below MUST
# be built in the same nesting order. They are not required to stay in sync by
# discipline: if they drift, the two corpora differ and the check fails loudly
# naming both files, which is the whole design -- a smaller corpus can never
# quietly become a smaller comparison.
SHAPE_CORPUS_ROOTS = ("tests", "libs", "tools", "recipes", "apps", "docs")
SHAPE_CORPUS_MIDDLES = (
    "",
    "pkg",
    "pkg/tests",
    "pkg/src",
    "pkg/src/tests",
    "tests",
    "fixtures",
    "fixtures/x/tests",
    "pkg/a/b/tests",
)
SHAPE_CORPUS_STEMS = ("t_x", "test_x", "x_test", "bundle_x", "helper")
SHAPE_CORPUS_EXTS = (".nim", ".txt")


def shape_parity_corpus() -> list[str]:
    """Every path shape the parity artifact records, in a fixed order."""
    paths: list[str] = []
    for root in SHAPE_CORPUS_ROOTS:
        for middle in SHAPE_CORPUS_MIDDLES:
            for stem in SHAPE_CORPUS_STEMS:
                for ext in SHAPE_CORPUS_EXTS:
                    directory = root if not middle else root + "/" + middle
                    paths.append(directory + "/" + stem + ext)
    return paths


def gate_accepts_source(rel: str) -> bool:
    """Would `walk_test_shaped_sources` pick `rel` up?

    Root membership and the skip prefixes -- which the walk applies by pruning
    directories -- and then the shape rule. This is the exact counterpart of
    `walkAcceptsSource` in the generator, and it is what the parity artifact
    records, because it is the whole of what "the gate considers this a test"
    means.

    Comparisons here are case-SENSITIVE on both sides, deliberately and to the
    same effect: no path is resolved against the filesystem, so a root spelled
    `Tests` is a different root on Windows and on Linux alike. The walk's own
    case sensitivity is a separate question, and the "the walk is broken, so
    this run proves nothing" guard in `declared_source_drift` is what covers
    it.
    """
    segments = rel.split("/")
    if len(segments) < 2:
        return False
    if segments[0] not in DECLARED_SOURCE_ROOTS:
        return False
    for prefix in DECLARED_SOURCE_SKIP_PREFIXES:
        if rel.startswith(prefix):
            return False
    return _is_test_shaped_source(rel)


def parse_shape_parity(text: str) -> dict[str, str]:
    """Read `path<TAB>verdict` rows, ignoring comments and blank lines."""
    rows: dict[str, str] = {}
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = stripped.split("\t")
        if len(parts) != 2:
            continue
        rows[parts[0]] = parts[1]
    return rows


def shape_parity_drift(root: Path) -> dict[str, Any]:
    """Compare the generator's recorded verdicts against this file's rule."""
    path = root / SHAPE_PARITY_PATH
    if not path.is_file():
        return {"clean": False, "missing": True}

    recorded = parse_shape_parity(read_text(path))
    expected = shape_parity_corpus()
    expected_set = set(expected)
    recorded_set = set(recorded)

    # The corpora must be the same set, or the rows being compared are not the
    # rows either side believes it is classifying.
    corpus_only_here = sorted(expected_set - recorded_set)
    corpus_only_there = sorted(recorded_set - expected_set)

    disagreements: list[tuple[str, str, str]] = []
    gate_accepts = 0
    generator_accepts = 0
    if not corpus_only_here and not corpus_only_there:
        for rel in expected:
            mine = "ACCEPT" if gate_accepts_source(rel) else "REJECT"
            theirs = recorded[rel]
            if mine == "ACCEPT":
                gate_accepts += 1
            if theirs == "ACCEPT":
                generator_accepts += 1
            if mine != theirs:
                disagreements.append((rel, theirs, mine))

    # A corpus that either side answers uniformly compares nothing. This is a
    # failure, not a pass: it is exactly how a check reports a confident green
    # off a comparison it never made.
    total = len(expected)
    degenerate = (
        total == 0
        or gate_accepts in (0, total)
        or generator_accepts in (0, total)
    )

    return {
        "clean": (
            not corpus_only_here
            and not corpus_only_there
            and not disagreements
            and not degenerate
        ),
        "missing": False,
        "rows": total,
        "gateAccepts": gate_accepts,
        "generatorAccepts": generator_accepts,
        "degenerate": degenerate,
        "corpusOnlyHere": corpus_only_here,
        "corpusOnlyThere": corpus_only_there,
        "disagreements": disagreements,
    }


def format_shape_parity_drift(drift: dict[str, Any]) -> str:
    lines: list[str] = []
    if drift.get("missing"):
        lines.append(
            f"FAIL: {SHAPE_PARITY_PATH} not found. It is a generated artifact "
            "and its absence is a failure rather than a skip -- a parity "
            "check that passes when it has nothing to compare against proves "
            "nothing. Generate it and commit it:"
        )
        lines.append(f"  {SHAPE_PARITY_REGENERATE_COMMAND}")
        return "\n".join(lines)

    if drift["corpusOnlyHere"] or drift["corpusOnlyThere"]:
        lines.append(
            "FAIL: the two sides no longer describe the same corpus, so this "
            "run proves nothing about whether the rules agree. The corpus "
            "lists in scripts/reprobuild_suite_inventory.py and in "
            "scripts/generate_test_edges.nim have drifted (or the artifact is "
            "stale -- regenerate it first):"
        )
        for rel in drift["corpusOnlyHere"][:20]:
            lines.append(f"  - only this gate builds: {rel}")
        for rel in drift["corpusOnlyThere"][:20]:
            lines.append(f"  - only the artifact carries: {rel}")
        lines.append(f"  {SHAPE_PARITY_REGENERATE_COMMAND}")

    if drift["degenerate"]:
        lines.append(
            "FAIL: the corpus is degenerate -- "
            f"{drift['rows']} row(s), gate ACCEPT={drift['gateAccepts']}, "
            f"generator ACCEPT={drift['generatorAccepts']}. A corpus that one "
            "side answers uniformly compares nothing, so this run proves "
            "nothing. Widen the corpus lists rather than accepting the green."
        )

    if drift["disagreements"]:
        lines.append(
            f"FAIL: {len(drift['disagreements'])} path shape(s) are "
            "classified differently by the edge generator and by this gate. "
            "One of the two is wrong, and while they disagree one of these is "
            "happening: the gate reports an orphan that regenerating cannot "
            "enrol, or a file is built and run that the gate never audits."
        )
        for rel, theirs, mine in drift["disagreements"][:40]:
            lines.append(
                f"  - {rel}: generate_test_edges.nim says {theirs}, "
                f"this gate says {mine}"
            )
        lines.append(
            "Fix the rule in scripts/generate_test_edges.nim "
            "(isTestShapedSource / walkAcceptsSource) or in this file "
            "(_is_test_shaped_source / gate_accepts_source) so both say the "
            "same thing, then regenerate:"
        )
        lines.append(f"  {SHAPE_PARITY_REGENERATE_COMMAND}")
    return "\n".join(lines)


def declared_source_drift(root: Path) -> dict[str, Any]:
    """Compare the tree's test-shaped sources against the declared entry set."""
    nim_specs, _ = parse_repro_tests(root)
    declared = {spec.source for spec in nim_specs}
    bundled = set(bundled_test_sources(root, nim_specs))
    covered = declared | bundled
    found = walk_test_shaped_sources(root)
    found_set = set(found)

    # NON-VACUITY, and the reason this gate cannot report a confident zero off
    # a walk that reached nothing. A walk that silently found no files -- a
    # renamed root, a case difference between this host and the CI runner, a
    # `dirnames[:] = []` prune that swallowed the tree -- would leave
    # `undeclared` empty and exit 0 with an answer it never actually computed.
    # So the walk is required to rediscover every source that is ALREADY
    # declared and that its own rule says it should see. If it cannot, the walk
    # is broken and that is a failure in its own right, reported as such rather
    # than as "no orphans found".
    expected = {rel for rel in covered if _is_test_shaped_source(rel)}
    unreachable = sorted(expected - found_set)

    undeclared_nim = [rel for rel in found if rel not in covered]

    shell_candidates = walk_shell_test_scripts(root)
    baseline_path = root / UNINVOKED_SHELL_TESTS_BASELINE_PATH
    shell_baseline_missing = bool(shell_candidates and not baseline_path.is_file())

    baseline_entries = (
        load_uninvoked_shell_tests_baseline(baseline_path)
        if baseline_path.is_file()
        else set()
    )
    shell_unreferenced, shell_referenced = find_unreferenced_shell_scripts(
        root, shell_candidates, baseline_path=baseline_path
    )
    shell_baseline = [s for s in shell_unreferenced if s in baseline_entries]
    shell_undeclared = [
        s for s in shell_unreferenced if s not in baseline_entries
    ]

    undeclared = sorted(undeclared_nim + shell_undeclared)

    return {
        "clean": (
            not undeclared
            and not unreachable
            and not shell_baseline_missing
        ),
        "candidateCount": len(found),
        "nimCandidateCount": len(found),
        "declaredCount": len(declared),
        "bundledCount": len(bundled),
        "undeclared": undeclared,
        "undeclared_nim": undeclared_nim,
        "undeclared_shell": shell_undeclared,
        "unreachable": unreachable,
        "shellCandidateCount": len(shell_candidates),
        "shellReferencedCount": len(shell_referenced),
        "shellBaselineCount": len(shell_baseline),
        "shellBaselineMissing": shell_baseline_missing,
    }


def format_declared_source_drift(drift: dict[str, Any]) -> str:
    lines: list[str] = []
    if drift["unreachable"]:
        lines.append(
            "FAIL: the source walk did not find "
            f"{len(drift['unreachable'])} source(s) that repro_tests.nim "
            "already declares. The walk is broken, so this run proves nothing "
            "about undeclared sources:"
        )
        for rel in drift["unreachable"]:
            lines.append(f"  - {rel}")

    if drift.get("shellBaselineMissing"):
        lines.append(
            f"FAIL: {UNINVOKED_SHELL_TESTS_BASELINE_PATH} not found. "
            "It records accepted debt for uninvoked shell test scripts. "
            "Its absence is a failure rather than a skip."
        )

    nim_undeclared = drift.get("undeclared_nim")
    if nim_undeclared is None:
        nim_undeclared = [
            r for r in drift.get("undeclared", []) if not r.endswith(".sh")
        ]
    if nim_undeclared:
        lines.append(
            f"FAIL: {len(nim_undeclared)} test source(s) exist in the "
            "tree but are in no build edge. Nothing compiles them and nothing "
            "runs them, and no other gate can see that, because every other "
            "gate derives its universe from repro_tests.nim:"
        )
        for rel in nim_undeclared:
            lines.append(f"  - {rel}")
        lines.append(
            "Enrol them by regenerating the edge table, or -- if one is "
            "genuinely not a test -- move it out of a tests/ directory or off "
            "the t_/test_ stem so it says so:"
        )
        lines.append(f"  {DECLARED_SOURCES_REGENERATE_COMMAND}")
        lines.append(
            "If the generator regenerates without picking a file up, its "
            "accept predicates in scripts/generate_test_edges.nim are what "
            "need widening -- that IS the defect, not a reason to add an "
            "exception here."
        )

    shell_undeclared = drift.get("undeclared_shell")
    if shell_undeclared is None:
        shell_undeclared = [
            r for r in drift.get("undeclared", []) if r.endswith(".sh")
        ]
    if shell_undeclared:
        lines.append(
            f"FAIL: {len(shell_undeclared)} shell test script(s) under tests/ "
            "are not referenced by any test runner, workflow, Justfile or "
            "script, and are not recorded in "
            f"{UNINVOKED_SHELL_TESTS_BASELINE_PATH}:"
        )
        for rel in shell_undeclared:
            lines.append(f"  - {rel}")
        lines.append(
            "Enrol them in a test runner, invoke them from Justfile or CI, "
            "delete them if obsolete, or record them in "
            f"{UNINVOKED_SHELL_TESTS_BASELINE_PATH} if accepted debt."
        )

    return "\n".join(lines)



def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


RECIPE_INCLUDE_RE = re.compile(r'^\s*include\s+"([^"]+)"\s*$')


def read_recipe_text(root: Path) -> str:
    """The root ``repro.nim`` as the engine's compiles read it.

    Each ``include "<file>"`` line is replaced by the text of that file:
    ``repro.nim`` keeps its engine-only part (the test-artifact tables among
    it) in ``repro_recipe_support.nim``, which it includes under a mode guard.
    """
    parts = []
    for line in read_text(root / "repro.nim").splitlines(keepends=True):
        match = RECIPE_INCLUDE_RE.match(line)
        if not match:
            parts.append(line)
            continue
        included = read_text(root / match.group(1))
        if included and not included.endswith("\n"):
            included += "\n"
        parts.append(included)
    return "".join(parts)


def load_slow_review_document(root: Path) -> dict[str, Any]:
    path = root / DEFAULT_SLOW_REVIEWS
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {"provenance": {}, "reviews": {}}
    reviews = doc.get("reviews", {})
    if not isinstance(reviews, dict):
        reviews = {}
    result: dict[str, dict[str, str]] = {}
    for name, review in reviews.items():
        if not isinstance(name, str) or not isinstance(review, dict):
            continue
        category = str(review.get("classification", ""))
        justification = str(review.get("justification", ""))
        follow_up = str(review.get("followUp", ""))
        if category not in SLOW_REVIEW_CATEGORIES or not justification or not follow_up:
            continue
        result[name] = {
            "classification": category,
            "justification": justification,
            "followUp": follow_up,
        }
    provenance = doc.get("provenance", {})
    if not isinstance(provenance, dict):
        provenance = {}
    return {"provenance": provenance, "reviews": result}


def load_slow_reviews(root: Path) -> dict[str, dict[str, str]]:
    return load_slow_review_document(root)["reviews"]


@dataclasses.dataclass(frozen=True)
class NimToken:
    kind: str
    value: str
    line: int
    column: int


@dataclasses.dataclass(frozen=True)
class NimUnittestBindings:
    unqualified: frozenset[str]
    qualifiers: frozenset[str]


@dataclasses.dataclass(frozen=True)
class NimDeclaration:
    kind: str
    token: NimToken
    expression_start: int
    colon: int


@dataclasses.dataclass(frozen=True)
class NimRuntimeCompilerApi:
    module: str
    name: str
    pattern: str


@dataclasses.dataclass(frozen=True)
class NimCallable:
    name: str
    declaration_start: int
    body_start: int
    end: int


NIM_DELIMITERS = {"(": ")", "[": "]", "{": "}"}
NIM_CLOSING_DELIMITERS = set(NIM_DELIMITERS.values())
NIM_WORD_OPERATORS = {
    "and",
    "div",
    "in",
    "is",
    "isnot",
    "mod",
    "notin",
    "or",
    "shl",
    "shr",
    "xor",
}
NIM_INLINE_BLOCK_KEYWORDS = {
    "block",
    "case",
    "defer",
    "elif",
    "else",
    "except",
    "finally",
    "for",
    "if",
    "of",
    "static",
    "try",
    "when",
    "while",
}
NIM_BINDING_KEYWORDS = {
    "const",
    "func",
    "let",
    "macro",
    "proc",
    "template",
    "type",
    "var",
}
NIM_UNITTEST_PROVIDER_MODULES = {
    # This repository's protocol shim deliberately overrides and re-exports
    # std/unittest's suite/test templates.
    "ct_test_unittest_parallel",
}


def nim_identifier_value(token: NimToken) -> str | None:
    if token.kind == "identifier":
        return token.value
    if token.kind == "quoted_identifier" and token.value.endswith("`"):
        return token.value[1:-1]
    return None


def nim_name_key(name: str) -> str:
    if not name:
        return ""
    return name[0] + name[1:].replace("_", "").lower()


def nim_identifier_matches(token: NimToken, expected: str) -> bool:
    identifier = nim_identifier_value(token)
    return (
        identifier is not None
        and nim_name_key(identifier) == nim_name_key(expected)
    )


def nim_tokens(text: str) -> list[NimToken]:
    """Return the tokens of ``text``; see ``_lex_nim_tokens``.

    The suite inventory and its test module lex every test source once per
    question they ask of it, and the same process asks many questions. The
    tokens are a pure function of the text and ``NimToken`` is frozen, so
    each distinct text is lexed once; callers get their own list.
    """

    return list(_lex_nim_tokens_cached(text))


@functools.lru_cache(maxsize=None)
def _lex_nim_tokens_cached(text: str) -> tuple[NimToken, ...]:
    return tuple(_lex_nim_tokens(text))


def _lex_nim_tokens(text: str) -> list[NimToken]:
    """Lex enough Nim syntax to find command-style test declarations.

    The inventory must not mistake fixture source, shell snippets, or comments
    for declarations. A full Nim parser would require compiling every test
    with its platform-specific dependency graph. This lexer instead recognizes
    all lexical constructs that can contain arbitrary text, including raw and
    generalized strings, and retains the punctuation needed by the
    import/statement analysis below.
    """

    tokens: list[NimToken] = []
    index = 0
    line = 1
    column = 0
    length = len(text)

    def advance(count: int = 1) -> None:
        nonlocal index, line, column
        for _ in range(count):
            if index >= length:
                return
            if text[index] == "\n":
                line += 1
                column = 0
            elif text[index] == "\t":
                column = (column // 8 + 1) * 8
            else:
                column += 1
            index += 1

    def add(kind: str, value: str, token_line: int, token_column: int) -> None:
        tokens.append(NimToken(kind, value, token_line, token_column))

    def consume_string(raw: bool) -> None:
        triple = text.startswith('"""', index)
        advance(3 if triple else 1)
        while index < length:
            if triple:
                if text.startswith('"""', index):
                    advance(3)
                    return
                advance()
            elif text[index] == "\n":
                # Single-line Nim strings cannot cross a physical line.
                return
            elif text[index] == '"':
                if raw and index + 1 < length and text[index + 1] == '"':
                    # Raw/generalized strings spell an embedded quote as "".
                    advance(2)
                else:
                    advance()
                    return
            elif not raw and text[index] == "\\":
                advance(min(2, length - index))
            else:
                advance()

    while index < length:
        char = text[index]
        if char in " \t\f\v\r":
            advance()
            continue
        if char == "\n":
            add("newline", "\n", line, column)
            advance()
            continue

        if text.startswith("#[", index):
            depth = 1
            advance(2)
            while index < length and depth:
                if text.startswith("#[", index):
                    depth += 1
                    advance(2)
                elif text.startswith("]#", index):
                    depth -= 1
                    advance(2)
                elif text[index] == "\n":
                    add("newline", "\n", line, column)
                    advance()
                else:
                    advance()
            continue
        if char == "#":
            while index < length and text[index] != "\n":
                advance()
            continue

        if char == '"':
            token_line, token_column = line, column
            start = index
            consume_string(raw=False)
            add("string", text[start:index], token_line, token_column)
            continue

        if char == "`":
            token_line, token_column = line, column
            start = index
            advance()
            while index < length and text[index] not in "`\n":
                advance()
            if index < length and text[index] == "`":
                advance()
            add("quoted_identifier", text[start:index], token_line, token_column)
            continue

        if char == "'" and (
            index == 0 or not (text[index - 1].isalnum() or text[index - 1] == "_")
        ):
            token_line, token_column = line, column
            start = index
            advance()
            while index < length and text[index] != "\n":
                if text[index] == "\\":
                    advance(min(2, length - index))
                elif text[index] == "'":
                    advance()
                    break
                else:
                    advance()
            add("char", text[start:index], token_line, token_column)
            continue

        if char.isalpha() or char == "_" or ord(char) >= 128:
            token_line, token_column = line, column
            start = index
            while index < length and (
                text[index].isalnum() or text[index] == "_" or ord(text[index]) >= 128
            ):
                advance()
            identifier = text[start:index]
            if index < length and text[index] == '"':
                # Generalized strings (including r"...", fmt"...", and their
                # triple-quoted forms) are one expression token. Treating the
                # prefix separately would expose embedded fixture source.
                consume_string(raw=True)
                add("string", text[start:index], token_line, token_column)
            else:
                add("identifier", identifier, token_line, token_column)
            continue

        if char.isdigit():
            token_line, token_column = line, column
            start = index
            while index < length and (
                text[index].isalnum() or text[index] in "._'"
            ):
                advance()
            add("atom", text[start:index], token_line, token_column)
            continue

        token_line, token_column = line, column
        if char in "()[]{}:;,":
            add("punctuation", char, token_line, token_column)
            advance()
            continue
        if char in "+-*/\\<>!?^.|%=~&@$":
            start = index
            while index < length and text[index] in "+-*/\\<>!?^.|%=~&@$":
                advance()
            add("operator", text[start:index], token_line, token_column)
            continue
        add("punctuation", char, token_line, token_column)
        advance()

    return tokens


def nim_outer_depths(tokens: list[NimToken]) -> list[int]:
    """Return delimiter depth, using -1 after structurally invalid input."""

    depths: list[int] = []
    stack: list[str] = []
    structurally_invalid = False
    for token in tokens:
        depths.append(-1 if structurally_invalid else len(stack))
        if structurally_invalid:
            continue
        if token.value in NIM_DELIMITERS:
            stack.append(NIM_DELIMITERS[token.value])
        elif token.value in NIM_CLOSING_DELIMITERS:
            if stack and stack[-1] == token.value:
                stack.pop()
            else:
                structurally_invalid = True
    return depths


def nim_previous_token(tokens: list[NimToken], position: int) -> int | None:
    position -= 1
    while position >= 0 and tokens[position].kind == "newline":
        position -= 1
    return position if position >= 0 else None


def nim_is_word_operator(token: NimToken) -> bool:
    identifier = nim_identifier_value(token)
    return (
        identifier is not None
        and nim_name_key(identifier) in NIM_WORD_OPERATORS
    )


def nim_is_continuation(token: NimToken) -> bool:
    return (
        token.kind == "operator"
        or nim_is_word_operator(token)
        or token.value in {",", "(", "[", "{"}
    )


def nim_statement_start(
    tokens: list[NimToken],
    depths: list[int],
    position: int,
    body_colons: set[int],
) -> bool:
    if depths[position] != 0:
        return False
    previous = nim_previous_token(tokens, position)
    if previous is None:
        return True
    previous_token = tokens[previous]
    if previous_token.line == tokens[position].line:
        return previous_token.value == ";" or previous in body_colons
    return not nim_is_continuation(previous_token)


def nim_statement_end(
    tokens: list[NimToken], depths: list[int], position: int
) -> int:
    """Find the conservative end of an import/from statement."""

    start_depth = depths[position]
    cursor = position + 1
    previous: NimToken | None = None
    while cursor < len(tokens):
        token = tokens[cursor]
        if token.value == ";" and depths[cursor] == start_depth:
            return cursor
        if token.kind == "newline" and depths[cursor] == start_depth:
            if previous is not None and not nim_is_continuation(previous):
                return cursor
        elif token.kind != "newline":
            previous = token
        cursor += 1
    return len(tokens)


def nim_direct_unittest_imports(
    statement: list[NimToken],
) -> tuple[set[str], set[str]]:
    """Resolve direct ``std/unittest`` imports and module aliases.

    Bare ``import unittest`` is deliberately not inferred: a local module can
    shadow the standard library. Re-exported and ``include``-provided bindings
    are likewise outside a lexical inventory. The corpus gate below requires
    every counted test file to have an explicit, resolvable stdlib binding.
    """

    unqualified: set[str] = set()
    qualifiers: set[str] = set()
    cursor = 0
    while cursor < len(statement):
        provider = nim_identifier_value(statement[cursor])
        if (
            provider is not None
            and any(
                nim_name_key(provider) == nim_name_key(name)
                for name in NIM_UNITTEST_PROVIDER_MODULES
            )
            and (cursor == 0 or statement[cursor - 1].value == ",")
        ):
            tail = cursor + 1
            alias: str | None = None
            if (
                tail + 1 < len(statement)
                and nim_identifier_matches(statement[tail], "as")
            ):
                alias = nim_identifier_value(statement[tail + 1])
                tail += 2
            qualifiers.add(alias or provider)
            if alias is None:
                unqualified.update({"test", "suite"})
            cursor = tail
            continue

        if cursor + 2 >= len(statement):
            break
        if not (
            nim_identifier_matches(statement[cursor], "std")
            and statement[cursor + 1].value == "/"
        ):
            cursor += 1
            continue

        module = statement[cursor + 2]
        if nim_identifier_matches(module, "unittest"):
            tail = cursor + 3
            alias: str | None = None
            if (
                tail + 1 < len(statement)
                and nim_identifier_matches(statement[tail], "as")
            ):
                alias = nim_identifier_value(statement[tail + 1])
                tail += 2
            qualifiers.add(alias or "unittest")
            if alias is None:
                excluded: set[str] = set()
                except_position = next(
                    (
                        index
                        for index in range(tail, len(statement))
                        if nim_identifier_matches(statement[index], "except")
                    ),
                    None,
                )
                if except_position is not None:
                    excluded = {
                        name
                        for token in statement[except_position + 1 :]
                        if (name := nim_identifier_value(token)) is not None
                    }
                unqualified.update({"test", "suite"} - {
                    name
                    for name in {"test", "suite"}
                    if any(
                        nim_name_key(name) == nim_name_key(excluded_name)
                        for excluded_name in excluded
                    )
                })
            cursor = tail
            continue

        if module.value == "[":
            bracket_depth = 1
            member = cursor + 3
            while member < len(statement) and bracket_depth:
                token = statement[member]
                if token.value == "[":
                    bracket_depth += 1
                elif token.value == "]":
                    bracket_depth -= 1
                elif bracket_depth == 1 and nim_identifier_matches(token, "unittest"):
                    alias: str | None = None
                    if (
                        member + 2 < len(statement)
                        and nim_identifier_matches(statement[member + 1], "as")
                    ):
                        alias = nim_identifier_value(statement[member + 2])
                    qualifiers.add(alias or "unittest")
                    if alias is None:
                        unqualified.update({"test", "suite"})
                member += 1
            cursor = member
            continue
        cursor += 1

    return unqualified, qualifiers


def nim_unittest_bindings(
    tokens: list[NimToken], depths: list[int]
) -> NimUnittestBindings:
    """Return std/unittest names that are lexically unambiguous in this file."""

    unqualified: set[str] = set()
    qualifiers: set[str] = set()
    body_colons: set[int] = set()

    for position, token in enumerate(tokens):
        if depths[position] != 0 or token.kind == "newline":
            continue
        if token.value == ":":
            previous = nim_previous_token(tokens, position)
            if previous is not None:
                head = previous
                while head > 0 and not nim_statement_start(
                    tokens, depths, head, body_colons
                ):
                    head -= 1
                identifier = nim_identifier_value(tokens[head])
                if (
                    identifier is not None
                    and nim_name_key(identifier) in NIM_INLINE_BLOCK_KEYWORDS
                ):
                    body_colons.add(position)
            continue
        if not nim_statement_start(tokens, depths, position, body_colons):
            continue

        if nim_identifier_matches(token, "import"):
            end = nim_statement_end(tokens, depths, position)
            statement = [
                item
                for item in tokens[position + 1 : end]
                if item.kind != "newline"
            ]
            bare, modules = nim_direct_unittest_imports(statement)
            unqualified.update(bare)
            qualifiers.update(modules)
        elif nim_identifier_matches(token, "from"):
            end = nim_statement_end(tokens, depths, position)
            statement = [
                item
                for item in tokens[position + 1 : end]
                if item.kind != "newline"
            ]
            if (
                len(statement) >= 4
                and nim_identifier_matches(statement[0], "std")
                and statement[1].value == "/"
                and nim_identifier_matches(statement[2], "unittest")
                and nim_identifier_matches(statement[3], "import")
            ):
                for item in statement[4:]:
                    for name in ("test", "suite"):
                        if nim_identifier_matches(item, name):
                            unqualified.add(name)

    # A local declaration with one of these names makes whole-file lexical
    # resolution ambiguous without Nim's semantic scope graph. Fail
    # conservatively rather than count an unrelated macro or receiver.
    shadowed: set[str] = set()
    for position, token in enumerate(tokens):
        identifier = nim_identifier_value(token)
        if (
            identifier is None
            or nim_name_key(identifier) not in NIM_BINDING_KEYWORDS
            or not nim_statement_start(tokens, depths, position, body_colons)
        ):
            continue
        cursor = position + 1
        while cursor < len(tokens) and tokens[cursor].kind == "newline":
            cursor += 1
        if cursor >= len(tokens):
            continue
        bound_name = nim_identifier_value(tokens[cursor])
        if bound_name is not None:
            shadowed.add(bound_name)

    return NimUnittestBindings(
        unqualified=frozenset(
            name
            for name in unqualified
            if not any(nim_name_key(name) == nim_name_key(item) for item in shadowed)
        ),
        qualifiers=frozenset(
            name
            for name in qualifiers
            if not any(nim_name_key(name) == nim_name_key(item) for item in shadowed)
        ),
    )


def nim_declaration_reference(
    tokens: list[NimToken],
    position: int,
    bindings: NimUnittestBindings,
) -> tuple[str, int] | None:
    for name in ("suite", "test"):
        if (
            nim_identifier_matches(tokens[position], name)
            and name in bindings.unqualified
        ):
            return name, position

    if position + 2 >= len(tokens) or tokens[position + 1].value != ".":
        return None
    qualifier = nim_identifier_value(tokens[position])
    if qualifier is None or not any(
        nim_name_key(qualifier) == nim_name_key(item)
        for item in bindings.qualifiers
    ):
        return None
    for name in ("suite", "test"):
        if nim_identifier_matches(tokens[position + 2], name):
            return name, position + 2
    return None


def nim_parse_declaration(
    tokens: list[NimToken],
    reference_start: int,
    keyword_position: int,
    kind: str,
) -> NimDeclaration | None:
    """Parse one complete unittest declaration from a statement start."""

    stack: list[str] = []
    saw_expression = False
    expression_token: NimToken | None = None
    expression_start = keyword_position + 1
    cursor = expression_start
    declaration_colon: int | None = None

    while cursor < len(tokens):
        candidate = tokens[cursor]
        if candidate.kind == "newline":
            if not stack:
                next_position = cursor + 1
                while (
                    next_position < len(tokens)
                    and tokens[next_position].kind == "newline"
                ):
                    next_position += 1
                if next_position >= len(tokens):
                    break
                next_token = tokens[next_position]
                can_continue = (
                    not saw_expression
                    or (
                        expression_token is not None
                        and nim_is_continuation(expression_token)
                    )
                    or next_token.kind == "operator"
                    or nim_is_word_operator(next_token)
                )
                if (
                    next_token.column <= tokens[reference_start].column
                    or not can_continue
                ):
                    break
            cursor += 1
            continue

        if candidate.value in NIM_DELIMITERS:
            stack.append(NIM_DELIMITERS[candidate.value])
            saw_expression = True
        elif candidate.value in NIM_CLOSING_DELIMITERS:
            if not stack or stack[-1] != candidate.value:
                break
            stack.pop()
            saw_expression = True
        elif candidate.value == ":" and not stack:
            if (
                saw_expression
                and expression_token is not None
                and not nim_is_continuation(expression_token)
                and expression_token.value not in {",", ";"}
            ):
                declaration_colon = cursor
            break
        elif candidate.value == ";" and not stack:
            break
        elif (
            not stack
            and candidate.kind == "operator"
            and candidate.value.endswith("=")
            and candidate.value not in {"==", "<=", ">=", "!="}
        ):
            break
        else:
            saw_expression = True
        expression_token = candidate
        cursor += 1

    if declaration_colon is None:
        return None

    body_position = declaration_colon + 1
    while (
        body_position < len(tokens)
        and tokens[body_position].kind == "newline"
    ):
        body_position += 1
    if body_position >= len(tokens) or tokens[body_position].value == ";":
        return None
    body_token = tokens[body_position]
    colon_token = tokens[declaration_colon]
    if (
        body_token.line != colon_token.line
        and body_token.column <= tokens[reference_start].column
    ):
        return None
    return NimDeclaration(
        kind=kind,
        token=tokens[keyword_position],
        expression_start=expression_start,
        colon=declaration_colon,
    )


def nim_declarations(tokens: list[NimToken]) -> list[NimDeclaration]:
    """Return lexically resolvable std/unittest suite/test declarations."""

    depths = nim_outer_depths(tokens)
    bindings = nim_unittest_bindings(tokens, depths)
    declarations: list[NimDeclaration] = []
    body_colons: set[int] = set()

    for position, token in enumerate(tokens):
        if depths[position] != 0:
            continue
        if token.value == ":":
            previous = nim_previous_token(tokens, position)
            if previous is not None:
                head = previous
                while head > 0 and not nim_statement_start(
                    tokens, depths, head, body_colons
                ):
                    head -= 1
                identifier = nim_identifier_value(tokens[head])
                if (
                    identifier is not None
                    and nim_name_key(identifier) in NIM_INLINE_BLOCK_KEYWORDS
                ):
                    body_colons.add(position)
            continue
        reference = nim_declaration_reference(tokens, position, bindings)
        if reference is None or not nim_statement_start(
            tokens, depths, position, body_colons
        ):
            continue
        kind, keyword_position = reference
        declaration = nim_parse_declaration(
            tokens, position, keyword_position, kind
        )
        if declaration is None:
            continue
        declarations.append(declaration)
        body_colons.add(declaration.colon)

    return declarations


BUNDLE_IMPORT_RE = re.compile(r'(?m)^\s*import\s+"([^"]+)"\s*$')


def bundle_member_paths(root: Path, source: str, text: str) -> list[str]:
    """Return the members a shared pure-unit binary folds in, or [] if it is not one.

    A bundle (Suite-Modernization M4) is a generated source under
    ``tests/bundles/`` whose entire body is quoted relative ``import`` lines.
    It declares no ``suite`` and no ``test`` of its own, so a static scan of
    the bundle file alone reads zero cases while the built binary enumerates
    every member's — and the two surfaces would disagree by the whole batch.

    That disagreement matters more than the number. The static scan exists to
    corroborate the catalog INDEPENDENTLY: when both move by the same amount,
    "N new cases" is a fact about the suite rather than about one mechanism.
    Letting consolidation silently zero one side would keep the totals
    explainable while destroying the cross-check, which is the opposite of
    what the pins around it are for. So the scan follows the imports and sums
    the members it actually finds.

    Recognition is deliberately narrow — the directory AND an import-only body
    — so an ordinary test that happens to open with a quoted import is never
    mistaken for an aggregator and expanded into cases it does not own.
    """
    if not source.startswith("tests/bundles/"):
        return []
    body = [
        line
        for line in text.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    if not body:
        return []
    imports = BUNDLE_IMPORT_RE.findall(text)
    if len(imports) != len(body):
        # Something other than imports lives here; not an aggregator.
        return []
    members: list[str] = []
    bundle_dir = (root / source).parent
    for target in imports:
        resolved = (bundle_dir / (target + ".nim")).resolve()
        try:
            members.append(resolved.relative_to(root.resolve()).as_posix())
        except ValueError:
            # Outside the repo; record nothing rather than guess.
            continue
    return members


def count_nim_cases(text: str) -> dict[str, Any]:
    tokens = nim_tokens(text)
    declarations = nim_declarations(tokens)
    suite_declarations = [
        declaration for declaration in declarations if declaration.kind == "suite"
    ]
    tests = [
        declaration for declaration in declarations if declaration.kind == "test"
    ]
    suites: list[str] = []
    for declaration in suite_declarations:
        expression_position = declaration.expression_start
        while (
            expression_position < len(tokens)
            and tokens[expression_position].kind == "newline"
        ):
            expression_position += 1
        if expression_position >= len(tokens):
            continue
        expression = tokens[expression_position]
        if (
            expression.kind == "string"
            and expression.value.startswith('"')
            and not expression.value.startswith('"""')
            and expression.value.endswith('"')
        ):
            suites.append(expression.value[1:-1])
    return {
        "suiteCount": len(suite_declarations),
        "caseCount": len(tests),
        "suites": suites,
    }


def count_python_cases(path: Path) -> dict[str, Any]:
    text = read_text(path)
    try:
        tree = ast.parse(text, filename=str(path))
    except SyntaxError:
        return {"suiteCount": 0, "caseCount": 0, "suites": []}
    count = 0
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name.startswith("test_"):
            count += 1
    return {"suiteCount": 1 if count else 0, "caseCount": count, "suites": [path.stem] if count else []}


# ---------------------------------------------------------------------------
# Static case-count baseline
# ---------------------------------------------------------------------------
#
# WHY THIS FILE EXISTS, and what it replaces.
#
# The suite-inventory gate used to pin the static case total as a single
# hand-typed integer inside the test file ("the nim sources sum to 6839").
# That mechanism cannot work, for three compounding reasons:
#
#   1. NOTHING REGENERATES IT. The number could only be produced by a full
#      ``build_inventory`` run, which probes every test binary and therefore
#      needs a tree with ~1240 built binaries. A contributor adding one
#      ``test "…":`` line had no command to run and no way to learn the new
#      value short of a full build.
#   2. OWNERSHIP IS NON-LOCAL. A global sum over 1240 sources is moved by an
#      edit to any one of them, but nothing in the edited file points at the
#      pin, so the obligation is invisible at the point of the change.
#   3. IT WAS PERMANENTLY RED, so its signal carried no information. Because
#      the assertion lived behind a full-binary inventory that a normal tree
#      cannot satisfy, contributors saw the gate fail for environmental
#      reasons and stopped reading it — and 19, then 26, statically visible
#      cases reached the tree without anyone moving the pin.
#
# A permanently red gate teaches everyone to ignore it, which is strictly
# worse than no gate. So the aggregate is no longer a literal: it is DERIVED
# from this checked-in per-source baseline, which is
#
#   * regenerable in under a minute in ANY tree, built or not
#     (``--write-static-case-counts``), because a static source scan needs no
#     binaries at all — against roughly six hours of building plus a
#     half-hour of binary probing for the number it replaces;
#   * a REVIEWABLE DIFF rather than an opaque integer — ``-4`` on a named
#     source is visible in code review, whereas ``6839 -> 6835`` is not;
#   * still exactly the gate it was: a case that silently disappears from
#     the catalog shows up here as a decrease or a dropped row, and the
#     failure message names the source and both numbers.
STATIC_CASE_COUNTS_PATH = Path("scripts/reprobuild-suite-static-case-counts.tsv")
STATIC_CASE_COUNTS_REGENERATE_COMMAND = (
    "python3 scripts/reprobuild_suite_inventory.py --write-static-case-counts"
)
STATIC_CASE_COUNTS_HEADER = (
    "# reprobuild suite static case-count baseline\n"
    "#\n"
    "# One row per test source declared in repro_tests.nim, sorted by source.\n"
    "# Columns: <source>\\t<language>\\t<static case count>\n"
    "#\n"
    "# This is a SOURCE-TEXT scan, not the authoritative per-binary catalog\n"
    "# count: it sums every when/else branch and cannot expand wrapper\n"
    "# templates or loops that register a case per element. It is pinned\n"
    "# anyway because it is the only case-count surface that can be measured\n"
    "# — and regenerated — without a fully built tree, which is what makes it\n"
    "# a gate everyone can actually keep green.\n"
    "#\n"
    "# Regenerate after adding or removing test cases:\n"
    f"#   {STATIC_CASE_COUNTS_REGENERATE_COMMAND}\n"
    "#\n"
    "# Review the diff. A row that DECREASES or DISAPPEARS is a test leaving\n"
    "# the suite; that is the event this baseline exists to make visible.\n"
)


def static_case_counts(root: Path) -> dict[str, tuple[str, int]]:
    """Per-source static case counts for every declared test source.

    Pure function of the source tree plus ``repro_tests.nim``. Deliberately
    independent of ``build_inventory``: it must be measurable in a tree with
    no built test binaries, which is the normal state of a working checkout
    and the state in which the old integer pin was unmaintainable.
    """
    nim_specs, python_specs = parse_repro_tests(root)
    counts: dict[str, tuple[str, int]] = {}
    for spec in nim_specs:
        text = read_text(root / spec.source)
        # A consolidation bundle's own body is nothing but imports, so
        # scanning it literally reads zero. `build_inventory` already follows
        # a bundle into its members; this surface must follow the same rule or
        # the two static readings disagree by the whole bundle — and the
        # per-entry baseline check compares exactly those two readings.
        members = bundle_member_paths(root, spec.source, text)
        if members:
            count = sum(
                count_nim_cases(read_text(root / member))["caseCount"]
                for member in members
            )
        else:
            count = count_nim_cases(text)["caseCount"]
        counts[spec.source] = ("nim", count)
    for spec in python_specs:
        counts[spec.source] = (
            "python",
            count_python_cases(root / spec.source)["caseCount"],
        )
    return counts


def render_static_case_counts(counts: Mapping[str, tuple[str, int]]) -> str:
    lines = [STATIC_CASE_COUNTS_HEADER]
    for source in sorted(counts):
        language, count = counts[source]
        lines.append(f"{source}\t{language}\t{count}\n")
    return "".join(lines)


def parse_static_case_counts(text: str) -> dict[str, tuple[str, int]]:
    """Read the baseline back. A malformed row is an error, never a skip.

    A parser that shrugged at a bad row would let the baseline be emptied by
    corruption and still report "no drift", which is the exact failure mode
    this whole mechanism exists to remove.
    """
    counts: dict[str, tuple[str, int]] = {}
    for number, line in enumerate(text.splitlines(), start=1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 3:
            raise ValueError(
                f"{STATIC_CASE_COUNTS_PATH}:{number}: expected "
                f"<source>\\t<language>\\t<count>, got {line!r}"
            )
        source, language, raw = fields
        if language not in ("nim", "python"):
            raise ValueError(
                f"{STATIC_CASE_COUNTS_PATH}:{number}: unknown language "
                f"{language!r}"
            )
        try:
            count = int(raw)
        except ValueError:
            raise ValueError(
                f"{STATIC_CASE_COUNTS_PATH}:{number}: case count {raw!r} is "
                "not an integer"
            ) from None
        if source in counts:
            raise ValueError(
                f"{STATIC_CASE_COUNTS_PATH}:{number}: {source} appears twice"
            )
        counts[source] = (language, count)
    return counts


def load_static_case_counts(root: Path) -> dict[str, tuple[str, int]]:
    return parse_static_case_counts(
        (root / STATIC_CASE_COUNTS_PATH).read_text(encoding="utf-8")
    )


def write_static_case_counts(
    root: Path, counts: Mapping[str, tuple[str, int]] | None = None
) -> Path:
    """Write the baseline. `counts` lets a caller reuse a scan it already did.

    The scan walks and tokenizes every declared source, so doing it twice for
    one command is the difference between a check people run and one they
    stop running.

    `newline="\\n"` is load-bearing, not tidiness. Without it Python's text
    layer translates every "\\n" to "\\r\\n" on Windows, so regenerating this
    tracked baseline there rewrites all ~1291 lines and buries the real
    change in a whole-file diff that has to be hand-normalised before it can
    be reviewed. The file is byte-identical across platforms now.
    """
    if counts is None:
        counts = static_case_counts(root)
    path = root / STATIC_CASE_COUNTS_PATH
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        render_static_case_counts(counts), encoding="utf-8", newline="\n"
    )
    return path


def static_case_count_drift(
    recorded: Mapping[str, tuple[str, int]],
    measured: Mapping[str, tuple[str, int]],
) -> dict[str, Any]:
    """Classify baseline-vs-tree disagreement by DIRECTION, not just presence.

    Losses (a source that dropped rows, or vanished from the catalog) are
    reported separately from gains because they are the dangerous direction:
    a gain is a contributor who forgot to regenerate, a loss is coverage
    leaving the suite.
    """
    lost = sorted(set(recorded) - set(measured))
    gained = sorted(set(measured) - set(recorded))
    decreased: list[tuple[str, int, int]] = []
    increased: list[tuple[str, int, int]] = []
    relabelled: list[tuple[str, str, str]] = []
    for source in sorted(set(recorded) & set(measured)):
        was_language, was = recorded[source]
        now_language, now = measured[source]
        if was_language != now_language:
            relabelled.append((source, was_language, now_language))
        if now < was:
            decreased.append((source, was, now))
        elif now > was:
            increased.append((source, was, now))
    return {
        "lostSources": lost,
        "gainedSources": gained,
        "decreased": decreased,
        "increased": increased,
        "relabelled": relabelled,
        "recordedTotal": sum(count for _, count in recorded.values()),
        "measuredTotal": sum(count for _, count in measured.values()),
        "clean": not (lost or gained or decreased or increased or relabelled),
    }


def format_static_case_count_drift(drift: Mapping[str, Any]) -> str:
    if drift["clean"]:
        return ""
    lines = [
        f"{STATIC_CASE_COUNTS_PATH} disagrees with the tree "
        f"({drift['recordedTotal']} recorded vs {drift['measuredTotal']} "
        "statically scanned).",
        "",
    ]
    if drift["lostSources"]:
        lines.append(
            "COVERAGE LOST — these sources are in the baseline but are no "
            "longer declared in repro_tests.nim:"
        )
        lines.extend(f"  - {source}" for source in drift["lostSources"])
        lines.append("")
    if drift["decreased"]:
        lines.append(
            "COVERAGE LOST — these sources declare FEWER cases than the "
            "baseline records:"
        )
        lines.extend(
            f"  - {source}: {was} -> {now} ({now - was})"
            for source, was, now in drift["decreased"]
        )
        lines.append("")
    if drift["gainedSources"]:
        lines.append("new sources, not yet in the baseline:")
        lines.extend(f"  + {source}" for source in drift["gainedSources"])
        lines.append("")
    if drift["increased"]:
        lines.append("sources that gained cases since the baseline:")
        lines.extend(
            f"  + {source}: {was} -> {now} (+{now - was})"
            for source, was, now in drift["increased"]
        )
        lines.append("")
    if drift["relabelled"]:
        lines.append("sources whose language changed:")
        lines.extend(
            f"  ! {source}: {was} -> {now}"
            for source, was, now in drift["relabelled"]
        )
        lines.append("")
    lines.append(
        "If every line above is intended, regenerate the baseline and "
        "commit the diff:"
    )
    lines.append(f"  {STATIC_CASE_COUNTS_REGENERATE_COMMAND}")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Built-binary case catalog (spec §3.2 / §6.5 ``--list-json``, §16.4 catalog)
# ---------------------------------------------------------------------------
#
# The static ``count_nim_cases`` scanner above counts ``test "..."``
# declarations in source text. That model does not match runtime
# registration and cannot be repaired with better heuristics. To be correct
# it would have to:
#
#   * evaluate ``when`` conditions — the scanner sums every branch, but
#     only one registers (44 sources over-counted on this tree);
#   * expand user-defined wrapper templates such as
#     ``template gatedTest(name: string; body: untyped) = test name:`` —
#     the scanner sees no ``test`` declaration at all and counts zero
#     (13 sources under-counted);
#   * evaluate loops that register a case per element, e.g.
#     ``for example in PopulatedExamples: test "example " & example`` —
#     one literal declaration, 71 registered cases.
#
# All three require being a Nim compiler.
#
# The built binary already knows the answer, so it is the authority here.
# ``--list-json`` is the only surface that carries the per-case protocol
# fields (``bodyHash``, ``group``, ``threadsRequired``, ``xfail``, ``tags``,
# ``deterministic``); ``--catalog`` emits only ``{name: bodyHash}``. Those
# fields are retained verbatim in the JSON inventory, which makes this the
# first consumer of M1's catalog artifacts.
#
# A binary that cannot enumerate is never silently recorded as zero cases.
# It lands in an enumerated quarantine list with a machine-readable reason,
# so the failure stays visible and shrinkable instead of masquerading as a
# coverage fact. Its static count is retained as `staticCaseCount` for
# visibility but is EXCLUDED from the authoritative total: the static scan
# sums every `when`/`else` branch, which is the very over-count this
# rework exists to remove, so importing it here would reintroduce the bug
# at exactly the point where the binary went silent.

# Per-case protocol detail is written HERE, not into the tracked inventory.
#
# This artifact is deliberately UNTRACKED (build/ is gitignored) and must
# stay that way until campaign defect #52 is fixed. `bodyHash` is a function
# of the project's ABSOLUTE PATH: any construct that expands to a string
# literal carrying the absolute source path (`check` via
# `newStrLitNode(checked.lineInfo)`, `doAssert` via `instantiationInfo`) is
# hashed verbatim by the compiler's `hashBodyTree`, so catalog hashes are
# comparable only within one fixed project path.
#
# Checking these in would therefore rewrite every hash for every developer
# and CI runner whose checkout lives at a different path — churn that
# carries no signal and that defeats the byte-level catalog diffing spec
# §16.4 protects when it forbids an embedded `compiled_at`.
#
# Once #52 is fixed and hashes are path-stable, this artifact becomes the
# input to M6's cross-host catalog diffing. Do not "helpfully" track it
# before then.
DEFAULT_CASE_CATALOG = Path("build/reprobuild-suite-case-catalog.json")
CASE_CATALOG_SCHEMA = "reprobuild-suite-case-catalog/1"

# Run-catalog seed: the OTHER probe of the same 1500 binaries.
#
# `tools/test-runner/repro_test_runner.nim` runs `--list-json` on every test
# binary before it can build its work queue -- it has no choice, that probe IS
# how per-case addressability exists -- and `scripts/run_tests.sh` runs both
# that runner and this inventory in the same suite invocation. So the suite
# paid for the identical enumeration twice, by two mechanisms that could not
# see each other. The runner now publishes what it learned
# (`--catalog-write`), and this reads it.
#
# IT IS A CACHE SEED, NOT A SOURCE OF TRUTH, and the distinction is the whole
# design. Imported entries are injected into exactly the same dict the on-disk
# probe cache populates and pass through exactly the same gate:
#
#   * the entry's `key` must equal `binary_cache_key(binary)` -- the binary's
#     CURRENT size and mtime -- so a binary rebuilt or touched since the runner
#     looked is re-probed, not believed;
#   * only `status == "ok"` is ever reusable, which is what keeps the
#     quarantine taxonomy honest: the runner classifies every probe failure as
#     the single fact "opaque", and that word cannot be imported into a
#     taxonomy whose entire purpose is to separate `timeout` (a fact about the
#     host, and grounds to abort) from `no-protocol-support` (a fact about the
#     binary). A binary the runner could not enumerate simply arrives with no
#     information and this module probes it itself.
#
# Every way of not understanding the document -- absent, unreadable, wrong
# version, written under a different project root, a binary it does not
# mention, a binary whose stat it could not take, an ambiguous stem -- resolves
# to PROBE IT. There is no path on which failing to understand the seed causes
# a case count to be invented.
RUN_CATALOG_ENV = "REPROBUILD_SUITE_INVENTORY_RUN_CATALOG"
# The runner's `caseDetailVersion`, which is versioned separately from its
# selection contract. See `runCatalogDocument` in the runner.
RUN_CATALOG_CASE_DETAIL_VERSION = 1

CATALOG_CACHE_PATH = Path("build/reprobuild-suite-catalog-cache.json")
# Version 2 refuses to read a version-1 cache. Version 1 stored NEGATIVE
# results (a `timeout`, a `dynamic-link-failure`) keyed by the binary's
# size and mtime, so one loaded host permanently pinned an environmental
# failure into every later run on that machine. Any v1 file on disk is
# therefore assumed poisoned and ignored rather than migrated.
CATALOG_CACHE_VERSION = 2

# Per-binary wall-clock bound for the PARALLEL probe pass.
#
# Sized from measurement, not taste. The slowest binary in the tree,
# `recipes/packages/source/plasma-workspace/test_plasma_workspace_source.nim`,
# needs ~230 s to answer `--list-json` on an idle host (it runs heavy
# module-init work before argv parsing). The inventory suite as a whole was
# observed taking 703 s against a ~104 s idle baseline on a contended host —
# a ~7x inflation — which puts the contended worst case near 1,610 s. The
# parallel bound is set above that.
#
# This is defence in depth ONLY. The bound existing at all is what turns a
# slow host into a wrong answer, so the real fix is the environmental-reason
# handling below: a `timeout` is never cached, is retried serially, and then
# aborts the run instead of quietly joining the pinned quarantine set.
CATALOG_PROBE_TIMEOUT_SECONDS = 1800
# Retry bound for the SERIAL second pass. The retry runs one binary at a
# time with the parallel pool already drained, so the host is far closer to
# idle; the larger budget exists so that a genuinely slow binary cannot be
# condemned twice by the same transient load.
CATALOG_PROBE_RETRY_TIMEOUT_SECONDS = 3600
CATALOG_PROBE_WORKERS = 16

# Per-case protocol fields retained verbatim from ``--list-json``.
CATALOG_CASE_FIELDS = (
    "suite",
    "name",
    "test",
    "file",
    "line",
    "column",
    "kind",
    "group",
    "threadsRequired",
    "xfail",
    "tags",
    "bodyHash",
    "deterministic",
)

# Byte-scan markers mirroring ``looksProtocolAwareByStrings`` in
# tools/test-runner/repro_test_runner.nim. A binary carrying neither marker
# does not implement the protocol at all, which is a different fact from a
# binary that implements it and then failed.
CATALOG_PROTOCOL_MARKERS = (
    b"ct_test_unittest_parallel",
    b"unittest: --run requires a test name",
)

# Dynamic-loader failure signatures. These are ENVIRONMENT defects (the
# binary never reached its own main), not properties of the test, and must
# never be conflated with a missing protocol.
DYNAMIC_LINK_MARKERS = (
    "could not load:",                       # Nim dlopen shim
    "error while loading shared libraries",  # glibc ld.so
    "cannot open shared object file",        # glibc ld.so detail line
    "Library not loaded:",                   # macOS dyld
    "image not found",                       # macOS dyld detail line
)

QUARANTINE_REASON_DESCRIPTIONS = {
    "dynamic-link-failure": (
        "the dynamic loader could not resolve a shared library, so the "
        "binary never reached its own entry point (environment defect)"
    ),
    "no-protocol-support": (
        "the binary carries no protocol marker string, so it does not "
        "implement --list-json at all"
    ),
    "empty-output": "--list-json exited zero but wrote nothing to stdout",
    "nonzero-exit": "--list-json exited non-zero",
    "timeout": "--list-json exceeded the per-binary wall-clock bound",
    "unparseable-json": "--list-json stdout contained no decodable catalog document",
    "malformed-catalog": "the catalog document has no `tests` array",
    "no-member-cases": (
        "the source is grouped into a test binary that enumerates, and none "
        "of that binary's cases is declared by this source on this host "
        "(on its own it would build a binary with no protocol support)"
    ),
}

# Probe-failure taxonomy, split by WHAT THE FAILURE IS A FACT ABOUT. This
# split is the whole point of the quarantine mechanism and every other rule
# in this module derives from it.
#
# INTRINSIC — a property of the binary's own content, reproducible on any
# host from the same bytes. It may be cached, and it may legitimately be a
# member of the pinned quarantine set: the set is then a statement about the
# tree, which is what a pin is for.
INTRINSIC_QUARANTINE_REASONS = frozenset(
    {
        # No protocol marker in the image at all: nothing to enumerate.
        "no-protocol-support",
        # The binary answered and its answer is not a catalog. That is the
        # binary's output, not the host's.
        "unparseable-json",
        "malformed-catalog",
        # The group binary answered; this source declared nothing in it.
        # A fact about the source and the binary's bytes, like the above.
        "no-member-cases",
    }
)

# ENVIRONMENTAL — a property of THIS HOST or THIS RUN, not of the test. A
# timeout is not a fact about a test; neither is a missing shared library,
# an OOM kill surfacing as a non-zero exit, or a truncated stdout.
#
# Three rules, all enforced below:
#   1. never cached — caching one makes a transient load permanent;
#   2. always retried serially with a longer budget, because the parallel
#      pass is exactly the condition that produces them;
#   3. if the retry also fails, the run ABORTS with an explicit environment
#      error. It must never silently mutate the pinned quarantine set,
#      because that converts "this host was busy" into "this test lost
#      coverage".
ENVIRONMENTAL_QUARANTINE_REASONS = frozenset(
    {
        "timeout",
        "dynamic-link-failure",
        "empty-output",
        # Ambiguous by nature (a genuinely broken binary also exits
        # non-zero), and deliberately classified as environmental: the
        # consequence of misclassifying it that way is a loud abort that a
        # human resolves, while the consequence of the other choice is a
        # silent coverage loss. Fail towards the noisy option.
        "nonzero-exit",
    }
)


class CatalogEnvironmentError(RuntimeError):
    """A probe failed for a reason that is a fact about the host, not the tree.

    Raised only after the serial retry pass has also failed. Aborting is the
    designed outcome: the alternative is emitting an inventory whose case
    counts silently encode how busy the machine happened to be.
    """


def catalog_probe_env() -> dict[str, str]:
    """Environment for probing test binaries.

    Mirrors the runtime library-path construction in scripts/run_tests.sh so
    a probe sees exactly what the suite runner sees. In the current Darwin nix
    dev shell ``CLINGO_LIB``/``ZSTD_LIB`` are empty and the closure is exposed
    through ``LD_LIBRARY_PATH``. Darwin's loader does not consult that Linux
    variable, so copy its entries into both ``DYLD_*`` paths in the CHILD
    environment before the first probe starts. Keeping this normalization
    probe-local is deliberate: exporting ``DYLD_*`` before the graph build
    would change every build action's environment and force a cold rebuild.
    """
    env = dict(os.environ)
    runtime_lib_dirs = [
        candidate
        for candidate in (env.get("CLINGO_LIB", ""), env.get("ZSTD_LIB", ""))
        if candidate and Path(candidate).is_dir()
    ]
    if runtime_lib_dirs:
        joined = ":".join(runtime_lib_dirs)
        for var in (
            "LD_LIBRARY_PATH",
            "DYLD_LIBRARY_PATH",
            "DYLD_FALLBACK_LIBRARY_PATH",
        ):
            existing = env.get(var, "")
            env[var] = f"{joined}:{existing}" if existing else joined

    if sys.platform == "darwin":
        # Nix's Darwin dev shell currently carries the complete runtime
        # closure in LD_LIBRARY_PATH. Preserve order and discard empty path
        # components (which dyld would otherwise interpret as the current
        # directory) while avoiding duplicate growth when CLINGO_LIB/ZSTD_LIB
        # were also present above.
        inherited = [
            entry for entry in env.get("LD_LIBRARY_PATH", "").split(":") if entry
        ]
        for var in ("DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH"):
            existing = [entry for entry in env.get(var, "").split(":") if entry]
            env[var] = ":".join(dict.fromkeys([*inherited, *existing]))
    return env


def binary_has_protocol_marker(path: Path) -> bool:
    """Cheap byte-scan for a protocol marker, chunked with overlap."""
    max_marker = max(len(marker) for marker in CATALOG_PROTOCOL_MARKERS)
    chunk_size = 64 * 1024
    tail = b""
    try:
        with path.open("rb") as handle:
            while True:
                chunk = handle.read(chunk_size)
                if not chunk:
                    return False
                window = tail + chunk
                if any(marker in window for marker in CATALOG_PROTOCOL_MARKERS):
                    return True
                tail = window[-max_marker:] if len(window) >= max_marker else window
    except OSError:
        return False


# What a probe outcome says in `detail`. A quarantined probe outcome lands in
# the TRACKED inventory and baseline report (`catalogEnumeration.quarantine`),
# so `detail` is one of these fixed descriptions, never the probed binary's
# words. What the binary printed -- the first line of its stdout or stderr,
# or the OS's message for one that could not start -- is carried beside it as
# `stdout`, `stderr` or `exception`, which the tracked half reduces to a
# digest (`tracked_quarantine_record`) and the build-local case catalog keeps
# (`catalogProbeOutput`). `CATALOG_QUARANTINE_DETAIL_RE` below holds a tracked
# `detail` to these shapes.
PROBE_DETAIL_NO_PROTOCOL = "no protocol marker string present in the binary"
PROBE_DETAIL_NOT_EXECUTED = "could not execute the binary"
PROBE_DETAIL_LOADER = "a dynamic-loader failure on stderr"
PROBE_DETAIL_EMPTY = "exit 0 and nothing on stdout"
PROBE_DETAIL_UNPARSEABLE = "no catalog document on stdout"
PROBE_DETAIL_MALFORMED = "non-object test entry"
PROBE_DETAIL_MISSING_BINARY = "no built binary under build/test-bin"
CATALOG_PROBE_OUTPUT_FIELDS = ("stdout", "stderr", "exception")


def probe_outcome(status: str, detail: str, **output: str) -> dict[str, Any]:
    """A probe outcome: its status, a fixed ``detail`` and, when non-empty,
    what the probed binary printed (see ``CATALOG_PROBE_OUTPUT_FIELDS``)."""
    outcome: dict[str, Any] = {"status": status, "detail": detail}
    outcome.update({field: text for field, text in output.items() if text})
    return outcome


def probe_outcome_summary(outcome: Mapping[str, Any]) -> str:
    """``detail`` and the probed binary's words, for this process's own
    console: an environment error has to say what the loader said."""
    parts = [str(outcome.get("detail", ""))]
    parts += [
        f"{field}: {outcome[field]}"
        for field in CATALOG_PROBE_OUTPUT_FIELDS
        if outcome.get(field)
    ]
    return "; ".join(part for part in parts if part)


def first_line(text: str, limit: int = 200) -> str:
    for line in (text or "").splitlines():
        stripped = line.strip()
        if stripped:
            return stripped[:limit]
    return ""


def extract_catalog_document(stdout: str) -> dict[str, Any] | None:
    """Decode the ``--list-json`` payload out of a possibly polluted stream.

    Campaign spec A-2 finding 4 (re-confirmed and unfixed) records that
    ``--list=``/``--list-json``/``--catalog -`` are corruptible by ordinary
    stdout: a source with a top-level ``echo`` interleaves its output with
    the payload. The runner's own probe gives up whenever stdout does not
    start with ``{``. Three progressively more tolerant strategies are used
    here so leaked output degrades into a correct parse rather than a
    spurious quarantine entry.
    """
    text = (stdout or "").strip()
    if not text:
        return None

    def accept(candidate: Any) -> dict[str, Any] | None:
        if isinstance(candidate, dict) and isinstance(candidate.get("tests"), list):
            return candidate
        return None

    # (1) the clean case: the whole stream is the document.
    try:
        found = accept(json.loads(text))
    except ValueError:
        found = None
    if found is not None:
        return found

    # (2) the payload is one line among leaked lines.
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped.startswith("{") or '"tests"' not in stripped:
            continue
        try:
            found = accept(json.loads(stripped))
        except ValueError:
            continue
        if found is not None:
            return found

    # (3) the payload is embedded with leading and/or trailing noise.
    decoder = json.JSONDecoder()
    marker = '{"tests"'
    index = text.find(marker)
    while index >= 0:
        try:
            candidate, _ = decoder.raw_decode(text[index:])
        except ValueError:
            candidate = None
        found = accept(candidate) if candidate is not None else None
        if found is not None:
            return found
        index = text.find(marker, index + 1)
    return None


def probe_binary_catalog(
    binary_path: Path,
    cwd: Path,
    env: dict[str, str],
    timeout_seconds: int,
) -> dict[str, Any]:
    """Enumerate one built test binary through ``--list-json``."""
    if not binary_has_protocol_marker(binary_path):
        return {
            "status": "no-protocol-support",
            "detail": PROBE_DETAIL_NO_PROTOCOL,
        }
    # The probe runs an arbitrary test binary. It must therefore assume the
    # binary may spawn children, and that a binary which has hung may be
    # hanging BECAUSE it is spawning them.
    #
    # `subprocess.run(..., timeout=...)` is the wrong tool for that: on
    # TimeoutExpired it kills the direct child and nothing else, so every
    # grandchild is orphaned and keeps running — and keeps spawning. A
    # recursive binary therefore survived its own timeout, survived the serial
    # retry below, and outlived this process entirely. One did: it reached
    # ~1100 processes and load average 1042, and the host had to be rebooted.
    # The recursion itself is fixed, but "the probe leaks whatever it started"
    # is the part that turned one bad binary into an outage, and that is this
    # function's to own.
    #
    # So: own process group (`start_new_session`), and kill the GROUP on the
    # way out — on timeout, and on any other exit path, since a binary that
    # answered `--list-json` correctly may still have left something behind.
    # Same shape as `run_suite_with_timeout` below; the two should stay in step.
    proc = None
    try:
        proc = subprocess.Popen(
            [str(binary_path), "--list-json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
            cwd=str(cwd),
            env=env,
            start_new_session=True,
        )
    except OSError as exc:
        return probe_outcome("nonzero-exit", PROBE_DETAIL_NOT_EXECUTED, exception=str(exc))

    def reap_group() -> None:
        """SIGKILL the probe's whole process group, tolerating a dead group."""
        if proc is None:
            return
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            try:
                proc.kill()
            except OSError:
                pass

    try:
        stdout, stderr_text = proc.communicate(timeout=timeout_seconds)
    except subprocess.TimeoutExpired:
        reap_group()
        try:
            proc.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            pass
        return {
            "status": "timeout",
            "detail": f"--list-json exceeded {timeout_seconds}s "
            "(process group killed)",
        }
    finally:
        # Not only the timeout path: a binary can exit while leaving a child
        # behind, and an unreaped child of a probe is indistinguishable from
        # the failure above once this process has moved on.
        reap_group()

    completed = subprocess.CompletedProcess(
        args=[str(binary_path), "--list-json"],
        returncode=proc.returncode,
        stdout=stdout,
        stderr=stderr_text,
    )

    stderr = completed.stderr or ""
    # The loader check comes first: a link failure can surface as any exit
    # code, and misreading it as "no protocol" is precisely the error this
    # quarantine taxonomy exists to prevent.
    if any(marker in stderr for marker in DYNAMIC_LINK_MARKERS):
        return probe_outcome(
            "dynamic-link-failure", PROBE_DETAIL_LOADER, stderr=first_line(stderr)
        )
    # TWO-CHANNEL RULE (shared with tools/test-runner/repro_test_runner.nim;
    # keep the two in step).
    #
    # A component that reads two status channels for the same fact — here
    # the process exit code and the `--list-json` document on stdout —
    # must never ABSORB a disagreement between them. It may choose which
    # channel labels the individual item, but a disagreement has to reach
    # the aggregate outcome.
    #
    # The runner resolves the per-case label towards the result document
    # (the case's own first-hand account) and now makes any disagreement
    # force a non-zero aggregate exit. This probe resolves the per-binary
    # label towards the exit code, because a non-zero exit from a program
    # asked only to print its catalog means the enumeration itself is
    # untrustworthy, whatever landed on stdout. The two resolutions differ;
    # the invariant does not, because `nonzero-exit` is classified
    # ENVIRONMENTAL and therefore aborts the run rather than degrading the
    # source to a static count.
    if completed.returncode != 0:
        return probe_outcome(
            "nonzero-exit", f"exit {completed.returncode}", stderr=first_line(stderr)
        )

    document = extract_catalog_document(completed.stdout or "")
    if document is None:
        if not (completed.stdout or "").strip():
            return probe_outcome(
                "empty-output", PROBE_DETAIL_EMPTY, stderr=first_line(stderr)
            )
        return probe_outcome(
            "unparseable-json",
            PROBE_DETAIL_UNPARSEABLE,
            stdout=first_line(completed.stdout),
        )

    cases: list[dict[str, Any]] = []
    for entry in document["tests"]:
        if not isinstance(entry, Mapping):
            return {"status": "malformed-catalog", "detail": PROBE_DETAIL_MALFORMED}
        cases.append({field: entry.get(field) for field in CATALOG_CASE_FIELDS})
    return {"status": "ok", "cases": cases}


STALE_BINARY_STATUS = "source-newer-than-binary"


def _iso_from_ns(mtime_ns: int) -> str:
    return (
        datetime.fromtimestamp(mtime_ns / 1_000_000_000, tz=timezone.utc)
        .isoformat(timespec="seconds")
        .replace("+00:00", "Z")
    )


def binary_staleness(
    source_path: Path, binary_path: Path
) -> dict[str, Any] | None:
    """Probe outcome when a binary predates the source it was built from.

    Returns ``None`` when the binary is at least as new as its source (the
    normal case, and the only case in which the binary may be believed), and
    a probe outcome carrying both timestamps otherwise.

    **mtime deliberately over-reports.** A branch switch rewrites source
    mtimes without touching binaries, so a freshly switched tree can flag
    hundreds of sources that are not really stale. That is the safe
    direction and it is chosen on purpose: refusing to report a count costs
    a rebuild, whereas reporting a count derived from a binary that does not
    match its source is exactly the failure this exists to stop, and it is
    silent. An over-report is loud and self-correcting -- rebuild and it
    goes away.

    Because it over-reports, the diagnostic has to be readable: every
    flagged source is named with both timestamps, so "I just switched
    branches" (hundreds of sources, all with nearly identical source
    mtimes) is distinguishable from "this binary is genuinely stale" (one
    or two sources, source mtime long after the binary) in one read.

    The authoritative version of this question is not mtime at all: `repro`'s
    action cache keys each test-compile edge on source CONTENT, so it alone
    knows whether `build/test-bin/<x>` corresponds to the current source
    regardless of timestamps, and it would not over-report on a branch
    switch. Wiring the inventory to consult it is the better long-term
    shape and is deliberately not done here -- the CAS for those edges is
    empty today (every test compile is `cacheable = false`), so it could not
    answer, and mtime is the version that ships now.
    """
    try:
        source_ns = source_path.stat().st_mtime_ns
        binary_ns = binary_path.stat().st_mtime_ns
    except OSError:
        return None
    if source_ns <= binary_ns:
        return None
    return {
        "status": STALE_BINARY_STATUS,
        "detail": (
            f"source modified {_iso_from_ns(source_ns)} but its binary was "
            f"built {_iso_from_ns(binary_ns)}; rebuild it before believing "
            "any count derived from it"
        ),
        "sourceMtime": _iso_from_ns(source_ns),
        "binaryMtime": _iso_from_ns(binary_ns),
        "staleBySeconds": round((source_ns - binary_ns) / 1_000_000_000, 3),
    }


STALE_BINARY_BRANCH_SWITCH_HINT_THRESHOLD = 20


def stale_binary_note(stale: list[dict[str, Any]]) -> str:
    """A diagnostic a developer can act on in one read.

    mtime over-reports by design (see ``binary_staleness``), so the note has
    to make the two situations tell themselves apart:

    * a branch switch rewrites every checked-out source's mtime at once, so
      it flags MANY sources whose source mtimes are within seconds of each
      other -- the remedy is a rebuild, nothing is really stale;
    * a genuinely stale binary is usually ONE source, edited long after its
      binary was built.

    Both get the same refusal; only the wording differs, and the individual
    sources are always named with both timestamps so the reader can check
    the classification rather than trust it.
    """
    if not stale:
        return ""
    lines = [
        f"{len(stale)} source(s) are newer than their built binary; their "
        "case counts are REFUSED (contributing zero), because a binary "
        "enumerates the revision it was built from, not the one on disk."
    ]
    spread = 0.0
    if len(stale) > 1:
        mtimes = sorted(item["sourceMtime"] for item in stale)
        spread = 1.0 if mtimes[0] != mtimes[-1] else 0.0
    if len(stale) >= STALE_BINARY_BRANCH_SWITCH_HINT_THRESHOLD:
        lines.append(
            "This many at once usually means a branch switch or a fresh "
            "checkout rewrote source mtimes rather than that the tree is "
            "genuinely stale -- compare the source timestamps below: if they "
            "are all within moments of each other, rebuild and re-run."
        )
    for item in sorted(stale, key=lambda entry: entry["source"]):
        lines.append(
            f"  {item['source']}: source {item['sourceMtime']} > binary "
            f"{item['binaryMtime']} (by {item['staleBySeconds']}s); "
            f"static scan reads {item['staticCaseCount']} case(s)"
        )
    return "\n".join(lines)


def sum_field(records: list[dict[str, Any]], field: str) -> int:
    """Sum ``field`` across ``records``, refusing to invent a zero.

    ``sum(item.get(field, 0) for item in records)`` is indistinguishable
    from a passed check when ``field`` does not exist: it returns 0, and 0
    is what a healthy tree also reports. That shape is exactly how
    ``0 source-newer-than-binary`` came to be stated as a measured fact
    three times over while nothing measured it -- the query named a field
    the document never had, every lookup returned ``None``, and the sum was
    vacuously clean.

    So: index, never ``get``. A field this function cannot find is a bug in
    the caller or a document from a different version, and both should stop
    the run rather than report zero.
    """
    total = 0
    for index, item in enumerate(records):
        if field not in item:
            raise KeyError(
                f"inventory record {index} "
                f"({item.get('source', '<no source>')!r}) has no {field!r}; "
                "refusing to sum a field that does not exist -- a missing "
                "field must not read as a zero count"
            )
        total += int(item[field])
    return total


def binary_cache_key(path: Path) -> str | None:
    try:
        info = path.stat()
    except OSError:
        return None
    return f"{info.st_size}:{info.st_mtime_ns}"


def load_catalog_cache(path: Path) -> dict[str, Any]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    if not isinstance(payload, dict) or payload.get("version") != CATALOG_CACHE_VERSION:
        return {}
    entries = payload.get("entries")
    return entries if isinstance(entries, dict) else {}


def store_catalog_cache(path: Path, entries: dict[str, Any]) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            json.dumps(
                {"version": CATALOG_CACHE_VERSION, "entries": entries},
                sort_keys=True,
            ),
            encoding="utf-8",
        )
    except OSError:
        # The cache is an optimization only; losing it costs time, not
        # correctness, so a read-only or full filesystem must not abort the run.
        pass


def run_catalog_seed(
    root: Path,
    specs: list[TestSpec],
    path: Path | None,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Probe outcomes republished by the test runner, in cache-entry shape.

    Returns ``(entries, report)``. ``entries`` maps ``spec.source`` onto the
    same ``{"key": ..., "result": ...}`` record ``load_catalog_cache``
    produces, so the caller can merge it into the cache dict and let the
    existing validation decide. ``report`` is the provenance this run should
    record: never a silent optimisation.

    See ``RUN_CATALOG_ENV`` for why this is a seed and not an authority. Every
    refusal below returns the binary to the ordinary probe path.

    The ``key`` written here is the CATALOG'S claim about the binary's size and
    mtime, not a fresh stat. That is deliberate: the caller re-stats and
    compares, so an entry that disagrees with the binary on disk is rejected by
    the same code that rejects a stale disk-cache entry. Stating the claim and
    checking it elsewhere is what makes the check a check.
    """
    # Recorded relative to the root whenever it is inside it. The tracked
    # artifact must not carry a developer's home directory or a CI runner's
    # workspace path: those differ per host, so an absolute path here would
    # make the document differ per host for a reason that says nothing about
    # the suite. Same rule `redact_absolute_paths` applies elsewhere.
    display_path: str | None = None
    if path is not None:
        try:
            display_path = path.relative_to(root).as_posix()
        except ValueError:
            display_path = redact_absolute_paths(path.as_posix())
    report: dict[str, Any] = {
        "path": display_path,
        "used": False,
        "reason": "",
        "importedBinaries": 0,
    }
    if path is None:
        report["reason"] = f"no {RUN_CATALOG_ENV} set"
        return {}, report
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except OSError as exc:
        report["reason"] = f"could not read {display_path}: {exc}"
        return {}, report
    except ValueError as exc:
        report["reason"] = f"{display_path} is not valid JSON: {exc}"
        return {}, report
    if not isinstance(document, Mapping):
        report["reason"] = f"{display_path} is not a JSON object"
        return {}, report
    detail_version = document.get("caseDetailVersion")
    if detail_version != RUN_CATALOG_CASE_DETAIL_VERSION:
        report["reason"] = (
            f"{display_path} carries caseDetailVersion {detail_version!r}; this "
            f"reader understands {RUN_CATALOG_CASE_DETAIL_VERSION}"
        )
        return {}, report
    recorded_root = document.get("projectRoot")
    # `bodyHash` bakes the source file's ABSOLUTE path into the hashed body
    # (campaign defect #52), so a catalog from another checkout describes
    # different hashes for the same cases. The size/mtime check below would
    # almost certainly reject it anyway; rejecting it HERE means the log says
    # which of the two things went wrong.
    if recorded_root != str(root):
        report["reason"] = (
            f"{display_path} was written under project root {recorded_root!r}, "
            f"this run is under {str(root)!r}"
        )
        return {}, report
    binaries = document.get("binaries")
    if not isinstance(binaries, Mapping):
        report["reason"] = f"{display_path} carries no `binaries` object"
        return {}, report

    # stem -> source, refusing ambiguity rather than picking one. Two specs
    # naming the same binary would make the import a coin flip, and a coin
    # flip that lands on the wrong source is a case count attributed to the
    # wrong file -- silently, and with the right total.
    by_stem: dict[str, str | None] = {}
    # Test-Binary-Grouping M2: a group binary carries several sources; each
    # member takes the rows its own file declared (``member_catalog``).
    by_group: dict[str, list[str]] = {}
    for spec in specs:
        if spec.language != "nim" or not spec.binary:
            continue
        host = hosting_binary(root, spec)
        stem = Path(host).stem
        if host != spec.binary:
            by_group.setdefault(stem, []).append(spec.source)
            continue
        by_stem[stem] = None if stem in by_stem else spec.source

    entries: dict[str, Any] = {}
    for stem, node in binaries.items():
        members = by_group.get(stem)
        source = by_stem.get(stem)
        if (source is None and not members) or not isinstance(node, Mapping):
            continue
        cases = node.get("cases")
        size = node.get("size")
        mtime_ns = node.get("mtimeNs")
        # No rider means the runner found the binary opaque, or wrote this
        # document before the rider existed, or could not stat it. All three
        # are "no information", and all three are answered by probing.
        if (
            not node.get("protocol")
            or not isinstance(cases, list)
            or not isinstance(size, int)
            or not isinstance(mtime_ns, int)
        ):
            continue
        rows: list[dict[str, Any]] = []
        malformed = False
        for entry in cases:
            if not isinstance(entry, Mapping):
                malformed = True
                break
            # Same projection `probe_binary_catalog` applies to a live probe,
            # applied to the same rows. `entry.get` -- not `entry[...]` -- so
            # an absent key stays `None` on both paths rather than raising on
            # one of them.
            rows.append({field: entry.get(field) for field in CATALOG_CASE_FIELDS})
        if malformed:
            continue
        outcome = {"status": "ok", "cases": rows}
        for owner in members or [source]:
            entries[owner] = {
                "key": f"{size}:{mtime_ns}",
                "result": member_catalog(outcome, owner) if members else outcome,
            }
    report["used"] = True
    report["importedBinaries"] = len(entries)
    return entries, report


def specs_digest(specs: list[TestSpec]) -> str:
    """Identity of the spec set a catalog index was built for.

    Part of the memo key. Without it, ``catalog_index`` returns whatever
    the FIRST caller in the process asked for: a one-spec probe (the
    missing-binary regression test) would satisfy a later full-tree call,
    every real source would degrade to ``missing-binary``, and the whole
    inventory would silently revert to the static scan the binary-as-
    authority rework exists to replace.
    """
    digest = hashlib.sha256()
    for spec in specs:
        digest.update(spec.source.encode("utf-8"))
        digest.update(b"\0")
        digest.update((spec.binary or "").encode("utf-8"))
        digest.update(b"\0")
        digest.update((spec.group or "").encode("utf-8"))
        digest.update(b"\0")
        digest.update((spec.language or "").encode("utf-8"))
        digest.update(b"\0\0")
    return digest.hexdigest()


_CATALOG_INDEX_MEMO: dict[tuple[str, str, int, int, bool, str], dict[str, Any]] = {}

# Provenance of the most recent `catalog_index` call, for the inventory
# document to record. A reused probe that says nothing about being reused is
# indistinguishable from a probe that ran, which is how "this is cheaper now"
# becomes unfalsifiable.
_LAST_RUN_CATALOG_REPORT: dict[str, Any] = {
    "path": None,
    "used": False,
    "reason": "catalog_index has not run",
    "importedBinaries": 0,
}
_RUN_CATALOG_REPORT_MEMO: dict[tuple[str, str, int, int, bool, str], dict[str, Any]] = {}


def configured_run_catalog(root: Path) -> Path | None:
    """The run catalog `scripts/run_tests.sh` published, if any."""
    raw = os.environ.get(RUN_CATALOG_ENV, "").strip()
    if not raw:
        return None
    candidate = Path(raw)
    return candidate if candidate.is_absolute() else root / candidate


def catalog_index(
    root: Path,
    specs: list[TestSpec],
    timeout_seconds: int = CATALOG_PROBE_TIMEOUT_SECONDS,
    workers: int = CATALOG_PROBE_WORKERS,
    use_cache: bool = True,
    retry_timeout_seconds: int = CATALOG_PROBE_RETRY_TIMEOUT_SECONDS,
) -> dict[str, dict[str, Any]]:
    """Probe every built test binary, memoized per process and cached on disk.

    Probing 1200+ binaries costs a few minutes of wall time on a cold cache
    (a handful of ``recipes/packages/source/*`` binaries run heavy module-init
    work before argv parsing; one takes almost four minutes on its own). The
    on-disk cache is keyed by each binary's size and mtime, so a rebuild
    re-probes exactly the binaries that changed and nothing else.

    Three properties this function is required to hold:

    * **Only successful probes are cached.** A cached failure is a lie about
      the tree that survives the condition that produced it.
    * **Environmental failures are retried serially** with a longer budget
      before being believed, because a contended parallel pass is the
      dominant cause of them.
    * **A surviving environmental failure aborts** via
      ``CatalogEnvironmentError``. Degrading to a static count would encode
      host load as a coverage fact.

    The probe runs each binary with ``cwd`` set to a scratch directory, never
    the repo root: test binaries have been observed dropping stray files
    (``test_kglobalaccel_source_linkerArgs.txt``) into their working
    directory, and ``source_fingerprint`` hashes untracked files, so probing
    in-tree let the measurement change the fingerprint it was recording.
    """
    global _LAST_RUN_CATALOG_REPORT
    run_catalog = configured_run_catalog(root) if use_cache else None
    memo_key = (
        str(root),
        specs_digest(specs),
        timeout_seconds,
        workers,
        use_cache,
        "" if run_catalog is None else str(run_catalog),
    )
    memoized = _CATALOG_INDEX_MEMO.get(memo_key)
    if memoized is not None:
        # The provenance is memoized with the result, not recomputed and not
        # left behind. A second call that returned the first call's index
        # while `_LAST_RUN_CATALOG_REPORT` still described some third call
        # would put a true index next to a false account of where it came
        # from, which is worse than having no account at all.
        _LAST_RUN_CATALOG_REPORT = _RUN_CATALOG_REPORT_MEMO[memo_key]
        return memoized

    cache_path = root / CATALOG_CACHE_PATH
    cached = load_catalog_cache(cache_path) if use_cache else {}
    # The seed is merged over the disk cache, not under it: both are validated
    # against the binary's current size and mtime by the identical gate below,
    # so neither can be stale, and the runner's copy is the one taken THIS
    # run. `--no-cache` suppresses both -- it means "do not reuse a probe
    # result", and a republished probe result is a probe result.
    seeded, run_catalog_report = (
        run_catalog_seed(root, specs, run_catalog) if use_cache else ({}, {
            "path": None,
            "used": False,
            "reason": "catalog cache disabled for this call",
            "importedBinaries": 0,
        })
    )
    _LAST_RUN_CATALOG_REPORT = run_catalog_report
    _RUN_CATALOG_REPORT_MEMO[memo_key] = run_catalog_report
    if seeded:
        cached = {**cached, **seeded}
    env = catalog_probe_env()

    results: dict[str, dict[str, Any]] = {}
    pending: list[tuple[str, Path]] = []
    for spec in specs:
        if spec.language != "nim" or not spec.binary:
            continue
        # Test-Binary-Grouping M2: the binary that carries this source's
        # cases, which for a grouped source is its group's.
        binary_path = root / hosting_binary(root, spec)
        key = binary_cache_key(binary_path)
        if key is None:
            results[spec.source] = {
                "status": "missing-binary",
                "detail": PROBE_DETAIL_MISSING_BINARY,
            }
            continue
        # A binary older than its source is not evidence about the source.
        # It enumerates whatever it was built from, which is by definition
        # not what is on disk now, and it does so CONFIDENTLY -- exit 0, a
        # well-formed catalog, nothing anywhere saying the answer is about a
        # different file. That is how `5688d28e` reached `dev`: two cases
        # were added to `test_library_macro.nim`, the binary was 18 hours
        # older, it reported 8 where the source had 10, and the pinned total
        # agreed with the stale count. Only the independent static scan of
        # the SOURCE saw the other two.
        #
        # Note what `binary_cache_key` does and does not cover: it keys the
        # CATALOG CACHE on the binary's own `size:mtime`, so a REBUILT binary
        # correctly invalidates. It says nothing about the binary's age
        # relative to its source, so a never-rebuilt binary and its pin agree
        # with each other indefinitely.
        staleness = binary_staleness(root / spec.source, binary_path)
        if staleness is not None:
            results[spec.source] = staleness
            continue
        entry = cached.get(spec.source)
        if (
            use_cache
            and isinstance(entry, dict)
            and entry.get("key") == key
            and isinstance(entry.get("result"), dict)
            # Defence in depth behind ``store_catalog_cache``: even a cache
            # written by an older or hand-edited version cannot replay a
            # failure. Only an ``ok`` entry is ever reused.
            and entry["result"].get("status") == "ok"
        ):
            results[spec.source] = entry["result"]
            continue
        pending.append((spec.source, binary_path))

    by_source_all = {spec.source: spec for spec in specs}
    with tempfile.TemporaryDirectory(prefix="repro-catalog-probe-") as scratch:
        probe_cwd = Path(scratch)
        if pending:
            from concurrent.futures import ThreadPoolExecutor

            # One probe per BINARY: a group binary carries up to fifty
            # sources, and each takes its own rows from the one catalog.
            unique_binaries = sorted({binary_path for _, binary_path in pending})

            def run_one(binary_path: Path) -> tuple[Path, dict[str, Any]]:
                return binary_path, probe_binary_catalog(
                    binary_path, probe_cwd, env, timeout_seconds
                )

            probed: dict[Path, dict[str, Any]] = {}
            with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
                for binary_path, outcome in pool.map(run_one, unique_binaries):
                    probed[binary_path] = outcome
            for source, binary_path in pending:
                outcome = probed[binary_path]
                spec = by_source_all[source]
                results[source] = (
                    member_catalog(outcome, source)
                    if hosting_binary(root, spec) != spec.binary
                    else outcome
                )

        # Serial retry pass. Environmental failures are the ones the
        # parallel pass itself can manufacture, so they are re-measured
        # with the pool drained and a longer budget before being believed.
        retried: dict[str, dict[str, Any]] = {}
        by_source = {spec.source: spec for spec in specs}
        for source in sorted(results):
            outcome = results[source]
            if outcome.get("status") not in ENVIRONMENTAL_QUARANTINE_REASONS:
                continue
            spec = by_source.get(source)
            if spec is None or not spec.binary:
                continue
            print(
                "reprobuild_suite_inventory: re-probing "
                f"{source} serially after an environmental failure "
                f"({outcome.get('status')}); budget {retry_timeout_seconds}s",
                file=sys.stderr,
            )
            host = hosting_binary(root, spec)
            second = probe_binary_catalog(
                root / host, probe_cwd, env, retry_timeout_seconds
            )
            if host != spec.binary:
                second = member_catalog(second, source)
            results[source] = second
            retried[source] = second

    surviving = {
        source: outcome
        for source, outcome in retried.items()
        if outcome.get("status") in ENVIRONMENTAL_QUARANTINE_REASONS
    }
    if surviving:
        details = "; ".join(
            f"{source}: {outcome.get('status')} "
            f"({probe_outcome_summary(outcome)})"
            for source, outcome in sorted(surviving.items())
        )
        raise CatalogEnvironmentError(
            f"{len(surviving)} test binaries failed --list-json for "
            "environmental reasons on both the parallel and the serial "
            f"retry pass (retry budget {retry_timeout_seconds}s): {details}. "
            "These are facts about this host, not about the suite, so the "
            "inventory refuses to record them as quarantined coverage. "
            "Re-run on an idle host inside the nix dev shell "
            "(`direnv exec .`)."
        )

    if use_cache:
        refreshed = dict(cached)
        for spec in specs:
            if spec.language != "nim" or not spec.binary:
                continue
            outcome = results.get(spec.source)
            key = binary_cache_key(root / hosting_binary(root, spec))
            if outcome is None or key is None:
                continue
            # NEVER cache a non-ok probe. A cached `timeout` replays a
            # busy afternoon into every future run on the machine, and
            # there is no way to tell from the cache entry that it was
            # ever transient. A stale POSITIVE cannot happen: the key is
            # the binary's size and mtime.
            if outcome.get("status") != "ok":
                refreshed.pop(spec.source, None)
                continue
            refreshed[spec.source] = {"key": key, "result": outcome}
        store_catalog_cache(cache_path, refreshed)

    results = classify_member_outcomes(root, specs, results)
    _CATALOG_INDEX_MEMO[memo_key] = results
    return results


def nim_next_token(tokens: list[NimToken], position: int) -> int | None:
    position += 1
    while position < len(tokens) and tokens[position].kind == "newline":
        position += 1
    return position if position < len(tokens) else None


def nim_module_key(tokens: list[NimToken]) -> str:
    """Normalize one explicit Nim module path without guessing resolution."""

    parts: list[str] = []
    for token in tokens:
        name = nim_identifier_value(token)
        if name is not None:
            parts.append(nim_name_key(name))
        elif token.value in {".", "/"}:
            parts.append(token.value)
    result = "".join(parts)
    while result.startswith("./"):
        result = result[2:]
    return result


def nim_runtime_api_modules() -> dict[str, dict[str, NimRuntimeCompilerApi]]:
    result: dict[str, dict[str, NimRuntimeCompilerApi]] = {}
    for module, names in NIM_RUNTIME_COMPILER_API_MODULES.items():
        result[nim_module_key(nim_tokens(module))] = {
            nim_name_key(name): NimRuntimeCompilerApi(module, name, pattern)
            for name, pattern in names.items()
        }
    return result


def nim_split_import_items(tokens: list[NimToken]) -> list[list[NimToken]]:
    """Split a comma-separated import list while preserving bracket groups."""

    items: list[list[NimToken]] = []
    current: list[NimToken] = []
    stack: list[str] = []
    for token in tokens:
        if token.value in NIM_DELIMITERS:
            stack.append(NIM_DELIMITERS[token.value])
        elif token.value in NIM_CLOSING_DELIMITERS:
            if stack and stack[-1] == token.value:
                stack.pop()
        if token.value == "," and not stack:
            if current:
                items.append(current)
            current = []
        else:
            current.append(token)
    if current:
        items.append(current)
    return items


def nim_first_identifier(tokens: list[NimToken], start: int) -> tuple[int, str] | None:
    cursor = start
    while cursor < len(tokens):
        name = nim_identifier_value(tokens[cursor])
        if name is not None:
            return cursor, name
        if tokens[cursor].kind != "newline" and tokens[cursor].value not in {"*", "`"}:
            return None
        cursor += 1
    return None


def nim_runtime_compiler_bindings(
    tokens: list[NimToken], depths: list[int]
) -> tuple[
    dict[str, NimRuntimeCompilerApi],
    dict[str, dict[str, NimRuntimeCompilerApi]],
]:
    """Resolve only explicit imports of authoritative compiler-owning modules.

    Local bindings and selective imports from unrelated modules are treated as
    shadows for the whole file. This intentionally prefers a false negative to
    classifying a same-named local helper or third-party API as Reprobuild's
    compiler entry point.
    """

    modules = nim_runtime_api_modules()
    unqualified: dict[str, NimRuntimeCompilerApi] = {}
    qualifiers: dict[str, dict[str, NimRuntimeCompilerApi]] = {}
    ambiguous_unqualified: set[str] = set()
    ambiguous_qualifiers: set[str] = set()
    body_colons: set[int] = set()

    for position, token in enumerate(tokens):
        if depths[position] != 0 or token.kind == "newline":
            continue
        if token.value == ":":
            previous = nim_previous_token(tokens, position)
            if previous is not None:
                head = previous
                while head > 0 and not nim_statement_start(
                    tokens, depths, head, body_colons
                ):
                    head -= 1
                identifier = nim_identifier_value(tokens[head])
                if (
                    identifier is not None
                    and nim_name_key(identifier) in NIM_INLINE_BLOCK_KEYWORDS
                ):
                    body_colons.add(position)
            continue
        if not nim_statement_start(tokens, depths, position, body_colons):
            continue

        if nim_identifier_matches(token, "import"):
            end = nim_statement_end(tokens, depths, position)
            statement = [
                item
                for item in tokens[position + 1 : end]
                if item.kind != "newline"
            ]
            for item in nim_split_import_items(statement):
                alias_position = next(
                    (
                        index
                        for index, candidate in enumerate(item)
                        if nim_identifier_matches(candidate, "as")
                    ),
                    None,
                )
                except_position = next(
                    (
                        index
                        for index, candidate in enumerate(item)
                        if nim_identifier_matches(candidate, "except")
                    ),
                    None,
                )
                module_end = min(
                    index
                    for index in [
                        alias_position if alias_position is not None else len(item),
                        except_position if except_position is not None else len(item),
                    ]
                )
                module_key = nim_module_key(item[:module_end])
                module_apis = modules.get(module_key)
                alias = (
                    nim_identifier_value(item[alias_position + 1])
                    if alias_position is not None
                    and alias_position + 1 < len(item)
                    else None
                )
                default_qualifier = next(
                    (
                        nim_identifier_value(candidate)
                        for candidate in reversed(item[:module_end])
                        if nim_identifier_value(candidate) is not None
                    ),
                    None,
                )
                qualifier = alias or default_qualifier
                if module_apis is None:
                    if alias is not None:
                        ambiguous_qualifiers.add(nim_name_key(alias))
                    continue
                if qualifier is not None:
                    qualifiers[nim_name_key(qualifier)] = module_apis
                # An aliased module is deliberately accepted only through its
                # qualifier. That is the unambiguous spelling the alias exists
                # to provide.
                if alias is not None:
                    continue
                excluded = {
                    nim_name_key(name)
                    for candidate in (
                        item[except_position + 1 :]
                        if except_position is not None
                        else []
                    )
                    if (name := nim_identifier_value(candidate)) is not None
                }
                for name, api in module_apis.items():
                    if name not in excluded:
                        unqualified[name] = api

        elif nim_identifier_matches(token, "from"):
            end = nim_statement_end(tokens, depths, position)
            statement = [
                item
                for item in tokens[position + 1 : end]
                if item.kind != "newline"
            ]
            import_position = next(
                (
                    index
                    for index, candidate in enumerate(statement)
                    if nim_identifier_matches(candidate, "import")
                ),
                None,
            )
            if import_position is None:
                continue
            module_key = nim_module_key(statement[:import_position])
            module_apis = modules.get(module_key)
            for member in nim_split_import_items(statement[import_position + 1 :]):
                if not member:
                    continue
                source_name = nim_identifier_value(member[0])
                if source_name is None:
                    continue
                alias = None
                if (
                    len(member) >= 3
                    and nim_identifier_matches(member[1], "as")
                ):
                    alias = nim_identifier_value(member[2])
                bound_name = alias or source_name
                source_key = nim_name_key(source_name)
                bound_key = nim_name_key(bound_name)
                if module_apis is not None and source_key in module_apis:
                    unqualified[bound_key] = module_apis[source_key]
                elif source_key in {
                    name
                    for apis in modules.values()
                    for name in apis
                }:
                    ambiguous_unqualified.add(bound_key)

    local_bindings: set[str] = set()
    for position, token in enumerate(tokens):
        identifier = nim_identifier_value(token)
        if (
            identifier is None
            or nim_name_key(identifier) not in NIM_BINDING_KEYWORDS
        ):
            continue
        found = nim_first_identifier(tokens, position + 1)
        if found is not None:
            local_bindings.add(nim_name_key(found[1]))

    for name in local_bindings | ambiguous_unqualified:
        unqualified.pop(name, None)
    for name in local_bindings | ambiguous_qualifiers:
        qualifiers.pop(name, None)
    return unqualified, qualifiers


def nim_callable_declarations(
    tokens: list[NimToken], depths: list[int]
) -> list[NimCallable]:
    """Find local callable bodies needed for conservative reachability."""

    callables: list[NimCallable] = []
    callable_keywords = {"proc", "func", "template", "macro", "method", "iterator"}
    for position, token in enumerate(tokens):
        identifier = nim_identifier_value(token)
        if identifier is None or nim_name_key(identifier) not in callable_keywords:
            continue
        previous = nim_previous_token(tokens, position)
        if (
            previous is not None
            and tokens[previous].line == token.line
            and tokens[previous].value not in {":", ";"}
        ):
            continue
        found = nim_first_identifier(tokens, position + 1)
        if found is None:
            continue
        _, name = found
        base_depth = depths[position]
        body_marker: int | None = None
        cursor = found[0] + 1
        while cursor < len(tokens):
            candidate = tokens[cursor]
            if (
                candidate.kind == "operator"
                and candidate.value == "="
                and depths[cursor] == base_depth
            ):
                body_marker = cursor
                break
            if (
                candidate.kind == "newline"
                and depths[cursor] == base_depth
                and candidate.line > token.line + 8
            ):
                break
            cursor += 1
        if body_marker is None:
            continue
        body_start = nim_next_token(tokens, body_marker)
        if body_start is None:
            continue
        end = len(tokens)
        for candidate_position in range(body_start + 1, len(tokens)):
            candidate = tokens[candidate_position]
            if (
                candidate.line > tokens[body_start].line
                and candidate.column <= token.column
                and depths[candidate_position] == base_depth
                and candidate.kind != "newline"
            ):
                end = candidate_position
                break
        callables.append(
            NimCallable(
                name=name,
                declaration_start=position,
                body_start=body_start,
                end=end,
            )
        )
    return callables


def nim_non_runtime_ranges(
    tokens: list[NimToken], depths: list[int]
) -> list[tuple[int, int]]:
    """Find explicit compile-time or lexically dead blocks."""

    ranges: list[tuple[int, int]] = []
    for position, token in enumerate(tokens):
        is_static = nim_identifier_matches(token, "static")
        is_false_when = False
        if nim_identifier_matches(token, "when"):
            value_position = nim_next_token(tokens, position)
            is_false_when = (
                value_position is not None
                and nim_identifier_matches(tokens[value_position], "false")
            )
        if not (is_static or is_false_when):
            continue
        base_depth = depths[position]
        colon: int | None = None
        cursor = position + 1
        while cursor < len(tokens):
            if tokens[cursor].value == ":" and depths[cursor] == base_depth:
                colon = cursor
                break
            if (
                tokens[cursor].kind == "newline"
                and depths[cursor] == base_depth
                and tokens[cursor].line > token.line
            ):
                break
            cursor += 1
        if colon is None:
            continue
        body_start = nim_next_token(tokens, colon)
        if body_start is None:
            continue
        end = len(tokens)
        for candidate_position in range(body_start + 1, len(tokens)):
            candidate = tokens[candidate_position]
            if (
                candidate.line > tokens[body_start].line
                and candidate.column <= token.column
                and depths[candidate_position] == base_depth
                and candidate.kind != "newline"
            ):
                end = candidate_position
                break
        ranges.append((body_start, end))
    return ranges


def nim_token_is_call(tokens: list[NimToken], name_position: int) -> bool:
    next_position = nim_next_token(tokens, name_position)
    return (
        next_position is not None
        and tokens[next_position].value == "("
    )


def nim_enclosing_callable(
    callables: list[NimCallable], position: int
) -> NimCallable | None:
    candidates = [
        callable
        for callable in callables
        if callable.body_start <= position < callable.end
    ]
    return max(candidates, key=lambda callable: callable.body_start) if candidates else None


def nim_runtime_compiler_api_invocations(
    path: str, text: str
) -> list[dict[str, Any]]:
    """Find reachable calls through known Reprobuild compilation APIs.

    This is intentionally a static lexical/call-closure detector, not a Nim
    semantic proof. It recognizes exact trusted imports and follows ordinary
    local callable wrappers. Dynamic dispatch, include/re-export bindings,
    function-value data flow, and calls assembled by macros remain outside its
    scope and are stated as limitations in the generated report.
    """

    if not path.endswith(".nim"):
        return []
    tokens = nim_tokens(text)
    depths = nim_outer_depths(tokens)
    unqualified, qualifiers = nim_runtime_compiler_bindings(tokens, depths)
    if not unqualified and not qualifiers:
        return []

    callables = nim_callable_declarations(tokens, depths)
    excluded_ranges = nim_non_runtime_ranges(tokens, depths)

    def excluded(position: int) -> bool:
        return any(start <= position < end for start, end in excluded_ranges)

    local_names = {
        nim_name_key(callable.name)
        for callable in callables
    }
    roots: set[str] = set()
    edges: dict[str, set[str]] = {
        name: set()
        for name in local_names
    }
    for position, token in enumerate(tokens):
        name = nim_identifier_value(token)
        if name is None or nim_name_key(name) not in local_names:
            continue
        if not nim_token_is_call(tokens, position) or excluded(position):
            continue
        # Do not mistake ``proc wrapper(...) =`` for an invocation.
        if any(
            callable.declaration_start < position < callable.body_start
            for callable in callables
            if nim_name_key(callable.name) == nim_name_key(name)
        ):
            continue
        owner = nim_enclosing_callable(callables, position)
        if owner is None:
            roots.add(nim_name_key(name))
        else:
            edges.setdefault(nim_name_key(owner.name), set()).add(
                nim_name_key(name)
            )

    reachable = set(roots)
    pending = list(roots)
    while pending:
        caller = pending.pop()
        for callee in edges.get(caller, set()):
            if callee not in reachable:
                reachable.add(callee)
                pending.append(callee)

    source_lines = text.splitlines()
    matches: list[dict[str, Any]] = []
    for position, token in enumerate(tokens):
        if excluded(position):
            continue
        api: NimRuntimeCompilerApi | None = None
        name_position = position
        name = nim_identifier_value(token)
        if name is not None:
            api = unqualified.get(nim_name_key(name))
        if api is None and position + 2 < len(tokens):
            qualifier = nim_identifier_value(token)
            member = nim_identifier_value(tokens[position + 2])
            if (
                qualifier is not None
                and tokens[position + 1].value == "."
                and member is not None
            ):
                api = qualifiers.get(nim_name_key(qualifier), {}).get(
                    nim_name_key(member)
                )
                name_position = position + 2
        if api is None or not nim_token_is_call(tokens, name_position):
            continue
        owner = nim_enclosing_callable(callables, position)
        if owner is not None and nim_name_key(owner.name) not in reachable:
            continue
        line = tokens[name_position].line
        matches.append(
            {
                "path": path,
                "line": line,
                "patterns": [api.pattern],
                "snippet": (
                    source_lines[line - 1].strip()[:220]
                    if 0 < line <= len(source_lines)
                    else api.name
                ),
                "directExecutionLine": owner is None,
                "assignedCommandVariable": "",
                "commandVariableExecuted": False,
                "executedVariables": [],
                "runtimeCompilerApi": api.name,
                "runtimeCompilerApiModule": api.module,
                "enclosingCallable": owner.name if owner is not None else "",
                "callableReachable": owner is None or (
                    nim_name_key(owner.name) in reachable
                ),
            }
        )
    return matches


def compiler_reference_code(text: str) -> str:
    """Code references plus conservative interpolation-capable string refs.

    Plain quoted path/argument names are not variable reads. Braced strings
    can contain real Nim strformat expressions (fmt"{compiler}", &"...",
    or an imported formatting macro). Retain their reference text rather than
    pretending a code-only lexer parses arbitrary macro interpolation. This
    deliberately preserves conservative detection for literal braces too.
    Compiler-pattern matching still consumes the original command strings.
    """
    braced_strings = [
        token.value
        for token in nim_tokens(text)
        if token.kind == "string" and "{" in token.value and "}" in token.value
    ]
    return nim_code_only(text) + "\n" + "\n".join(braced_strings)


def executor_command_expression(expression: str, executor: str) -> str:
    """Keep command-bearing arguments of known std/osproc executors.

    Environment/options/working-directory values are not executable argv.
    Unknown wrappers remain conservative. In particular, execCmdEx's input
    stays visible: a shell can execute compiler commands supplied on stdin.
    Mask by lexer positions so existing raw command patterns and line numbers
    retain their exact spelling, including interpolation and multiline text.
    """
    ignored_positions = {
        "startProcess": {1, 3, 4},
        "execProcess": {1, 3, 4},
        "execCmdEx": {1, 2, 3},
        "execCmd": set(),
    }
    if executor not in ignored_positions:
        return expression
    tokens = nim_tokens(expression)
    opening = next((i for i, token in enumerate(tokens) if token.value == "("), None)
    if opening is None:
        return expression
    lines = expression.splitlines(keepends=True)
    starts = [0]
    for line in lines:
        starts.append(starts[-1] + len(line))

    def offset(token: NimToken) -> int:
        index = starts[token.line - 1]
        column = 0
        while index < len(expression) and column < token.column:
            column = ((column // 8 + 1) * 8 if expression[index] == "\t"
                      else column + 1)
            index += 1
        return index

    masked = list(expression)
    depth = 0
    argument_start = opening + 1
    argument_index = 0
    for i in range(opening + 1, len(tokens)):
        token = tokens[i]
        if token.kind == "string":
            continue
        boundary = depth == 0 and token.value in {",", ")"}
        if boundary:
            argument = [item for item in tokens[argument_start:i]
                        if item.kind != "newline"]
            if argument:
                named = (len(argument) > 1 and argument[1].value == "=")
                ignored = (nim_name_key(argument[0].value) in {"env", "options", "workingdir"}
                           if named else argument_index in ignored_positions[executor])
                if ignored:
                    for position in range(offset(argument[0]), offset(token)):
                        if masked[position] != "\n":
                            masked[position] = " "
            if token.value == ")":
                break
            argument_start = i + 1
            argument_index += 1
        elif token.value in {"(", "[", "{"}:
            depth += 1
        elif token.value in {")", "]", "}"}:
            depth -= 1
    return "".join(masked)


def compiler_invocations(path: str, text: str) -> list[dict[str, Any]]:
    lines = text.splitlines()
    assignment_blocks: dict[str, tuple[int, int, str]] = {}
    assignment_at_line: dict[int, str] = {}
    assignment_starts: list[tuple[int, int, str]] = []
    for line_idx, line in enumerate(lines):
        assigned = re.match(
            r"^(\s*)(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=", line
        )
        if assigned:
            assignment_starts.append(
                (line_idx, len(assigned.group(1).expandtabs(8)), assigned.group(2))
            )
    for position, (start, indent, name) in enumerate(assignment_starts):
        end = len(lines)
        for candidate in range(start + 1, len(lines)):
            stripped = lines[candidate].strip()
            if not stripped or stripped.startswith("#"):
                continue
            candidate_indent = len(lines[candidate]) - len(lines[candidate].lstrip())
            if candidate_indent <= indent:
                end = candidate
                break
        # A later assignment nested inside this expression is not a boundary;
        # the indentation scan above owns the exact expression span.
        block = "\n".join(lines[start:end])
        assignment_blocks[name] = (start, end, block)
        for owned_line in range(start, end):
            assignment_at_line.setdefault(owned_line, name)

    assignment_names = set(assignment_blocks)
    dependencies: dict[str, set[str]] = {}
    for name, (_, _, block) in assignment_blocks.items():
        # A quoted path component or comment is not a variable reference.
        # Keep raw command strings for COMPILER_PATTERNS below; only this
        # reference graph ignores ordinary literal/comment text and retains
        # braced formatter strings conservatively.
        block_code = compiler_reference_code(block)
        dependencies[name] = {
            candidate
            for candidate in assignment_names
            if candidate != name
            and re.search(r"\b" + re.escape(candidate) + r"\b", block_code)
        }

    executed_vars: set[str] = set()
    executor_command_lines: dict[int, list[str]] = {}
    for line_idx, line in enumerate(lines):
        # Include nested calls too: a compiler spawned while constructing an
        # environment is still a real spawn, unlike passive environment data.
        for executor in EXECUTOR_PATTERN.finditer(line):
            expression = line[executor.start() :]
            balance = expression.count("(") - expression.count(")")
            cursor = line_idx + 1
            while balance > 0 and cursor < len(lines):
                expression += "\n" + lines[cursor]
                balance += lines[cursor].count("(") - lines[cursor].count(")")
                cursor += 1
            command = executor_command_expression(expression, executor.group(1))
            for offset, command_line in enumerate(command.splitlines()):
                executor_command_lines.setdefault(line_idx + offset + 1, []).append(command_line)
            expression_code = compiler_reference_code(command)
            executed_vars.update(
                name
                for name in assignment_names
                if re.search(r"\b" + re.escape(name) + r"\b", expression_code)
            )

    flows_to_executor: dict[str, bool] = {}

    def reaches_executor(name: str, visiting: set[str] | None = None) -> bool:
        if name in flows_to_executor:
            return flows_to_executor[name]
        if name in executed_vars:
            flows_to_executor[name] = True
            return True
        visiting = set() if visiting is None else visiting
        if name in visiting:
            return False
        visiting.add(name)
        dependants = {
            candidate
            for candidate, refs in dependencies.items()
            if name in refs
        }
        result = any(reaches_executor(candidate, visiting) for candidate in dependants)
        visiting.remove(name)
        flows_to_executor[name] = result
        return result

    matches: list[dict[str, Any]] = []

    for idx, line in enumerate(lines, start=1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or stripped.startswith("##"):
            continue
        pattern_names = [name for name, pat in COMPILER_PATTERNS if pat.search(stripped)]
        if not pattern_names:
            continue
        assignment_name = assignment_at_line.get(idx - 1, "")
        assignment_text = (
            assignment_blocks[assignment_name][2] if assignment_name else stripped
        )
        # A shell preflight that merely verifies compilers are installed is not
        # a runtime compilation. Keep the inventory about materialized test
        # artifacts, not PATH capability checks such as
        # `for tool in nim gcc ...; command -v "$tool"`.
        if (
            re.search(r"\bfor\s+\w+\s+in\b", stripped)
            and "command -v" in assignment_text
        ):
            continue
        assigned_var = assignment_name
        # STRICTLY BEFORE the pattern line. This window answers "was an
        # executor call still open when this line began?", so the line's own
        # closing parens must not count. Including it made
        #
        #     let (output, code) = execCmdEx(
        #       "nim check --hints:off " & quoteShell(path))
        #
        # balance to zero and read as "not inside a call" — the compile was
        # matched and then dropped — while the same code with one more
        # argument on a third line was detected. Whether a call's closing
        # paren happens to land on the compiler line is not a fact about
        # whether a compiler ran.
        nearby_before = "\n".join(lines[max(0, idx - 4) : idx - 1])
        executor_matches = list(EXECUTOR_PATTERN.finditer(nearby_before))
        inside_multiline_executor = False
        if executor_matches:
            executor_context = nearby_before[executor_matches[-1].start() :]
            inside_multiline_executor = (
                executor_context.count("(") > executor_context.count(")")
            )
        # A COMPILER FRAGMENT ON A CONTINUATION LINE OF AN OPEN EXECUTOR CALL
        # IS EXECUTED. This used to require an argv-shaped token as well, which
        # made the whole branch reachable only by `execCmdEx(\n  "nim", "c",`
        # and not by the concatenation spelling this repository actually uses:
        #
        #     let (output, code) = execCmdEx(
        #       nimExe & " check --hints:off ..." &
        #       ...)
        #
        # Neither half of the old test could see that. The pattern line has no
        # executor token of its own, so the first arm fails; and the assignment
        # tracker never binds it to a variable, because `let (output, code) =`
        # destructures a tuple and the tracker only matches a single identifier
        # after `let`/`var`. The fragment was therefore matched and then
        # discarded. Three declared test sources hid a real `nim check` /
        # `nim c` spawn in exactly this shape.
        #
        # Being inside an unbalanced executor call is itself the evidence: the
        # line is an argument to something that runs a command, and the line
        # already matched a compiler pattern.
        direct_exec = bool(
            EXECUTOR_PATTERN.search(stripped)
            or inside_multiline_executor
        )
        if direct_exec and idx in executor_command_lines:
            direct_exec = any(
                pattern.search(command_line)
                for command_line in executor_command_lines[idx]
                for name, pattern in COMPILER_PATTERNS if name in pattern_names
            )
        matches.append(
            {
                "path": path,
                "line": idx,
                "patterns": pattern_names,
                "snippet": stripped[:220],
                "directExecutionLine": direct_exec,
                "assignedCommandVariable": assigned_var,
            }
        )

    for item in matches:
        assigned_var = item.get("assignedCommandVariable", "")
        item["commandVariableExecuted"] = bool(
            assigned_var and reaches_executor(assigned_var)
        )
        item["executedVariables"] = sorted(executed_vars)

    explicit_matches = [
        item
        for item in matches
        if item.get("directExecutionLine") or item.get("commandVariableExecuted")
    ]
    return sorted(
        explicit_matches + nim_runtime_compiler_api_invocations(path, text),
        key=lambda item: (item["line"], item["patterns"]),
    )


def classify(
    spec: TestSpec,
    text: str,
    compile_matches: list[dict[str, Any]],
    root: Path | None = None,
) -> tuple[str, str]:
    source = spec.source
    lower_path = source.lower()

    if (
        any(token in lower_path for token in PLATFORM_PATH_TOKENS)
        or spec.target_os != "soAny"
        or any(p.search(text) for p in PLATFORM_CONTENT_PATTERNS)
    ):
        return "platform/destructive", "platform path, target OS, VM, privileged, or host mutation signal"

    if source.startswith("tests/e2e/") or source.startswith("tests/integration/") or spec.requires_repro_binary:
        return "integration", "e2e/integration path or requires the repro binary"

    if compile_matches:
        return "graph-fixture", "test body compiles or links a helper/fixture artifact"

    if "fixture" in lower_path or "fixtures" in lower_path:
        return "graph-fixture", "fixture path or fixture-oriented test"

    if any(p.search(text) for p in INTEGRATION_CONTENT_PATTERNS):
        return "integration", "subprocess or repro CLI invocation in test body"

    # Everything above recognized this entry as something. What is left is NOT
    # automatically pure: it has to earn the label. `unclassified` is the
    # honest answer when the scan cannot show a test tolerates neighbours, and
    # it keeps the entry out of every consolidation group — which is the only
    # decision this class feeds.
    if root is None:
        return "unclassified", "purity not evaluated (no repository root supplied)"
    pure, reason = pure_unit_verdict(root, spec, text)
    if pure:
        return "pure unit", reason
    return "unclassified", reason


def local_dependency_shape(spec: TestSpec, text: str) -> list[str]:
    """Return the non-stdlib dependency roots relevant to consolidation.

    Consolidating tests with the same repository owner is only safe when their
    project dependencies also have the same shape. Standard-library imports do
    not affect that boundary. Relative imports within a library remain covered
    by the owner; cross-library and recipe imports are recorded explicitly.
    """
    if spec.language != "nim":
        return []
    import_text = "\n".join(
        match.group(1)
        for match in re.finditer(
            r"(?m)^\s*(?:import|from|include)\s+([^\n]+)", text
        )
    )
    roots = {
        match.group(1).split("/", 1)[0]
        for match in re.finditer(
            r"(?<![A-Za-z0-9_])((?:(?:repro|ct_test)_[A-Za-z0-9_]+|io_mon|nim_stackable_hooks)(?:/[A-Za-z0-9_./-]+)?)",
            import_text,
        )
    }
    for match in re.finditer(r"(?:\.\./)+libs/([^/\"']+)", import_text):
        roots.add(match.group(1))
    if re.search(r"(?:\.\./)+recipes/packages/source/", import_text):
        roots.add("recipes/packages/source")
    return sorted(roots)


def parse_graph_owned_artifacts(root: Path) -> list[dict[str, str]]:
    text = read_recipe_text(root)
    artifacts: list[dict[str, str]] = []
    block_re = re.compile(r"nim\.c\(\s*(.*?)\)\)", re.S)
    for block in block_re.finditer(text):
        body = block.group(1)
        action = re.search(r'actionId\s*=\s*"([^"]+)"', body)
        if not action:
            continue
        action_id = action.group(1)
        if not (
            action_id.startswith("reprobuild.test_helpers.")
            or action_id.startswith("reprobuild.test_fixtures.")
        ):
            continue
        source = re.search(r'source\s*=\s*"([^"]+)"', body)
        binary = re.search(r'binary\s*=\s*"([^"]+)"', body)
        artifacts.append(
            {
                "actionId": action_id,
                "source": source.group(1) if source else "dynamic",
                "output": binary.group(1) if binary else "dynamic",
                "kind": "test-helper" if ".test_helpers." in action_id else "test-fixture",
            }
        )
    artifacts.sort(key=lambda item: item["actionId"])
    return artifacts


def summarize_runner(summary_path: Path) -> dict[str, Any] | None:
    if not summary_path.exists():
        return None
    try:
        doc = json.loads(summary_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    tests = doc.get("tests", [])
    slowest = sorted(tests, key=lambda item: item.get("duration_ms", 0), reverse=True)[:20]
    protocol_aware = [t for t in tests if t.get("protocol_aware")]
    failed = [t for t in tests if t.get("status") == "FAIL"]
    # A case the runner could not START is a distinct outcome from a case
    # that ran and failed (repro_test_runner ``TestStatus.tsHarnessError``
    # / summary ``harness_errors``). Rolling it into ``failedTests`` here
    # would re-merge, in the consumer, the distinction the producer just
    # went to the trouble of making.
    harness_errors = [t for t in tests if t.get("status") == "ERROR"]
    other = [
        t for t in tests
        if t.get("status") not in ("PASS", "SKIP", "FAIL", "ERROR")
    ]
    # EVERY case must be nameable from this artifact alone. The whole
    # point of a machine-readable summary is that a gate does not have to
    # grep a console log to learn which case it is looking at; an entry
    # with no ``name`` silently pushes verification back to log-grepping,
    # which is how a "zero skips" conclusion once survived three runs
    # that each carried 176 skips. Surfaced as data rather than raised so
    # that inspecting a damaged artifact stays possible.
    unnamed = [
        t for t in tests
        if not isinstance(t.get("name"), str) or not t.get("name").strip()
    ]
    # A skip is a claim that a case SHOULD NOT run here, and a claim needs
    # a reason. Without one the artifact cannot distinguish "deliberately
    # not applicable on this platform" from "quietly stopped being run",
    # and the second is indistinguishable from a passing case to every
    # consumer downstream. The runner already writes ``skip_reason`` per
    # case, but only when it is non-empty, so absence is the signal.
    # Counted rather than raised, for the same reason ``unnamed`` is:
    # a damaged or legacy artifact must stay inspectable.
    skipped_without_reason = [
        t for t in tests
        if t.get("status") == "SKIP"
        and not (
            isinstance(t.get("skip_reason"), str) and t["skip_reason"].strip()
        )
    ]
    return {
        "path": str(summary_path),
        "summary": doc.get("summary", {}),
        "protocolAwareCases": len(protocol_aware),
        "wholeBinaryCases": len(tests) - len(protocol_aware),
        "slowestTests": slowest,
        "failedTests": failed,
        "harnessErrorTests": harness_errors,
        "unrecognizedStatusTests": other,
        "unnamedCaseCount": len(unnamed),
        "unnamedCases": unnamed[:20],
        "skippedWithoutReasonCount": len(skipped_without_reason),
        "skippedWithoutReasonCases": skipped_without_reason[:20],
        "warmReviewCandidates": [t for t in tests if t.get("duration_ms", 0) > 20_000],
    }


# ---------------------------------------------------------------------------
# Captured test output stays out of the tracked documents.
#
# A runner record (one case of `test-logs/parallel-run.json`) carries, for a
# case that did not pass, the text the case produced: its merged `stdout`, the
# runner's account of it (`runner_diagnosis`), and the result document's
# checkpoints, exception, harness error and status disagreement. That text is
# whatever the test printed, and a test prints what it is given: a command
# line, a configuration, a tool's warning. Nix, warned about a malformed
# `NIX_CONFIG` line, quotes the line, `access-tokens` value included. The
# tracked inventory and baseline report are committed and published, so none
# of that text may reach them.
#
# What a tracked document keeps of a runner record is fixed here, as an
# allowlist: the case's identity and catalog row, its status and timing, and
# the fields this script adds to a slow-test candidate. Every other field,
# including any the runner adds later, is reduced to the SHA-256 and length of
# its bytes (`capturedOutput`), and a case that did not pass gets a
# `failureCategory` from a fixed set. The text itself is written only to the
# build-local, untracked case catalog (`capturedOutput` there), next to the
# runner summary copies under `bench-results/`, which are also untracked; the
# digest is what ties a tracked record to that text.
# ---------------------------------------------------------------------------

TRACKED_RUNNER_RECORD_FIELDS = frozenset(
    {
        # The case's identity, as the runner writes it from the catalog.
        "source",
        "binary",
        "binary_stem",
        "protocol_aware",
        "name",
        "suite",
        "qualified_name",
        "run_name",
        # The rest of its `--list-json` row: declared in the test source.
        "file",
        "line",
        "column",
        "kind",
        "group",
        "threads_required",
        "xfail",
        "tags",
        "body_hash",
        "deterministic",
        # The verdict and its measurements.
        "status",
        "duration_ms",
        "result_file",
        "checkpoint_count",
        "cancelled",
        # Added by `build_inventory` to a warm-run review candidate.
        "testClass",
        "testClassificationReason",
        "staticallyDetectedRuntimeCompilerFlow",
        "warmReview",
    }
)

# The lists of runner records in a `summarize_runner` rollup.
RUNNER_RECORD_LISTS = (
    "slowestTests",
    "failedTests",
    "harnessErrorTests",
    "unrecognizedStatusTests",
    "unnamedCases",
    "skippedWithoutReasonCases",
    "warmReviewCandidates",
)

# What a tracked record may say about why a case did not pass. Read from the
# record's structured fields and from the fixed first line of the runner's own
# diagnoses (`repro_test_runner.nim`: `timeoutCaseDiagnostic`,
# `cancelledCaseDiagnostic`, `missingDocumentDiagnostic`); never copied from
# the case's text.
FAILURE_CATEGORIES = (
    "assertion",
    "exception",
    "timeout",
    "memory-limit",
    "cancelled",
    "no-result-document",
    "status-disagreement",
    "harness-error",
    "unrecognized-status",
    "failed",
)
RUNNER_DEADLINE_DIAGNOSIS = "repro_test_runner: this case was killed on its own deadline"
RUNNER_MEMORY_KILL_REASON = "kill reason: MEMORY LIMIT EXCEEDED"
RUNNER_CANCELLED_DIAGNOSIS = "repro_test_runner: this case was CANCELLED"
RUNNER_NO_DOCUMENT_DIAGNOSIS = "repro_test_runner: no readable result document"
SHA256_HEX_RE = re.compile(r"[0-9a-f]{64}")


def captured_output_bytes(value: Any) -> bytes:
    """The bytes a captured field's digest is taken over: a string's UTF-8
    encoding, anything else (checkpoint lists) as canonical JSON."""
    if isinstance(value, str):
        return value.encode("utf-8", "surrogatepass")
    return json.dumps(
        value, sort_keys=True, ensure_ascii=False, separators=(",", ":")
    ).encode("utf-8", "surrogatepass")


def captured_output_digest(value: Any) -> dict[str, Any]:
    data = captured_output_bytes(value)
    return {"sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)}


def captured_output_fields(
    record: Mapping[str, Any],
    kept_fields: frozenset[str] = TRACKED_RUNNER_RECORD_FIELDS,
) -> dict[str, Any]:
    """The fields of ``record`` a tracked document leaves out, when non-empty:
    every field not in ``kept_fields``."""
    return {
        key: value
        for key, value in record.items()
        if key not in kept_fields
        and key not in ("capturedOutput", "failureCategory")
        and value not in (None, "", [], {})
    }


def reduced_record(
    record: Mapping[str, Any], kept_fields: frozenset[str]
) -> dict[str, Any]:
    """``record`` with only ``kept_fields``, and every other non-empty field
    reduced to its digest under ``capturedOutput``.

    Idempotent: a well-formed digest an earlier reduction wrote is kept, so a
    reduced record reduces to itself.
    """
    kept = {key: value for key, value in record.items() if key in kept_fields}
    digests: dict[str, Any] = {}
    earlier = record.get("capturedOutput")
    if isinstance(earlier, Mapping):
        for field, digest in earlier.items():
            if (
                isinstance(field, str)
                and isinstance(digest, Mapping)
                and isinstance(digest.get("sha256"), str)
                and SHA256_HEX_RE.fullmatch(digest["sha256"])
                and isinstance(digest.get("bytes"), int)
                and not isinstance(digest.get("bytes"), bool)
            ):
                digests[field] = {"sha256": digest["sha256"], "bytes": digest["bytes"]}
    for field, value in captured_output_fields(record, kept_fields).items():
        digests[field] = captured_output_digest(value)
    if digests:
        kept["capturedOutput"] = dict(sorted(digests.items()))
    return kept


def failure_category(record: Mapping[str, Any]) -> str:
    """One of `FAILURE_CATEGORIES` for a case that did not pass."""
    status = record.get("status")
    if record.get("cancelled") is True:
        return "cancelled"
    if status == "ERROR":
        return "harness-error"
    if status != "FAIL":
        return "unrecognized-status"
    diagnosis = record.get("runner_diagnosis")
    diagnosis = diagnosis if isinstance(diagnosis, str) else ""
    if diagnosis.startswith(RUNNER_DEADLINE_DIAGNOSIS):
        return "memory-limit" if RUNNER_MEMORY_KILL_REASON in diagnosis else "timeout"
    if diagnosis.startswith(RUNNER_CANCELLED_DIAGNOSIS):
        return "cancelled"
    if diagnosis.startswith(RUNNER_NO_DOCUMENT_DIAGNOSIS):
        return "no-result-document"
    if record.get("status_disagreement"):
        return "status-disagreement"
    if record.get("checkpoints"):
        return "assertion"
    if record.get("exception"):
        return "exception"
    earlier = record.get("failureCategory")
    if earlier in FAILURE_CATEGORIES and not captured_output_fields(record):
        # A record this function already reduced (a run carried forward from
        # the tracked inventory): its text is gone, its category is not.
        return earlier
    return "failed"


def tracked_runner_record(record: Mapping[str, Any]) -> dict[str, Any]:
    """``record`` as a tracked document may carry it.

    Idempotent: a reduced record reduces to itself, so a run carried forward
    from the tracked inventory is written back unchanged.
    """
    kept = reduced_record(record, TRACKED_RUNNER_RECORD_FIELDS)
    if record.get("status") not in ("PASS", "SKIP"):
        kept["failureCategory"] = failure_category(record)
    return kept


# What a tracked catalog quarantine record keeps: which source and binary,
# the probe's status (`reason`, from the fixed taxonomy), its fixed
# description, a fixed `detail` (`PROBE_DETAIL_*`) and the static count.
# What the probed binary printed (`CATALOG_PROBE_OUTPUT_FIELDS`), and any
# field added later, is reduced to a digest.
TRACKED_QUARANTINE_FIELDS = frozenset(
    {"source", "binary", "reason", "reasonDescription", "detail", "staticCaseCount"}
)


def tracked_quarantine_record(record: Mapping[str, Any]) -> dict[str, Any]:
    """A `catalogEnumeration.quarantine` record as a tracked document may
    carry it. Idempotent, like `tracked_runner_record`."""
    return reduced_record(record, TRACKED_QUARANTINE_FIELDS)


def tracked_catalog_enumeration(catalog: Any) -> Any:
    """``catalogEnumeration`` with every quarantine record reduced."""
    if not isinstance(catalog, Mapping) or not isinstance(
        catalog.get("quarantine"), list
    ):
        return catalog
    return {
        **catalog,
        "quarantine": [
            tracked_quarantine_record(item) if isinstance(item, Mapping) else item
            for item in catalog["quarantine"]
        ],
    }


def catalog_probe_output_detail(data: Mapping[str, Any]) -> list[dict[str, Any]]:
    """What each quarantined binary printed, for the build-local case
    catalog, with the digests its tracked quarantine record carries."""
    entries: list[dict[str, Any]] = []
    catalog = data.get("catalogEnumeration") or {}
    for record in catalog.get("quarantine") or []:
        if not isinstance(record, Mapping):
            continue
        captured = captured_output_fields(record, TRACKED_QUARANTINE_FIELDS)
        if not captured:
            continue
        entries.append(
            {
                "source": record.get("source", ""),
                "binary": record.get("binary", ""),
                "reason": record.get("reason", ""),
                "output": captured,
                "digest": {
                    field: captured_output_digest(value)
                    for field, value in sorted(captured.items())
                },
            }
        )
    return entries


def tracked_runner_summary(summary: Any) -> Any:
    """A `summarize_runner` rollup with every record reduced."""
    if not isinstance(summary, Mapping):
        return summary
    reduced = dict(summary)
    for key in RUNNER_RECORD_LISTS:
        items = reduced.get(key)
        if isinstance(items, list):
            reduced[key] = [
                tracked_runner_record(item) if isinstance(item, Mapping) else item
                for item in items
            ]
    return reduced


def tracked_timing(timing: Any) -> Any:
    """``timing`` with every run's runner summary reduced."""
    if not isinstance(timing, Mapping) or not isinstance(timing.get("runs"), list):
        return timing
    runs = []
    for run in timing["runs"]:
        if isinstance(run, Mapping) and isinstance(run.get("runnerSummary"), Mapping):
            run = {**run, "runnerSummary": tracked_runner_summary(run["runnerSummary"])}
        runs.append(run)
    return {**timing, "runs": runs}


def captured_output_detail(data: Mapping[str, Any]) -> list[dict[str, Any]]:
    """The captured text a tracked document leaves out, for the build-local
    case catalog: one entry per case per run, with the digests the tracked
    record carries."""
    entries: list[dict[str, Any]] = []
    seen: set[tuple[Any, ...]] = set()
    runs = (data.get("timing") or {}).get("runs") or []
    for index, run in enumerate(runs):
        summary = run.get("runnerSummary") if isinstance(run, Mapping) else None
        if not isinstance(summary, Mapping):
            continue
        for key in RUNNER_RECORD_LISTS:
            for record in summary.get(key) or []:
                if not isinstance(record, Mapping):
                    continue
                captured = captured_output_fields(record)
                if not captured:
                    continue
                identity = (
                    index,
                    record.get("binary_stem"),
                    record.get("qualified_name"),
                    record.get("run_name"),
                )
                if identity in seen:
                    continue
                seen.add(identity)
                entry = {
                    "run": run.get("label", ""),
                    "attemptIndex": run.get("attemptIndex"),
                    "qualified_name": record.get("qualified_name", ""),
                    "binary_stem": record.get("binary_stem", ""),
                    "status": record.get("status", ""),
                    "output": captured,
                    "digest": {
                        field: captured_output_digest(value)
                        for field, value in sorted(captured.items())
                    },
                }
                if record.get("status") not in ("PASS", "SKIP"):
                    entry["failureCategory"] = failure_category(record)
                entries.append(entry)
    return entries


# ---------------------------------------------------------------------------
# What a tracked suite report may not contain, and the redaction that keeps it
# out.
#
# `scripts/check_report_credentials.py` reads the committed inventory, its
# build-free half and the baseline report with these rules and refuses a
# document that breaks one; this script redacts with the same rules before it
# writes, and checks what it is about to write with them. They live here,
# rather than in the checker, so this file stays complete on its own: tests
# and tools copy it into scratch trees by itself.
#
# A finding names the document, the place and the rule, and never repeats the
# matched text: the checker's output ends up in CI and hook logs.
# ---------------------------------------------------------------------------

# The tracked suite documents the checker reads when it is given no path.
TRACKED_SUITE_REPORTS = (
    DEFAULT_JSON,
    Path("benchmarks/reports/reprobuild-suite-m0-inventory-sources.json"),
    DEFAULT_REPORT,
)

# What a redacted span is replaced with. Every rule ignores a span that is
# exactly this marker, so redacting is idempotent and a redacted document
# passes the check.
REDACTED = "<redacted>"

# Runner-record fields that carry text a test run produced: the merged
# output, the runner's account of it, and the result document's checkpoint,
# exception, harness-error, disagreement and skip-reason text. Under any
# parent key, a tracked document may hold one of these names only with a
# digest record (`is_digest_record`) as its value, never the content.
CAPTURED_OUTPUT_FIELDS = frozenset(
    {
        "stdout",
        "stderr",
        "runner_diagnosis",
        "checkpoints",
        "exception",
        "harness_error",
        "status_disagreement",
        "skip_reason",
    }
)


def is_digest_record(value: Any) -> bool:
    """Whether ``value`` is the digest that stands in for captured text."""
    return (
        isinstance(value, Mapping)
        and set(value) == {"sha256", "bytes"}
        and isinstance(value["sha256"], str)
        and bool(SHA256_HEX_RE.fullmatch(value["sha256"]))
        and isinstance(value["bytes"], int)
        and not isinstance(value["bytes"], bool)
    )


class ReportFinding(typing.NamedTuple):
    document: str
    location: str
    rule: str
    detail: str

    def render(self) -> str:
        return f"{self.document}: {self.location}: {self.rule}: {self.detail}"


def shannon_entropy(text: str) -> float:
    """Bits per character of ``text``'s own character distribution."""
    if not text:
        return 0.0
    counts: dict[str, int] = {}
    for char in text:
        counts[char] = counts.get(char, 0) + 1
    total = len(text)
    return -sum(n / total * math.log2(n / total) for n in counts.values())


def looks_random(value: str, min_length: int = 12, min_bits: float = 3.0) -> bool:
    """Whether ``value`` is long and varied enough to be a generated secret."""
    return len(value) >= min_length and shannon_entropy(value) >= min_bits


class CredentialRule(typing.NamedTuple):
    """One credential shape, found in free text.

    ``group`` names the sensitive part of a match, which is what redaction
    replaces (0 is the whole match). ``accept`` refines a match the pattern
    alone cannot decide, such as an entropy floor.
    """

    name: str
    description: str
    pattern: re.Pattern[str]
    group: int = 0
    accept: Callable[[re.Match[str]], bool] | None = None


# A word inside an identifier that says the identifier names a credential.
CREDENTIAL_NAME = (
    r"(?:token|secret|passw(?:or)?d|api[_-]?key|access[_-]?key|"
    r"private[_-]?key|client[_-]?secret|credentials?|auth[_-]?key)"
)

CREDENTIAL_RULES: tuple[CredentialRule, ...] = (
    CredentialRule(
        "pem-block",
        "a PEM block (private key or certificate armor)",
        # To the matching END line when there is one, otherwise to the end
        # of the text: a truncated block is still key material.
        re.compile(
            r"-----BEGIN[ A-Z0-9]*-----(?:.*?-----END[ A-Z0-9]*-----|.*\Z)",
            re.DOTALL,
        ),
    ),
    CredentialRule(
        "authorization-header",
        "an Authorization header",
        re.compile(
            r"(?<![A-Za-z0-9_-])(?:proxy-)?authorization[ \t]*:[^\n]*",
            re.IGNORECASE,
        ),
    ),
    CredentialRule(
        "bearer-credential",
        "a bearer credential",
        re.compile(
            r"(?<![A-Za-z0-9_-])bearer[ \t]+([A-Za-z0-9._~+/-]{12,}=*)", re.IGNORECASE
        ),
        group=1,
    ),
    CredentialRule(
        "url-credentials",
        "a URL carrying user:password@, or a token as its user",
        # Any userinfo with a password, and a bare one only when it looks
        # generated: `https://<token>@host/` is a credential, while
        # `ssh://git@host/` is a user name.
        re.compile(r"[A-Za-z][A-Za-z0-9+.-]*://([^\s/?#@'\"<>]+)@"),
        group=1,
        accept=lambda match: ":" in match.group(1) or looks_random(match.group(1)),
    ),
    CredentialRule(
        "forge-token",
        "a GitHub or GitLab token",
        re.compile(
            r"(?<![A-Za-z0-9_])(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|"
            r"glpat-[A-Za-z0-9_-]{20,})"
        ),
    ),
    CredentialRule(
        "cloud-key",
        "an AWS access key id or a Google API key",
        re.compile(
            r"(?<![A-Za-z0-9])(?:(?:AKIA|ASIA)[A-Z0-9]{16}(?![A-Z0-9])|AIza[0-9A-Za-z_-]{35})"
        ),
    ),
    CredentialRule(
        "service-token",
        "a Slack, npm, PyPI or API secret key",
        re.compile(
            r"(?<![A-Za-z0-9_-])(?:xox[abposr]-[A-Za-z0-9-]{10,}|npm_[A-Za-z0-9]{36}|"
            r"pypi-[A-Za-z0-9_-]{50,}|sk-[A-Za-z0-9_-]{20,})"
        ),
    ),
    CredentialRule(
        "json-web-token",
        "a JSON Web Token",
        re.compile(
            r"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"
        ),
    ),
    CredentialRule(
        "nix-access-tokens",
        "a value of the Nix access-tokens setting",
        # `access-tokens = host=token ...`, and the same line with the `=`
        # lost, as Nix quotes a malformed NIX_CONFIG line back in its
        # "unknown setting" warning: `access-tokens host=token`.
        re.compile(
            r"(?<![A-Za-z0-9_-])(?:extra-)?access-tokens"
            r"(?:[ \t]*=[ \t]*|[ \t]+(?=[^\s=\"']+=))([^\s\"'][^\n\"']*)"
        ),
        group=1,
    ),
    CredentialRule(
        "nix-config-value",
        "a NIX_CONFIG value",
        re.compile(
            r"(?<![A-Za-z0-9_])NIX_CONFIG[\"']?[ \t]*[=:][ \t]*[\"']?([^\s\"'{}\[\],][^\n\"']*)"
        ),
        group=1,
    ),
    CredentialRule(
        "credential-variable",
        "a credential-named environment variable assigned a value",
        re.compile(
            r"(?<![A-Za-z0-9_])([A-Z][A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_?KEY|"
            r"ACCESS_?KEY|PRIVATE_?KEY|CREDENTIALS?)[A-Z0-9_]*)=([^\s\"',;]+)"
        ),
        group=2,
    ),
    CredentialRule(
        "credential-assignment",
        "a high-entropy value assigned to a credential-named key",
        re.compile(
            r"(?<![A-Za-z0-9])[A-Za-z0-9_.-]*" + CREDENTIAL_NAME + r"[A-Za-z0-9_.-]*[\"']?"
            r"[ \t]*[:=][ \t]*[\"']?([^\s\"',;&]{12,})",
            re.IGNORECASE,
        ),
        group=1,
        accept=lambda match: looks_random(match.group(1)),
    ),
)

CREDENTIAL_RULE_NAMES = tuple(rule.name for rule in CREDENTIAL_RULES)


def _credential_rule_spans(rule: CredentialRule, text: str) -> list[tuple[int, int]]:
    spans = []
    for match in rule.pattern.finditer(text):
        start, end = match.span(rule.group)
        if start < 0 or text[start:end].strip() in ("", REDACTED):
            continue
        if rule.accept is not None and not rule.accept(match):
            continue
        spans.append((start, end))
    return spans


def scan_credentials(text: str) -> list[tuple[str, int, int]]:
    """Every credential-shaped span in ``text``, as ``(rule, start, end)``."""
    return [
        (rule.name, start, end)
        for rule in CREDENTIAL_RULES
        for start, end in _credential_rule_spans(rule, text)
    ]


def redact_credentials(text: str) -> str:
    """``text`` with every span `scan_credentials` reports replaced by REDACTED.

    Rules run in `CREDENTIAL_RULES` order, each over the output of the one
    before, so a PEM block is gone before the token rules look inside it.
    """
    for rule in CREDENTIAL_RULES:
        for start, end in reversed(_credential_rule_spans(rule, text)):
            text = text[:start] + REDACTED + text[end:]
    return text


def _identifier_words(key: str) -> list[str]:
    spaced = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", key)
    return [word for word in re.split(r"[^A-Za-z0-9]+", spaced.lower()) if word]


CREDENTIAL_KEY_WORDS = frozenset(
    {
        "token",
        "tokens",
        "secret",
        "secrets",
        "password",
        "passwords",
        "passwd",
        "credential",
        "credentials",
        "apikey",
        "authorization",
        "cookie",
        "cookies",
    }
)
CREDENTIAL_KEY_PAIRS = frozenset(
    {
        ("api", "key"),
        ("access", "key"),
        ("private", "key"),
        ("secret", "key"),
        ("client", "secret"),
        ("session", "id"),
        ("auth", "key"),
    }
)


def is_credential_key(key: str) -> bool:
    """Whether a JSON key's name says its value is a credential."""
    words = _identifier_words(key)
    if CREDENTIAL_KEY_WORDS.intersection(words):
        return True
    return any(pair in CREDENTIAL_KEY_PAIRS for pair in zip(words, words[1:]))


def is_credential_value(value: Any) -> bool:
    return isinstance(value, str) and value != REDACTED and looks_random(value, 8, 2.5)


def redact_credentials_deep(value: Any) -> Any:
    """Apply `redact_credentials` to every key and string of a JSON tree, and
    replace a high-entropy string under a credential-named key with REDACTED."""
    if isinstance(value, str):
        return redact_credentials(value)
    if isinstance(value, Mapping):
        result = {}
        for key, item in value.items():
            new_key = redact_credentials(key) if isinstance(key, str) else key
            if isinstance(key, str) and is_credential_key(key) and is_credential_value(item):
                result[new_key] = REDACTED
            else:
                result[new_key] = redact_credentials_deep(item)
        return result
    if isinstance(value, list):
        return [redact_credentials_deep(item) for item in value]
    return value


# What `redact_absolute_paths` leaves where an absolute prefix was:
# `/a/b/tmp` becomes `<abs>/tmp`, and `~/a/b` becomes `~<abs>/b`.
REDACTED_PATH_MARKER = "<abs>"
WITHHELD_VALUE_RE = re.compile(r"not a [a-z][a-z-]*")


def recordable_environment_value(name: str, value: str) -> bool:
    """Whether ``value`` has a shape `recorded_environment` records for
    ``name`` (`ENVIRONMENT_VALUE_SHAPES`, by its `TRACKED_ENVIRONMENT` kind,
    or any of them for a name it does not track), read through the tracked
    documents' path redaction.

    The shapes are the generator's own, so the two cannot disagree about
    what a recorded value looks like. The marker stands for an absolute
    prefix, so the value is matched with one in its place.
    """
    if value == "":
        return True
    kind = TRACKED_ENVIRONMENT.get(name)
    shapes = (
        [ENVIRONMENT_VALUE_SHAPES[kind]]
        if kind in ENVIRONMENT_VALUE_SHAPES
        else list(ENVIRONMENT_VALUE_SHAPES.values())
    )
    candidate = value.replace(REDACTED_PATH_MARKER, "/abs")
    return any(shape.fullmatch(candidate) for shape in shapes)


def environment_value_problem(name: str, value: Any) -> str | None:
    """Why ``value`` may not stand in a tracked environment record, or None."""
    if isinstance(value, Mapping):
        if value.get("set") is not True:
            return "a record that does not say the variable is set"
        rest = set(value) - {"set"}
        if rest == {"settingNames"}:
            names = value["settingNames"]
            if isinstance(names, list) and all(
                isinstance(item, str) and is_recordable_nix_setting_name(item)
                for item in names
            ):
                return None
            return "setting names that are not names"
        if rest == {"valueWithheld"}:
            withheld = value["valueWithheld"]
            if isinstance(withheld, str) and WITHHELD_VALUE_RE.fullmatch(withheld):
                return None
            return "a withheld-value record carrying text"
        return "a record with fields other than set/settingNames/valueWithheld"
    if not isinstance(value, str):
        return "a value that is neither text nor a set-record"
    if re.search(CREDENTIAL_NAME, name, re.IGNORECASE) or name == "NIX_CONFIG":
        return "a value recorded for a variable that may hold a credential"
    if not recordable_environment_value(name, value):
        return "a value that is not a count, a flag or an absolute path"
    return None


# The shapes a tracked `catalogEnumeration.quarantine[].detail` may take: the
# probe's fixed descriptions (`PROBE_DETAIL_*`), an exit status, the timeout
# bound, and the `no-member-cases` sentence, which names the group binary and
# the source file (`classify_member_outcomes`). Anything else is text the
# probed binary printed, which belongs in a digest.
CATALOG_QUARANTINE_DETAIL_RE = re.compile(
    "|".join(
        [
            re.escape(text)
            for text in (
                PROBE_DETAIL_NO_PROTOCOL,
                PROBE_DETAIL_NOT_EXECUTED,
                PROBE_DETAIL_LOADER,
                PROBE_DETAIL_EMPTY,
                PROBE_DETAIL_UNPARSEABLE,
                PROBE_DETAIL_MALFORMED,
                PROBE_DETAIL_MISSING_BINARY,
            )
        ]
        + [
            "",
            r"exit -?[0-9]+",
            r"--list-json exceeded [0-9]+(?:\.[0-9]+)?s \(process group killed\)",
            r"[A-Za-z0-9_./+-]+ enumerates, and none of its cases is declared by "
            r"[A-Za-z0-9_.+-]+ on this host",
        ]
    )
)


def is_catalog_quarantine_record(path: list[str | int]) -> bool:
    """Whether ``path`` is that of a `catalogEnumeration.quarantine` record."""
    return (
        len(path) >= 3
        and path[-3] == "catalogEnumeration"
        and path[-2] == "quarantine"
        and isinstance(path[-1], int)
    )


def describe_credential_rule(rule_name: str) -> str:
    for rule in CREDENTIAL_RULES:
        if rule.name == rule_name:
            return rule.description
    return rule_name


def _json_pointer(parts: list[str | int]) -> str:
    return "/" + "/".join(
        str(part).replace("~", "~0").replace("/", "~1") for part in parts
    )


def _credential_findings(document: str, location: str, text: str) -> list[ReportFinding]:
    return [
        ReportFinding(
            document,
            location,
            rule,
            f"{end - start} characters of {describe_credential_rule(rule)}",
        )
        for rule, start, end in scan_credentials(text)
    ]


def scan_report_json(document: str, value: Any) -> list[ReportFinding]:
    """Every finding in a parsed JSON document."""
    findings: list[ReportFinding] = []

    def walk(node: Any, path: list[str | int]) -> None:
        if isinstance(node, str):
            findings.extend(_credential_findings(document, _json_pointer(path), node))
            return
        if isinstance(node, list):
            for index, item in enumerate(node):
                walk(item, path + [index])
            return
        if not isinstance(node, Mapping):
            return
        for key, item in node.items():
            here = path + [key]
            if not isinstance(key, str):
                continue
            findings.extend(
                _credential_findings(document, _json_pointer(here) + " (key)", key)
            )
            if (
                key in CAPTURED_OUTPUT_FIELDS
                and item not in (None, "", [], {})
                and not is_digest_record(item)
            ):
                findings.append(
                    ReportFinding(
                        document,
                        _json_pointer(here),
                        "captured-output",
                        "captured test output is kept out of tracked reports",
                    )
                )
                continue
            if (
                key == "detail"
                and is_catalog_quarantine_record(path)
                and not (
                    isinstance(item, str) and CATALOG_QUARANTINE_DETAIL_RE.fullmatch(item)
                )
            ):
                findings.append(
                    ReportFinding(
                        document,
                        _json_pointer(here),
                        "probe-detail",
                        "a quarantine detail that is not one of the probe's fixed "
                        "descriptions; what a probed binary printed is kept out of "
                        "tracked reports",
                    )
                )
                continue
            if is_credential_key(key) and is_credential_value(item):
                findings.append(
                    ReportFinding(
                        document,
                        _json_pointer(here),
                        "credential-key",
                        f"{len(item)} high-entropy characters under a credential-named key",
                    )
                )
                continue
            if key == "environment" and isinstance(item, Mapping):
                for name, recorded in item.items():
                    problem = environment_value_problem(str(name), recorded)
                    if problem:
                        findings.append(
                            ReportFinding(
                                document,
                                _json_pointer(here + [name]),
                                "environment-value",
                                problem,
                            )
                        )
            walk(item, here)

    walk(value, [])
    return findings


def scan_report_text(document: str, text: str) -> list[ReportFinding]:
    """Every finding in a text document, located by line."""
    findings = []
    for rule, start, end in scan_credentials(text):
        line = text.count("\n", 0, start) + 1
        findings.append(
            ReportFinding(
                document,
                f"line {line}",
                rule,
                f"{end - start} characters of {describe_credential_rule(rule)}",
            )
        )
    return findings


def scan_report_path(path: Path, label: str | None = None) -> list[ReportFinding]:
    """Read and scan one document. Raises OSError / ValueError when unreadable."""
    label = label or path.as_posix()
    text = path.read_text(encoding="utf-8")
    if path.suffix == ".json":
        return scan_report_json(label, json.loads(text))
    return scan_report_text(label, text)


def check_report_credentials_main(argv: list[str]) -> int:
    """`scripts/check_report_credentials.py`: see that script's docstring."""
    parser = argparse.ArgumentParser(
        prog="check_report_credentials.py",
        description=(
            "Refuse a tracked suite report that carries captured test output, "
            "an environment value or a credential-shaped string."
        ),
    )
    parser.add_argument(
        "--root", default=None, help="repository root (default: this script's)"
    )
    parser.add_argument(
        "paths",
        nargs="*",
        help="documents to check (default: the tracked suite reports)",
    )
    args = parser.parse_args(argv)
    root = Path(args.root) if args.root else Path(__file__).resolve().parents[1]
    paths = [Path(p) for p in args.paths] or list(TRACKED_SUITE_REPORTS)

    findings: list[ReportFinding] = []
    unreadable = False
    for path in paths:
        full = path if path.is_absolute() else root / path
        try:
            findings.extend(scan_report_path(full, path.as_posix()))
        except (OSError, UnicodeDecodeError, ValueError) as error:
            print(
                f"check_report_credentials: {path.as_posix()}: cannot read: {error}",
                file=sys.stderr,
            )
            unreadable = True
    for finding in findings:
        print(f"check_report_credentials: {finding.render()}", file=sys.stderr)
    if findings:
        print(
            "check_report_credentials: these documents are committed and "
            "published. Regenerate them with scripts/reprobuild_suite_inventory.py, "
            "which keeps captured output and environment values out and redacts "
            "credential-shaped text; never hand-edit them.",
            file=sys.stderr,
        )
        return 1
    if unreadable:
        return 2
    print(f"check_report_credentials: {len(paths)} document(s) clean")
    return 0


def du_kib(path: Path) -> int | None:
    if not path.exists():
        return None
    try:
        output = subprocess.check_output(["du", "-sk", str(path)], text=True)
        return int(output.split()[0])
    except (OSError, subprocess.CalledProcessError, ValueError, IndexError):
        return None


def count_executable_files(path: Path) -> int | None:
    if not path.exists():
        return None
    count = 0
    for child in path.iterdir():
        if child.is_file() and os.access(child, os.X_OK):
            count += 1
    return count


def footprint(root: Path) -> dict[str, Any]:
    entries = []
    for item in FOOTPRINT_PATHS:
        p = root / item
        entries.append({"path": item, "kib": du_kib(p), "executableFiles": count_executable_files(p)})
    total = sum(e["kib"] for e in entries if isinstance(e["kib"], int))
    return {"entries": entries, "totalKiB": total if total else None}


def clean_for_cold_run(root: Path) -> None:
    for item in [
        "build",
        ".repro",
        "test-logs/results",
        "test-logs/parallel-run.json",
        "test-logs/test.log",
    ]:
        target = root / item
        if target.is_dir():
            shutil.rmtree(target)
        elif target.exists():
            target.unlink()


def run_logged_command(
    root: Path,
    command: list[str],
    log_path: Path,
    timeout_seconds: int,
    env: dict[str, str] | None = None,
) -> tuple[int, bool]:
    with log_path.open("w", encoding="utf-8") as log:
        proc = subprocess.Popen(
            command,
            cwd=root,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            env=env,
        )
        timed_out = False
        try:
            return proc.wait(timeout=timeout_seconds if timeout_seconds > 0 else None), timed_out
        except subprocess.TimeoutExpired:
            timed_out = True
            log.write(f"\n[reprobuild_suite_inventory] timeout after {timeout_seconds}s; terminating process group\n")
            log.flush()
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                proc.terminate()
            try:
                proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                log.write("[reprobuild_suite_inventory] SIGTERM grace expired; killing process group\n")
                log.flush()
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    proc.kill()
                proc.wait()
            return 124, timed_out


LOG_RESULT_RE = re.compile(r"^\[(PASS|FAIL|TIMEOUT)\]\s+(.+?)\s+\(([^)]*)\)\s+\((\d+)ms\)")


def summarize_log_results(root: Path, run: dict[str, Any]) -> dict[str, Any] | None:
    log_value = run.get("log")
    if not log_value:
        return None
    log_path = root / log_value
    if not log_path.exists():
        return None

    results = []
    for raw in log_path.read_text(encoding="utf-8", errors="replace").replace("\r", "\n").splitlines():
        match = LOG_RESULT_RE.match(raw)
        if not match:
            continue
        status, name, mode, duration_ms = match.groups()
        results.append(
            {
                "status": status.lower(),
                "name": name,
                "mode": mode,
                "durationMs": int(duration_ms),
            }
        )

    if not results:
        return None
    counts: dict[str, int] = {}
    for result in results:
        counts[result["status"]] = counts.get(result["status"], 0) + 1
    return {
        "total": len(results),
        "passed": counts.get("pass", 0),
        "failed": counts.get("fail", 0),
        "timedOut": counts.get("timeout", 0),
        "lastResult": results[-1],
        "slowestResults": sorted(results, key=lambda item: item["durationMs"], reverse=True)[:10],
    }


def enrich_timing_runs(root: Path, timing: dict[str, Any]) -> dict[str, Any]:
    for run in timing.get("runs", []):
        summary_value = run.get("summaryJson")
        if summary_value:
            summary_path = root / summary_value
            refreshed = summarize_runner(summary_path)
            if refreshed:
                run["runnerSummary"] = refreshed
        if run.get("runnerSummary") is None:
            partial = summarize_log_results(root, run)
            if partial:
                run["partialLogSummary"] = partial
        exit_code = run.get("exitCode")
        if isinstance(exit_code, int) and exit_code < 0:
            run["aborted"] = True
            run["abortedBySignal"] = -exit_code
            run.setdefault(
                "abortReason",
                "redirected from the single-thread fallback runner before suite completion",
            )
    return timing


def completed_clean_runs(timing: dict[str, Any]) -> dict[str, dict[str, Any]] | None:
    """Return the newest coherent cold-plus-two-warm evidence set."""
    current_fingerprint = timing.get(
        "currentSourceFingerprint", timing.get("sourceFingerprint")
    )
    if current_fingerprint != timing.get("sourceFingerprint"):
        return None
    expected = ["clean-cold", "clean-warm-1", "clean-warm-2"]
    by_attempt: dict[int, dict[str, dict[str, Any]]] = {}
    for run in timing.get("runs", []):
        if run.get("attemptKind") != "clean" or run.get("cleanFirst") is not True:
            continue
        attempt = int(run.get("attemptIndex", 0))
        label = str(run.get("label", ""))
        selected = by_attempt.setdefault(attempt, {})
        if label in selected:
            selected[label] = {}
        else:
            selected[label] = run
    for attempt in sorted(by_attempt, reverse=True):
        selected = by_attempt[attempt]
        if not all(label in selected and selected[label] for label in expected):
            continue
        runs = [selected[label] for label in expected]
        fingerprints = {run.get("sourceFingerprint") for run in runs}
        rollups = [(run.get("runnerSummary") or {}) for run in runs]
        summaries = [rollup.get("summary", {}) for rollup in rollups]
        # What "complete" means, spelled out rather than implied. This
        # used to read ``passed == total and failed == 0 and skipped == 0``,
        # in which the last two clauses were redundant: the runner's four
        # statuses (pass/fail/skip/harness-error) partition ``total``, so
        # ``passed == total`` already forced every other bucket to zero.
        # The condition was therefore "every single case passed", which a
        # suite containing any legitimate platform gate can never satisfy
        # — so no such run could ever be recorded as complete or measured,
        # and every conversion of a vacuous pass into an honest skip moved
        # the suite further from being measurable at all.
        #
        # A skip is not a pass and must never be counted as one. But it is
        # not an incompleteness either, PROVIDED it says why. So the test
        # is now: nothing failed, nothing errored, and every case is
        # either a pass or an explained skip.
        summaries_are_complete = all(
            isinstance(summary.get("total"), int)
            and summary["total"] > 0
            and summary.get("failed") == 0
            # Because the four statuses partition ``total``, the arithmetic
            # clause below is what actually forces failures and harness
            # errors to zero. This line is the redundant-but-load-bearing
            # cross-check: it catches an artifact whose own counts
            # contradict each other. It defaults to 0 because records
            # predating the field exist, and for those the arithmetic
            # clause is already conclusive.
            and summary.get("harness_errors", 0) == 0
            and isinstance(summary.get("passed"), int)
            and isinstance(summary.get("skipped"), int)
            and summary["passed"] + summary["skipped"] == summary["total"]
            for summary in summaries
        )
        # ``skippedWithoutReasonCount`` is newer than some already-recorded
        # runs. Where it is absent the only safe reading is the old one, so
        # a legacy record must still have had no skips at all to qualify;
        # absence never counts as "all reasons present".
        skips_are_explained = all(
            rollup.get("skippedWithoutReasonCount") == 0
            if isinstance(rollup.get("skippedWithoutReasonCount"), int)
            else summary.get("skipped") == 0
            for rollup, summary in zip(rollups, summaries)
        )
        elapsed_is_measured = all(
            isinstance(run.get("elapsedMs"), (int, float))
            and not isinstance(run.get("elapsedMs"), bool)
            and run["elapsedMs"] > 0
            for run in runs
        )
        summaries_have_provenance = all(
            isinstance(run.get("summaryJson"), str)
            and bool(run["summaryJson"])
            and isinstance(run.get("summarySha256"), str)
            and bool(re.fullmatch(r"[0-9a-f]{64}", run["summarySha256"]))
            for run in runs
        )
        if (
            all(run.get("exitCode") == 0 and not run.get("timedOut") for run in runs)
            and summaries_are_complete
            and skips_are_explained
            and elapsed_is_measured
            and summaries_have_provenance
            and len(fingerprints) == 1
            and None not in fingerprints
            and fingerprints == {timing.get("sourceFingerprint")}
        ):
            return selected
    return None


def completed_clean_attempt(timing: dict[str, Any]) -> int | None:
    """Return the newest attempt containing one cold and two clean warm passes."""
    selected = completed_clean_runs(timing)
    if selected is None:
        return None
    return int(selected["clean-cold"]["attemptIndex"])


def measured_timing(timing: dict[str, Any]) -> dict[str, Any]:
    selected = completed_clean_runs(timing)
    if selected is None:
        return {"coldRunMs": None, "warmRunMs": [], "speedupFactor": None}
    cold = selected["clean-cold"]["elapsedMs"]
    warm = [
        selected["clean-warm-1"]["elapsedMs"],
        selected["clean-warm-2"]["elapsedMs"],
    ]
    return {
        "coldRunMs": cold,
        "warmRunMs": warm,
        "speedupFactor": round(cold / warm[-1], 3),
    }


def slow_review_provenance_matches(root: Path, timing: dict[str, Any]) -> bool:
    """Return whether reviews name the exact completed final-warm evidence."""
    selected = completed_clean_runs(timing)
    if selected is None:
        return False
    final_warm = selected["clean-warm-2"]
    document = load_slow_review_document(root)
    provenance = document["provenance"]
    expected = {
        "measurementStatus": "authoritative",
        "sourceFingerprint": timing.get("sourceFingerprint"),
        "attemptIndex": final_warm.get("attemptIndex"),
        "summaryLabel": "clean-warm-2",
        "summaryJson": final_warm.get("summaryJson"),
        "summarySha256": final_warm.get("summarySha256"),
    }
    return all(provenance.get(key) == value for key, value in expected.items())


def authoritative_slow_reviews(
    root: Path, timing: dict[str, Any]
) -> dict[str, dict[str, str]]:
    """Accept reviews only when they name the exact final-warm evidence."""
    if not slow_review_provenance_matches(root, timing):
        return {}
    return load_slow_review_document(root)["reviews"]


def annotate_timing(timing: dict[str, Any]) -> dict[str, Any]:
    runs = timing.get("runs", [])
    notes: list[str] = []
    if not runs:
        notes.append("No suite run was requested for this inventory.")
    else:
        completed_attempt = completed_clean_attempt(timing)
        if completed_attempt is None:
            notes.append(
                "The clean cold end-to-end timing remains incomplete because no single clean "
                "attempt contains one successful cold run plus two successful repeated warm runs "
                "from the same source fingerprint with complete all-pass runner summaries."
            )
        else:
            timing["completedAttemptIndex"] = completed_attempt
        if any(str(run.get("attemptKind", "")).startswith("continuation") for run in runs):
            notes.append(
                "Continuation attempts reuse existing build artifacts and are not equivalent to a clean cold baseline."
            )
        if any(run.get("aborted") for run in runs):
            notes.append("At least one timing attempt was aborted before suite completion.")
    timing["notes"] = notes
    timing["complete"] = completed_clean_attempt(timing) is not None
    return timing


def load_previous_timing(root: Path, json_path: Path, append: bool) -> dict[str, Any] | None:
    if not append or not json_path.exists():
        return None
    try:
        doc = json.loads(json_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    timing = doc.get("timing")
    if isinstance(timing, dict) and isinstance(timing.get("runs"), list):
        if timing.get("sourceFingerprint") != source_fingerprint(root):
            return None
        # These runs are written out again, so their environment goes
        # through the same rules as a fresh run's: whatever the document
        # holds, nothing is written back that `recorded_environment` would
        # not write.
        for run in timing["runs"]:
            if isinstance(run, dict) and "environment" in run:
                earlier = run["environment"]
                run["environment"] = recorded_environment(
                    earlier if isinstance(earlier, Mapping) else {}
                )
        return enrich_timing_runs(root, timing)
    return None


def run_suite(root: Path, warm_runs: int, clean_first: bool, timeout_seconds: int,
              previous_timing: dict[str, Any] | None = None) -> dict[str, Any]:
    if clean_first:
        clean_for_cold_run(root)

    results_dir = root / GENERATED_RESULTS_DIR
    results_dir.mkdir(parents=True, exist_ok=True)
    run_source_fingerprint = source_fingerprint(root)
    runs = list((previous_timing or {}).get("runs", []))
    attempt_index = max([run.get("attemptIndex", 0) for run in runs] + [0]) + 1
    if clean_first:
        attempt_kind = "clean"
    elif any(run.get("label") == "clean-cold" for run in runs):
        attempt_kind = "continuation-after-clean-build"
    else:
        attempt_kind = "continuation"
    total_runs = 1 + warm_runs
    for index in range(total_runs):
        if clean_first:
          label = "clean-cold" if index == 0 else f"clean-warm-{index}"
        else:
          label = attempt_kind if index == 0 else f"{attempt_kind}-warm-{index}"
        log_label = f"attempt-{attempt_index}-{label}"
        log_path = results_dir / f"{label}.log"
        summary_copy = results_dir / f"{label}-parallel-run.json"
        if any(run.get("log") == rel(log_path, root) for run in runs):
            log_path = results_dir / f"{log_label}.log"
            summary_copy = results_dir / f"{log_label}-parallel-run.json"
        if summary_copy.exists():
            summary_copy.unlink()
        started = time.monotonic()
        run_env = os.environ.copy()
        # Authoritative M0 measurements may not accept the benchmark-policy
        # module's default opt-in skip. Force its live path for every cold and
        # warm pass and record the child environment below, in the form
        # `TRACKED_ENVIRONMENT` allows.
        run_env["REPROBUILD_BENCH_LIVE"] = "1"
        if index > 0:
            run_env["REPROBUILD_TEST_WARM_REUSE"] = "1"
        else:
            run_env.pop("REPROBUILD_TEST_WARM_REUSE", None)
        return_code, timed_out = run_logged_command(
            root,
            ["bash", "scripts/run_tests.sh"],
            log_path,
            timeout_seconds,
            env=run_env,
        )
        elapsed_ms = int((time.monotonic() - started) * 1000)
        source_summary = root / "test-logs/parallel-run.json"
        copied = False
        if source_summary.exists():
            shutil.copy2(source_summary, summary_copy)
            copied = True
        summary_sha256 = None
        if copied:
            summary_sha256 = hashlib.sha256(summary_copy.read_bytes()).hexdigest()
        run_runtime = runtime_metadata(run_env)
        runs.append(
            {
                "label": label,
                "command": "bash scripts/run_tests.sh",
                "exitCode": return_code,
                "timedOut": timed_out,
                "elapsedMs": elapsed_ms,
                "log": rel(log_path, root),
                "summaryJson": rel(summary_copy, root) if copied else None,
                "summarySha256": summary_sha256,
                "runnerSummary": summarize_runner(summary_copy) if copied else None,
                "attemptIndex": attempt_index,
                "attemptKind": attempt_kind,
                "cleanFirst": clean_first,
                "timeoutSeconds": timeout_seconds if timeout_seconds > 0 else None,
                "environment": run_runtime["environment"],
                "sourceCheckouts": run_runtime["sourceCheckouts"],
                "warmArtifactReuse": index > 0,
                "sourceFingerprint": run_source_fingerprint,
            }
        )
        enrich_timing_runs(root, {"runs": runs})
        if return_code != 0 or timed_out:
            break
    return {
        "runs": runs,
        "sourceFingerprint": run_source_fingerprint,
        "warmRunsRequested": warm_runs,
        "cleanFirst": clean_first,
        "timeoutSeconds": timeout_seconds if timeout_seconds > 0 else None,
    }


def catalog_count_source(outcome: dict[str, Any] | None) -> str:
    """Label the provenance of one Nim source's case count.

    Five distinct labels, deliberately not four:

    ``catalog``                 the built binary enumerated itself
                                (authoritative);
    ``missing-binary``          no binary was built, so nothing could
                                enumerate;
    ``source-newer-than-binary`` a binary exists and enumerates a DIFFERENT
                                revision of the source;
    ``quarantined``             a binary exists and could not enumerate;
    ``static``                  no probe was attempted at all
                                (``--no-catalog``).

    ``missing-binary`` used to be folded into ``static``, which made it
    indistinguishable from a Python file that legitimately has no binary —
    a build gap and a language property reported with the same word.

    ``source-newer-than-binary`` is the third way a binary can fail to
    represent its source, and it is the dangerous one: unlike the other two
    it produces a confident, well-formed answer about the wrong revision.
    It is its own label rather than a ``quarantined`` reason because
    quarantine means "the binary could not answer" — here it answered, and
    the answer is about a file that no longer exists.
    """
    if outcome is None:
        return "static"
    status = outcome.get("status")
    if status == "ok":
        return "catalog"
    if status == "missing-binary":
        return "missing-binary"
    if status == STALE_BINARY_STATUS:
        return STALE_BINARY_STATUS
    return "quarantined"


CASE_COUNT_AUTHORITY_ZERO_SOURCES = (
    "missing-binary",
    "quarantined",
    STALE_BINARY_STATUS,
)


def authoritative_case_count(
    count_source: str,
    catalog_cases: list[dict[str, Any]] | None,
    static_case_count: int,
) -> int:
    """How many cases one source contributes to the authoritative total.

    The built binary is the enumeration authority. This function is the single
    place that says what happens when it does not answer, because the four
    ``countSource`` labels are not four shades of the same thing:

    ``catalog``        the binary enumerated itself -> its own case count.
    ``quarantined``    a binary exists and could not enumerate -> ZERO. The
                       honest number is "unknown", and substituting the static
                       scan is exactly the ``when``-branch over-count the
                       binary-as-authority rework exists to remove.
                       Concretely, ``t_n7_multicast_windows_smoke.nim`` wraps
                       its whole body in ``when defined(windows)`` with
                       ``else: discard``: it registers 0 cases on Linux while
                       the static scanner sees 1, and feeding that 1 in made
                       the pinned Nim total 6821 against a true 6820.
    ``missing-binary`` no binary was built, so nothing could enumerate -> ZERO,
                       for the same reason. This used to fall through to the
                       static scan, so a BUILD GAP silently donated its
                       SOURCE-TEXT count to a total documented as reading only
                       binaries -- and that made the total's agreement with its
                       pin unfalsifiable rather than verified. Measured on this
                       tree with 24 binaries moved aside: those sources
                       register 60 cases between them, their static scan also
                       reads 60, and the total came back 6912, the pinned
                       number to the case, while a fiftieth of the suite was
                       not built. A pin that cannot move when the tree is
                       broken is not checking anything.
    ``source-newer-than-binary``
                       a binary exists and enumerates a DIFFERENT revision of
                       the source -> ZERO, and for a sharper reason than the
                       other two. A missing or unenumerable binary is silent;
                       a stale one is CONFIDENT, returning exit 0 and a
                       well-formed catalog describing a file that no longer
                       exists. Substituting the static scan here would be
                       defensible-looking and wrong in the same way: it would
                       let a count be reported for a source nothing current
                       measured. Measured instance: `5688d28e` added two cases
                       to `test_library_macro.nim`; its binary was 18 hours
                       older, reported 8 against the source's 10, and the
                       pinned Nim total agreed with the stale 8 while the
                       independent static scan read 10. Zero is the only
                       honest contribution, and refusing it is what makes the
                       disagreement surface as a failure rather than as a
                       number.
    ``static``         no probe was attempted (``--no-catalog``), or the source
                       is Python and HAS no binary -> the static scan, which is
                       the only surface there is.

    In both zero cases the number stays visible per entry as
    ``staticCaseCount``, and the reason stays visible as its own bucket in
    ``countSourceCounts``. Neither is hidden; neither votes.
    """
    if catalog_cases is not None:
        return len(catalog_cases)
    if count_source in CASE_COUNT_AUTHORITY_ZERO_SOURCES:
        return 0
    return static_case_count


def build_inventory(
    root: Path,
    run_data: dict[str, Any] | None,
    use_catalog: bool = True,
    use_catalog_cache: bool = True,
    describe_environment: bool = True,
) -> dict[str, Any]:
    """Assemble the inventory document.

    ``describe_environment=False`` omits the three fields that describe the
    HOST rather than the suite -- ``metadata.runtime`` (which shells out to
    ``nim``/``nix``), ``footprint`` (which ``du``s a multi-GiB build tree) and
    ``metadata.sourceFingerprint`` (which hashes the content of every tracked
    file). It exists for exactly one caller, ``source_inventory``, whose
    projection drops all three anyway and which must stay cheap enough to sit
    in a pre-push hook. Anything that WRITES the tracked artifact must leave
    it True: the artifact records those fields.
    """
    nim_specs, py_specs = parse_repro_tests(root)
    all_specs = nim_specs + py_specs
    tests = []
    helper_compiles = []
    class_counts: dict[str, int] = {}
    source_case_count = 0

    catalog = (
        catalog_index(root, nim_specs, use_cache=use_catalog_cache)
        if use_catalog
        else {}
    )
    quarantine: list[dict[str, Any]] = []
    stale_binaries: list[dict[str, Any]] = []
    count_source_counts: dict[str, int] = {}

    for spec in all_specs:
        source_path = root / spec.source
        text = read_text(source_path)
        case_info = count_python_cases(source_path) if spec.language == "python" else count_nim_cases(text)
        bundle_members = (
            []
            if spec.language == "python"
            else bundle_member_paths(root, spec.source, text)
        )
        if bundle_members:
            # Scan the members, not the aggregator. See `bundle_member_paths`.
            merged_suites: list[str] = []
            merged_count = 0
            merged_suite_count = 0
            for member in bundle_members:
                member_info = count_nim_cases(read_text(root / member))
                merged_count += member_info["caseCount"]
                merged_suite_count += member_info["suiteCount"]
                merged_suites.extend(member_info.get("suites", []))
            case_info = dict(case_info)
            case_info["caseCount"] = merged_count
            case_info["suiteCount"] = merged_suite_count
            case_info["suites"] = merged_suites
        static_case_count = case_info["caseCount"]

        # Authoritative case count. The built binary wins whenever it can
        # enumerate; otherwise the static scan is used and the entry is
        # explicitly labelled so no reader can mistake one mechanism for the
        # other. A failed probe never silently becomes zero.
        catalog_cases: list[dict[str, Any]] | None = None
        catalog_suite_count: int | None = None
        quarantine_reason = ""
        stale_record: dict[str, Any] | None = None
        if spec.language == "python":
            count_source = "static"
        else:
            outcome = catalog.get(spec.source)
            count_source = catalog_count_source(outcome)
            if count_source == STALE_BINARY_STATUS:
                stale_record = {
                    "source": spec.source,
                    "binary": spec.binary,
                    "sourceMtime": outcome["sourceMtime"],
                    "binaryMtime": outcome["binaryMtime"],
                    "staleBySeconds": outcome["staleBySeconds"],
                    "staticCaseCount": static_case_count,
                }
                stale_binaries.append(stale_record)
            if count_source == "catalog":
                catalog_cases = outcome["cases"]
                catalog_suite_count = len(
                    {case.get("suite") or "" for case in catalog_cases}
                )
            elif count_source == "quarantined":
                quarantine_reason = str(outcome.get("status", "unknown"))
                quarantine_record = {
                    "source": spec.source,
                    "binary": spec.binary,
                    "reason": quarantine_reason,
                    "reasonDescription": QUARANTINE_REASON_DESCRIPTIONS.get(
                        quarantine_reason, "unclassified probe failure"
                    ),
                    # A fixed description (see PROBE_DETAIL_*), path-redacted
                    # because a `no-member-cases` detail names a binary and
                    # this record is carried into the TRACKED artifact.
                    "detail": redact_absolute_paths(
                        str(outcome.get("detail", ""))
                    ),
                    "staticCaseCount": static_case_count,
                }
                # What the probed binary printed, as it printed it. The
                # tracked half keeps a digest of it and the build-local case
                # catalog keeps the text (`split_case_catalog`).
                for field in CATALOG_PROBE_OUTPUT_FIELDS:
                    if outcome.get(field):
                        quarantine_record[field] = str(outcome[field])
                quarantine.append(quarantine_record)

        case_count = authoritative_case_count(
            count_source, catalog_cases, static_case_count
        )
        count_source_counts[count_source] = count_source_counts.get(count_source, 0) + 1
        source_case_count += case_count

        compiles = compiler_invocations(spec.source, text)
        category, reason = classify(spec, text, compiles, root=root)
        class_counts[category] = class_counts.get(category, 0) + 1
        if compiles:
            helper_compiles.append(
                {
                    "source": spec.source,
                    "class": category,
                    "matches": compiles,
                }
            )
        entry: dict[str, Any] = {
            "source": spec.source,
            "binary": spec.binary,
            "language": spec.language,
            "owner": spec.owner,
            "defines": spec.defines,
            "requiresReproBinary": spec.requires_repro_binary,
            "targetOs": spec.target_os,
            "sourceCaseCount": case_count,
            "countSource": count_source,
            "staticCaseCount": static_case_count,
            "sourceSuiteCount": case_info["suiteCount"],
            "class": category,
            "classificationReason": reason,
            "staticallyDetectedRuntimeCompilerFlow": bool(compiles),
            "localDependencyShape": local_dependency_shape(spec, text),
            # ALWAYS emitted, for every spec in every language, so that
            # "0 source-newer-than-binary" is a statement that can be false.
            # While this key did not exist, a reader summing it got 0 from a
            # healthy tree and 0 from a document that had never heard of the
            # property, and those are not the same fact. `sum_field` refuses
            # the second case; emitting the key unconditionally is the other
            # half of making that refusal meaningful.
            "sourceNewerThanBinary": stale_record is not None,
        }
        if stale_record is not None:
            entry["sourceMtime"] = stale_record["sourceMtime"]
            entry["binaryMtime"] = stale_record["binaryMtime"]
            entry["staleBySeconds"] = stale_record["staleBySeconds"]
        if quarantine_reason:
            entry["quarantineReason"] = quarantine_reason
        if catalog_cases is not None:
            entry["catalogSuiteCount"] = catalog_suite_count
            entry["catalogCases"] = catalog_cases
        tests.append(entry)

    quarantine.sort(key=lambda item: item["source"])
    quarantine_reason_counts: dict[str, int] = {}
    for item in quarantine:
        quarantine_reason_counts[item["reason"]] = (
            quarantine_reason_counts.get(item["reason"], 0) + 1
        )
    # A mass dynamic-link failure means the probe ran outside the nix dev
    # shell, not that the suite lost coverage. Surfacing it as an ordinary
    # quarantine would let an environment problem be read as a coverage fact,
    # which is the same class of error the catalog rework exists to remove.
    #
    # This count is now structurally zero: `dynamic-link-failure` is an
    # ENVIRONMENTAL reason, so `catalog_index` retries it serially and then
    # raises `CatalogEnvironmentError` rather than returning it. The field
    # and its note are retained as a second line of defence — if an
    # environmental reason ever reaches this code again, it is still
    # reported as an environment defect and never as coverage.
    dynamic_link_failures = quarantine_reason_counts.get("dynamic-link-failure", 0)
    catalog_enumeration = {
        "method": "built binary --list-json (spec §3.2/§6.5)",
        "retainedCaseFields": list(CATALOG_CASE_FIELDS),
        "probeTimeoutSeconds": CATALOG_PROBE_TIMEOUT_SECONDS,
        "probeRetryTimeoutSeconds": CATALOG_PROBE_RETRY_TIMEOUT_SECONDS,
        "cacheEnabled": use_catalog_cache,
        # Where these counts came from. A probe reused from the test runner
        # and a probe this module ran are supposed to be the same fact, and
        # that is exactly why the artifact has to say which one happened:
        # "the inventory got cheaper" is only checkable if the document
        # records how many binaries it stopped probing and why the rest it
        # still did. `used: false` with a stated reason is the normal,
        # unremarkable case outside `scripts/run_tests.sh`.
        "runCatalog": dict(_LAST_RUN_CATALOG_REPORT) if use_catalog else {
            "path": None,
            "used": False,
            "reason": "catalog enumeration disabled (--no-catalog)",
            "importedBinaries": 0,
        },
        # The taxonomy is published in the artifact so a reader can tell,
        # without reading this script, which quarantine memberships are
        # claims about the tree and which could never have been recorded.
        "intrinsicQuarantineReasons": sorted(INTRINSIC_QUARANTINE_REASONS),
        "environmentalQuarantineReasons": sorted(
            ENVIRONMENTAL_QUARANTINE_REASONS
        ),
        "environmentalReasonPolicy": (
            "never cached, retried serially with a longer budget, and if "
            "still failing the run aborts; an environmental failure may not "
            "join the quarantine set or change any case count"
        ),
        "quarantinedCasesExcludedFromTotal": True,
        # Published alongside it so a reader of the artifact can tell that the
        # total reads BUILT BINARIES ONLY, with nothing imputed for a source
        # whose binary is absent. `countSourceCounts["missing-binary"]` is how
        # many sources that silence covers.
        "missingBinaryCasesExcludedFromTotal": True,
        # The third way a binary can fail to represent its source, and the
        # only one that answers confidently. Excluded for the same reason as
        # the other two, and published so the exclusion is checkable.
        "staleBinaryCasesExcludedFromTotal": True,
        "staleBinaryCount": len(stale_binaries),
        "staleBinaries": stale_binaries,
        "staleBinaryNote": stale_binary_note(stale_binaries),
        "enabled": use_catalog,
        "countSourceCounts": count_source_counts,
        "quarantineCount": len(quarantine),
        "quarantineReasonCounts": quarantine_reason_counts,
        "quarantine": quarantine,
        "dynamicLinkFailureCount": dynamic_link_failures,
        "environmentDegraded": dynamic_link_failures > 0,
        "environmentNote": (
            (
                f"{dynamic_link_failures} binaries could not be dynamically "
                "linked. This inventory was probed WITHOUT the nix dev-shell "
                "runtime library path; the affected counts fell back to the "
                "static scan and are an environment defect, not a coverage "
                "fact. Re-run under `direnv exec .`."
            )
            if dynamic_link_failures
            else ""
        ),
    }
    if dynamic_link_failures:
        print(
            "reprobuild_suite_inventory: WARNING: "
            + catalog_enumeration["environmentNote"],
            file=sys.stderr,
        )
    if stale_binaries:
        print(
            "reprobuild_suite_inventory: "
            + catalog_enumeration["staleBinaryNote"],
            file=sys.stderr,
        )

    consolidation_candidates = []
    by_boundary: dict[tuple[Any, ...], list[dict[str, Any]]] = {}
    for item in tests:
        if (
            item["language"] == "nim"
            and item["class"] == "pure unit"
            and not item["staticallyDetectedRuntimeCompilerFlow"]
        ):
            dependencies = tuple(item["localDependencyShape"])
            # tests/unit is a catch-all directory rather than a meaningful
            # ownership boundary. Stdlib-only files there remain separate
            # unless a future review assigns them an explicit owner.
            unit_fallback = item["source"] if item["owner"] == "tests/unit" and not dependencies else ""
            boundary = (
                item["owner"],
                dependencies,
                tuple(item["defines"]),
                item["targetOs"],
                unit_fallback,
            )
            by_boundary.setdefault(boundary, []).append(item)
    for boundary, items in sorted(by_boundary.items()):
        if len(items) < 2:
            continue
        owner, dependencies, defines, target_os, _ = boundary
        consolidation_candidates.append(
            {
                "owner": owner,
                "dependencyShape": list(dependencies),
                "defines": list(defines),
                "targetOs": target_os,
                "count": len(items),
                "sourceCaseCount": sum(item["sourceCaseCount"] for item in items),
                "sources": [item["source"] for item in items],
            }
        )

    runner_summaries = []
    if run_data:
        for run in run_data.get("runs", []):
            if run.get("runnerSummary"):
                runner_summaries.append(run["runnerSummary"])

    current_source_fingerprint = (
        source_fingerprint(root) if describe_environment else ""
    )
    timing = run_data or {"runs": []}
    timing["currentSourceFingerprint"] = current_source_fingerprint
    timing = annotate_timing(timing)
    completed_runs = completed_clean_runs(timing)
    authoritative_runner = (
        completed_runs["clean-warm-2"].get("runnerSummary")
        if completed_runs
        else None
    )
    current_runner = runner_summaries[-1] if runner_summaries else None

    tests_by_stem = {
        Path(item["binary"]).stem: item
        for item in tests
        if item.get("binary")
    }
    slow_review_document = load_slow_review_document(root)
    slow_reviews = slow_review_document["reviews"]
    provenance_matches = slow_review_provenance_matches(root, timing)
    accepted_reviews = authoritative_slow_reviews(root, timing)
    for summary in runner_summaries:
        for candidate in summary.get("warmReviewCandidates", []):
            stem = candidate.get("binary_stem", "")
            inventory_item = tests_by_stem.get(stem, {})
            candidate["source"] = inventory_item.get("source", "")
            candidate["testClass"] = inventory_item.get("class", "unknown")
            candidate["testClassificationReason"] = inventory_item.get(
                "classificationReason", "no matching source inventory"
            )
            candidate["staticallyDetectedRuntimeCompilerFlow"] = inventory_item.get(
                "staticallyDetectedRuntimeCompilerFlow", False
            )
            review_name = candidate.get("qualified_name", "")
            review = accepted_reviews.get(review_name) or accepted_reviews.get(stem)
            diagnostic_review = slow_reviews.get(review_name) or slow_reviews.get(stem)
            if summary is authoritative_runner and review:
                candidate["warmReview"] = {"status": "reviewed", **review}
            elif diagnostic_review:
                candidate["warmReview"] = {
                    "status": "diagnostic-only",
                    **diagnostic_review,
                }
            else:
                candidate["warmReview"] = {
                    "status": "missing",
                    "classification": "",
                    "justification": "",
                    "followUp": "",
                }

    measured_runner = authoritative_runner or current_runner
    measured_protocol_cases = (
        measured_runner["protocolAwareCases"] if measured_runner else None
    )
    latest_warm_candidates = (
        authoritative_runner.get("warmReviewCandidates", [])
        if authoritative_runner
        else current_runner.get("warmReviewCandidates", []) if current_runner else []
    )
    # An empty candidate set is meaningful only after one coherent clean-cold
    # plus two-warm attempt has passed.  Without authoritative timing, treating
    # ``all([])`` as completion would incorrectly close the 20-second review
    # gate merely because no warm summary exists.
    slow_review_complete = (
        bool(timing.get("complete"))
        and provenance_matches
        and all(
            item.get("warmReview", {}).get("status") == "reviewed"
            for item in latest_warm_candidates
        )
    )

    performance_assessment = {
        "status": (
            "measured-baseline-complete"
            if timing.get("complete") and slow_review_complete
            else "structural-inference-only"
        ),
        "measured": measured_timing(timing),
        "observedStructuralFacts": {
            "testEntries": len(all_specs),
            "nimTestBinaries": len(nim_specs),
            "sourceCases": source_case_count,
            "pureUnitTests": class_counts.get("pure unit", 0),
            "pureUnitConsolidationGroups": len(consolidation_candidates),
            "staticallyDetectedRuntimeCompilerFlowTests": len(helper_compiles),
            "graphOwnedHelperArtifacts": len(parse_graph_owned_artifacts(root)),
        },
        "inferences": [
            (
                "Parallel execution can reduce the serial execution component, "
                "but the exclusive lane and longest dependency chain bound the "
                "achievable wall-time reduction."
            ),
            (
                "Consolidating compatible pure-unit groups should reduce repeated "
                "Nim compilation, link, and process-start overhead while preserving "
                "logical case identity."
            ),
            (
                "Moving test-body helper compilation into graph-owned artifacts "
                "should enable cache reuse and avoid repeated fixture compilation."
            ),
        ],
        "limitations": [
            (
                "No uncontaminated cold or repeated-warm suite timing is available "
                "for this source fingerprint."
            ),
            (
                "Contended or rejected diagnostic attempts are intentionally absent "
                "from measured timing and speedup fields."
            ),
            (
                "No numeric performance improvement may be claimed until the "
                "deferred clean-cold plus two-warm attempt completes."
            ),
        ],
        "deferredMeasurementCommand": (
            "REPROBUILD_BENCH_LIVE=1 REPROBUILD_TEST_THREADS=4 "
            "direnv exec . python3 "
            "scripts/reprobuild_suite_inventory.py --run-suite --clean-first "
            "--warm-runs 2 --suite-timeout-seconds 7200"
        ),
    }

    return {
        # ``generatedAt`` and an absolute ``repoRoot`` are deliberately
        # absent. Spec §16.4 forbids an embedded build timestamp precisely
        # because it makes the document differ on every regeneration even
        # when nothing changed, defeating byte-level comparison; an absolute
        # repo root is the same defect keyed on checkout location instead of
        # wall-clock. ``head``/``branch``/``sourceFingerprint`` below already
        # identify exactly which tree produced this artifact.
        "metadata": {
            "repoRoot": ".",
            "head": git_value(root, "rev-parse", "HEAD"),
            "headShort": git_value(root, "rev-parse", "--short", "HEAD"),
            "branch": git_value(root, "branch", "--show-current"),
            "sourceFingerprint": current_source_fingerprint,
            "status": git_value(root, "status", "--short"),
            "runtime": runtime_metadata() if describe_environment else None,
            "catalogHost": current_catalog_host(),
        },
        "static": {
            "nimTestBinaryCount": len(nim_specs),
            "pythonTestFileCount": len(py_specs),
            "testEntryCount": len(all_specs),
            "sourceCaseCount": source_case_count,
            "measuredProtocolAwareCaseCount": measured_protocol_cases,
            "classificationCounts": class_counts,
            "graphOwnedTestArtifacts": parse_graph_owned_artifacts(root),
        },
        "catalogEnumeration": catalog_enumeration,
        "tests": tests,
        "staticallyDetectedRuntimeCompilerFlows": helper_compiles,
        "runtimeCompilerFlowDetection": {
            "method": (
                "static lexical, explicit-command data-flow, trusted-import, "
                "and reachable local-call-closure analysis"
            ),
            "exhaustive": False,
            "limitations": [
                (
                    "Dynamic dispatch, macro-generated calls, include/re-export "
                    "bindings, and function-value data flow are not resolved."
                ),
                (
                    "A statically detected API flow may take a valid cache-hit "
                    "fast path and avoid launching the compiler on a particular run."
                ),
                (
                    "Normal product-level repro invocations are not inferred to "
                    "compile merely because a selected build could compile a provider."
                ),
            ],
        },
        "pureUnitConsolidationCandidates": consolidation_candidates,
        "timing": timing,
        "runnerSummaries": runner_summaries,
        "performanceAssessment": performance_assessment,
        "slowTestReview": {
            "path": DEFAULT_SLOW_REVIEWS.as_posix(),
            "candidateCount": len(latest_warm_candidates),
            "reviewedCount": sum(
                item.get("warmReview", {}).get("status") == "reviewed"
                for item in latest_warm_candidates
            ),
            "retainedDiagnosticReviewCount": len(slow_reviews),
            "complete": slow_review_complete,
        },
        "footprint": footprint(root) if describe_environment else None,
    }


# ---------------------------------------------------------------------------
# The build-free half of the inventory: its own tracked artifact, and the gate
# that checks it.
#
# WHY THIS EXISTS
#
# `benchmarks/reports/reprobuild-suite-m0-inventory.json` has gone stale six
# times. Every one of those six was an ENTRY-SET change: a test source added
# to `repro_tests.nim`, renamed, or removed. None of them needed a build to
# DETECT -- but the whole artifact needs one to REGENERATE, because the case
# counts in it come from probing each built binary's `--list-json`. So the
# only thing that could have caught the drift was gated behind the one thing
# no contributor runs, and the drift reached `dev` every time.
#
# `scripts/reprobuild-suite-static-case-counts.tsv` sitting beside it has the
# opposite record: current at every commit across the same period, because it
# is a pure source scan and `scripts/check_suite_case_counts.sh` runs it at
# pre-push, in `just lint`, and in two workflows.
#
# The difference is not diligence. It is that one artifact can be regenerated
# in a working tree and the other cannot.
#
# WHY A SEPARATE FILE AND NOT A CHECK ON THE BIG ONE
#
# Because a gate whose only remedy is a four-hour build is a gate people turn
# off. Diffing the build-free half straight out of the tracked full inventory
# would catch every one of the six events -- and would then tell a contributor
# who added one test that their fix is `just test`. Within a week it would be
# running under `--no-verify` and we would have traded a stale artifact for a
# stale artifact plus a disabled hook.
#
# So the document is SPLIT along the build-dependency line. Everything
# derivable from source text alone is written to its own tracked artifact,
# `SOURCE_INVENTORY_PATH`, which `--write-inventory-sources` regenerates in a
# working tree with nothing built -- exactly like the TSV beside it. That file
# is what the cheap gate checks. The catalog-derived remainder stays in the
# full inventory, where it can only be produced by the job that already builds
# everything and is regenerated by that job, never by hand.
#
# WHAT IS DELIBERATELY *NOT* HERE
#
# Anything a built binary reports about itself, and anything about the state of
# the build tree:
#   * `sourceCaseCount` / `countSource` / `catalogSuiteCount` / `catalogCases`
#     -- the authoritative case count comes from `--list-json`, and on this
#     tree 65 sources legitimately disagree with their static scan.
#   * `sourceNewerThanBinary`, `sourceMtime`, `binaryMtime`, `staleBySeconds`,
#     `quarantineReason`, and the whole `catalogEnumeration` block.
#   * `static.sourceCaseCount` and `performanceAssessment...sourceCases`,
#     which sum the above.
#   * `pureUnitConsolidationCandidates[].sourceCaseCount` -- same sum, per
#     group. The group MEMBERSHIP is checked; its case total is not.
#   * `metadata.runtime`, `metadata.sourceFingerprint`, `footprint`, `timing`,
#     `runnerSummaries`, `slowTestReview` -- host and measurement facts.
#
# A reader must not mistake a clean `--check-inventory` for a statement about
# any of those. It says one thing: the entry set, and everything derived from
# source text about each entry, is what the tree declares today.
# ---------------------------------------------------------------------------

SOURCE_INVENTORY_PATH = Path(
    "benchmarks/reports/reprobuild-suite-m0-inventory-sources.json"
)

SOURCE_INVENTORY_REGENERATE_COMMAND = (
    "python3 scripts/reprobuild_suite_inventory.py --write-inventory-sources"
)

# Per-entry fields that are a pure function of `repro_tests.nim` plus the test
# source text. Ordered as `build_inventory` emits them so a projected entry
# reads like the artifact it came from.
SOURCE_INVENTORY_ENTRY_FIELDS = (
    "source",
    "binary",
    "language",
    "owner",
    "defines",
    "requiresReproBinary",
    "targetOs",
    "staticCaseCount",
    "sourceSuiteCount",
    "class",
    "classificationReason",
    "staticallyDetectedRuntimeCompilerFlow",
    "localDependencyShape",
)

# Group fields that are a pure function of the same inputs. `sourceCaseCount`
# is absent on purpose; see the block comment above.
SOURCE_INVENTORY_GROUP_FIELDS = (
    "owner",
    "dependencyShape",
    "defines",
    "targetOs",
    "count",
    "sources",
)

SOURCE_INVENTORY_STRUCTURAL_FACTS = (
    "testEntries",
    "nimTestBinaries",
    "pureUnitTests",
    "pureUnitConsolidationGroups",
    "staticallyDetectedRuntimeCompilerFlowTests",
    "graphOwnedHelperArtifacts",
)


class InventoryProjectionError(ValueError):
    """The tracked artifact is missing a field the projection requires.

    Raised rather than defaulted. A projection that filled in a missing key
    would compare a document that has never heard of a property against one
    that has, and report them equal -- the same "reports green, proves
    nothing" shape this gate exists to remove.
    """


def _require(container: Mapping[str, Any], key: str, where: str) -> Any:
    if key not in container:
        raise InventoryProjectionError(f"{where}: missing required field {key!r}")
    return container[key]


def inventory_source_projection(data: Mapping[str, Any]) -> dict[str, Any]:
    """Reduce an inventory document to its build-free half.

    Applied to BOTH sides of the comparison -- the checked-in artifact and a
    fresh in-memory regeneration -- so there is exactly one definition of what
    "the build-free half" means and no second implementation to drift.
    """
    tests = []
    seen_sources: set[str] = set()
    for item in _require(data, "tests", "inventory"):
        where = f"tests[{item.get('source', '?')}]"
        entry = {
            field: _require(item, field, where)
            for field in SOURCE_INVENTORY_ENTRY_FIELDS
        }
        # REFUSED, not collapsed. `source_inventory_drift` keys both sides by
        # source into a dict, so a document listing the same source twice used
        # to have its earlier copy DISCARDED -- and the gate then passed as
        # long as the surviving copy matched the tree. That is not a
        # hypothetical shape: these artifacts are `-merge` in `.gitattributes`
        # precisely because integrations kept text-merging them, and a
        # duplicated entry is what a union-style resolution of a sorted array
        # produces. The TSV parser beside this one has raised on a repeated
        # source since it was written (`parse_static_case_counts`); this is the
        # same rule for the same reason, in the one function both sides of
        # every comparison pass through.
        if entry["source"] in seen_sources:
            raise InventoryProjectionError(
                f"{where}: source {entry['source']!r} is listed more than "
                "once. A derived artifact has one entry per source; a "
                "duplicate is a merged or hand-edited document, not a "
                "regenerated one. Regenerate it: "
                f"{SOURCE_INVENTORY_REGENERATE_COMMAND}"
            )
        seen_sources.add(entry["source"])
        tests.append(entry)
    tests.sort(key=lambda item: item["source"])

    groups = []
    for group in _require(data, "pureUnitConsolidationCandidates", "inventory"):
        where = f"pureUnitConsolidationCandidates[{group.get('owner', '?')}]"
        groups.append(
            {field: _require(group, field, where) for field in SOURCE_INVENTORY_GROUP_FIELDS}
        )
    groups.sort(key=lambda group: (group["owner"], group["sources"]))

    flows = []
    for flow in _require(data, "staticallyDetectedRuntimeCompilerFlows", "inventory"):
        where = f"staticallyDetectedRuntimeCompilerFlows[{flow.get('source', '?')}]"
        flows.append(
            {
                "source": _require(flow, "source", where),
                "class": _require(flow, "class", where),
                "matches": _require(flow, "matches", where),
            }
        )
    flows.sort(key=lambda flow: flow["source"])
    # REDACTED HERE, in the projection, and nowhere else. A runtime-flow match
    # carries the SNIPPET it was found in, and a snippet can quote an absolute
    # path from the test's own fixture setup -- a developer's home directory,
    # a nix store path. `write_inventory` already redacts the big artifact for
    # exactly that reason; doing it in the projection puts the rule in the one
    # function both tracked artifacts and every comparison pass through, so
    # the gate cannot fail merely because one side was redacted and the other
    # was not. That is not hypothetical: it is how this was found.
    #
    # Idempotent, which is what makes it safe to apply to an already-redacted
    # document: `redact_absolute_paths` rewrites an absolute path to
    # `<abs>/<basename>`, which is no longer absolute.
    #
    # Credential-shaped text in a snippet is redacted here for the same
    # reason and with the same idempotence (`redact_credentials_deep` leaves
    # `<redacted>` alone), so this artifact passes
    # `scripts/check_report_credentials.py` like the full inventory does.
    flows = redact_credentials_deep(redact_absolute_paths_deep(flows))

    static = _require(data, "static", "inventory")
    # IDEMPOTENT: projecting a projection yields the same document. The full
    # inventory nests the structural facts under `performanceAssessment`; the
    # projected artifact hoists them to the top, because the rest of that
    # block is inference prose about timing that has no place in a gated file.
    # Accepting both is what lets `load_source_inventory` read the tracked
    # artifact back through the SAME validator that produced it, so a
    # hand-edited or truncated file fails on a missing field instead of
    # quietly comparing equal.
    if "performanceAssessment" in data:
        facts = _require(
            data["performanceAssessment"],
            "observedStructuralFacts",
            "performanceAssessment",
        )
    else:
        facts = _require(data, "observedStructuralFacts", "inventory")
    return {
        "static": {
            "nimTestBinaryCount": _require(static, "nimTestBinaryCount", "static"),
            "pythonTestFileCount": _require(static, "pythonTestFileCount", "static"),
            "testEntryCount": _require(static, "testEntryCount", "static"),
            "classificationCounts": _require(static, "classificationCounts", "static"),
            "graphOwnedTestArtifacts": _require(
                static, "graphOwnedTestArtifacts", "static"
            ),
        },
        "observedStructuralFacts": {
            name: _require(facts, name, "observedStructuralFacts")
            for name in SOURCE_INVENTORY_STRUCTURAL_FACTS
        },
        "tests": tests,
        "staticallyDetectedRuntimeCompilerFlows": flows,
        "pureUnitConsolidationCandidates": groups,
    }


def source_inventory(root: Path) -> dict[str, Any]:
    """Regenerate the build-free half of the inventory from the tree alone.

    No compiler, no nix, no built test binaries, no build directory: it runs
    the same `build_inventory` the tracked artifact comes from, with the
    binary probe switched off and the host description skipped, and keeps only
    the fields the projection admits.
    """
    return inventory_source_projection(
        build_inventory(
            root,
            None,
            use_catalog=False,
            use_catalog_cache=False,
            describe_environment=False,
        )
    )


def render_source_inventory(document: Mapping[str, Any]) -> str:
    """Serialize the tracked build-free artifact.

    `sort_keys` and a trailing newline for the same reason the TSV beside it
    is sorted: this file is reviewed as a diff, and a key-order change that
    rewrote it whole would bury the one line that moved. No timestamp, no
    absolute path, no host detail -- see the projection, which admits none.
    """
    return json.dumps(document, indent=2, sort_keys=True) + "\n"


def write_source_inventory(
    root: Path, document: Mapping[str, Any] | None = None
) -> Path:
    """Write the tracked build-free artifact. No build, no compiler, no nix.

    `newline="\\n"` is load-bearing on Windows for the same reason it is in
    `write_static_case_counts`: without it every line of a tracked file is
    rewritten with CRLF and the real change is unreviewable.
    """
    if document is None:
        document = source_inventory(root)
    path = root / SOURCE_INVENTORY_PATH
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        render_source_inventory(document), encoding="utf-8", newline="\n"
    )
    return path


def load_source_inventory(root: Path) -> dict[str, Any]:
    """Read the tracked build-free artifact back, through the projection.

    Passed through `inventory_source_projection` rather than used raw so a
    hand-edited or truncated file fails loudly on a missing field instead of
    comparing equal to nothing.
    """
    return inventory_source_projection(
        json.loads((root / SOURCE_INVENTORY_PATH).read_text(encoding="utf-8"))
    )


def load_tracked_inventory(root: Path) -> dict[str, Any]:
    path = root / DEFAULT_JSON
    return json.loads(path.read_text(encoding="utf-8"))


def current_catalog_host() -> dict[str, str]:
    """Stable OS/CPU identity for the platform-dependent binary catalog."""
    os_name = {"darwin": "darwin", "linux": "linux", "win32": "windows"}.get(
        sys.platform, sys.platform
    )
    machine = platform.machine().lower()
    cpu = {"amd64": "x86_64", "aarch64": "arm64"}.get(machine, machine)
    return {"os": os_name, "cpu": cpu}


def catalog_currency_projection(
    document: Mapping[str, Any],
    platform_cases: Mapping[str, Mapping[str, set[str]]],
    quarantine_by_os: Mapping[str, Mapping[str, str]],
) -> dict[str, tuple[str, int]]:
    """Remove only explicitly pinned platform cases from each binary count.

    The inventory's catalog is measured on one host. Comparing its raw total
    on another host cannot work: compile-time gates register different cases.
    The exact per-source case ledger is the normalization oracle. Subtracting
    that host's named exclusive cases leaves the common cases, which must
    agree PER SOURCE on both platforms. A new platform-conditioned source or
    renamed case is rejected separately by the ledger's declaration census and
    exact live-name assertions; this is never an exemption for gated sources.

    Quarantines are likewise exact, named platform facts. Only those entries
    are normalized to catalog provenance, with zero common cases. Unexpected
    exclusions fail before any normalization. All other provenance is retained.
    """
    metadata = document.get("metadata")
    host = metadata.get("catalogHost") if isinstance(metadata, Mapping) else None
    if not isinstance(host, dict) or set(host) != {"os", "cpu"}:
        raise ValueError("inventory metadata.catalogHost must name its OS and CPU")
    if host not in (
        {"os": "linux", "cpu": "x86_64"},
        {"os": "darwin", "cpu": "arm64"},
    ):
        raise ValueError(f"no exact platform case ledger for catalog host {host!r}")
    os_name = host["os"]
    expected_quarantine = dict(quarantine_by_os[os_name])
    actual_quarantine = {
        item["source"]: item["reason"]
        for item in document["catalogEnumeration"]["quarantine"]
    }
    if actual_quarantine != expected_quarantine:
        raise ValueError(
            f"{os_name} quarantine differs from its pinned membership: "
            f"expected {expected_quarantine!r}, got {actual_quarantine!r}"
        )
    result = {}
    count_sources: dict[str, int] = {}
    for item in document["tests"]:
        source = item["source"]
        if source in result:
            raise ValueError(f"duplicate catalog source {source}")
        count_sources[item["countSource"]] = count_sources.get(item["countSource"], 0) + 1
        count = item["sourceCaseCount"]
        provenance = item["countSource"]
        if source in expected_quarantine:
            if count != 0 or provenance != "quarantined":
                raise ValueError(f"{source}: quarantined source contributes cases")
            provenance = "catalog"
        if source in platform_cases:
            count -= len(platform_cases[source][os_name])
        if count < 0:
            raise ValueError(f"{source}: catalog lacks pinned {os_name} cases")
        result[source] = (provenance, count)
    if count_sources != document["catalogEnumeration"]["countSourceCounts"]:
        raise ValueError("inventory countSourceCounts does not count its entries")
    if not set(expected_quarantine) <= set(result):
        raise ValueError("inventory omits pinned quarantine sources")
    if not set(platform_cases) <= set(result):
        raise ValueError("inventory omits pinned platform case sources")
    if sum(item["sourceCaseCount"] for item in document["tests"]) != document["static"]["sourceCaseCount"]:
        raise ValueError("inventory sourceCaseCount does not sum its entries")
    return result


def source_inventory_drift(
    recorded: Mapping[str, Any], measured: Mapping[str, Any]
) -> dict[str, Any]:
    """Classify artifact-vs-tree disagreement by DIRECTION, as the TSV gate does.

    Sources that LEFT the artifact's view of the suite are reported apart from
    sources that joined it, because a source the artifact still lists and the
    tree no longer declares is the dangerous direction.
    """
    recorded_tests = {item["source"]: item for item in recorded["tests"]}
    measured_tests = {item["source"]: item for item in measured["tests"]}
    lost = sorted(set(recorded_tests) - set(measured_tests))
    gained = sorted(set(measured_tests) - set(recorded_tests))
    changed: list[dict[str, Any]] = []
    for source in sorted(set(recorded_tests) & set(measured_tests)):
        fields = [
            {
                "field": field,
                "recorded": recorded_tests[source][field],
                "measured": measured_tests[source][field],
            }
            for field in SOURCE_INVENTORY_ENTRY_FIELDS
            if recorded_tests[source][field] != measured_tests[source][field]
        ]
        if fields:
            changed.append({"source": source, "fields": fields})
    sections = [
        name
        for name in (
            "static",
            "observedStructuralFacts",
            "staticallyDetectedRuntimeCompilerFlows",
            "pureUnitConsolidationCandidates",
        )
        if recorded[name] != measured[name]
    ]
    return {
        "lostSources": lost,
        "gainedSources": gained,
        "changedSources": changed,
        "changedSections": sections,
        "recordedEntryCount": len(recorded_tests),
        "measuredEntryCount": len(measured_tests),
        "clean": not (lost or gained or changed or sections),
    }


def format_source_inventory_drift(drift: Mapping[str, Any]) -> str:
    if drift["clean"]:
        return ""
    lines = [
        f"{SOURCE_INVENTORY_PATH} disagrees with the tree "
        f"({drift['recordedEntryCount']} entries recorded vs "
        f"{drift['measuredEntryCount']} declared).",
        "",
    ]
    if drift["lostSources"]:
        lines.append(
            "RECORDED BUT NO LONGER DECLARED — the artifact still describes "
            "these sources, and repro_tests.nim does not:"
        )
        lines.extend(f"  - {source}" for source in drift["lostSources"])
        lines.append("")
    if drift["gainedSources"]:
        lines.append("declared but absent from the artifact:")
        lines.extend(f"  + {source}" for source in drift["gainedSources"])
        lines.append("")
    if drift["changedSources"]:
        lines.append("sources whose recorded description no longer matches:")
        for item in drift["changedSources"]:
            lines.append(f"  ! {item['source']}")
            for field in item["fields"]:
                lines.append(
                    f"      {field['field']}: {field['recorded']!r} "
                    f"-> {field['measured']!r}"
                )
        lines.append("")
    if drift["changedSections"]:
        lines.append(
            "aggregate sections that no longer match: "
            + ", ".join(drift["changedSections"])
        )
        lines.append("")
    # The remedy is one command and needs nothing built. That is the whole
    # reason this half is a separate file, and it belongs where the failure is
    # read rather than in a design note -- a contributor who has to go looking
    # for the fix is a contributor who reaches for `--no-verify`.
    lines.extend(
        [
            "If every line above is intended, regenerate the artifact and "
            "commit the diff. It is a",
            "source scan: no build, no compiler, no nix.",
            f"  {SOURCE_INVENTORY_REGENERATE_COMMAND}",
        ]
    )
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Drift attribution (`--attribute-to REV`)
# ---------------------------------------------------------------------------
#
# WHY. The two checks above name every stale source, and say nothing about
# whether the change being checked put it there. When the mainline itself went
# stale, every push and pull request after it was refused naming files its
# author had never touched (reprobuild-pm issue 2026-10-01: three foreign files
# on PR #478 and on five consecutive `dev` commits), and people learned to read
# the job as noise. That is the seventh such event; the refusal has to say
# which lines are the pusher's.
#
# HOW. Measure the SAME drift at REV -- REV's recorded artifact against a scan
# of REV's tree, with this script's own functions -- and split the tree's drift
# by identity: an item REV's drift lists identically is inherited, anything
# else (including a source REV had at `16 -> 17` that is now `16 -> 18`) was
# introduced. Only on drift: a green tree pays nothing.
#
# WHAT IT DOES NOT DO. Change the verdict. The tree being published is stale
# either way and the remedy is the same one command; attribution only says
# whose staleness it is, so a pusher can tell their own lines from inherited
# ones without having to diff two revisions by hand.

ATTRIBUTION_SCANNER_PATH = Path("scripts/reprobuild_suite_inventory.py")

STATIC_DRIFT_ITEM_KEYS = (
    "lostSources",
    "decreased",
    "gainedSources",
    "increased",
    "relabelled",
)
SOURCE_INVENTORY_DRIFT_ENTRY_KEYS = (
    "lostSources",
    "gainedSources",
    "changedSources",
)


class AttributionUnavailable(Exception):
    """Attribution cannot be computed reliably; the message says why."""


def _partition_drift_items(
    head: Mapping[str, Any], base: Mapping[str, Any], keys: tuple[str, ...]
) -> dict[str, dict[str, list[Any]]]:
    introduced: dict[str, list[Any]] = {key: [] for key in keys}
    inherited: dict[str, list[Any]] = {key: [] for key in keys}
    for key in keys:
        already = list(base.get(key, ()))
        for item in head.get(key, ()):
            (inherited if item in already else introduced)[key].append(item)
    return {"introduced": introduced, "inherited": inherited}


def attribute_static_case_count_drift(
    head: Mapping[str, Any], base: Mapping[str, Any]
) -> dict[str, dict[str, list[Any]]]:
    """Split a `static_case_count_drift` into introduced and inherited items.

    An item is inherited only when `base` lists it IDENTICALLY: base
    `(src, 16, 17)` and head `(src, 16, 18)` is introduced, because this
    change moved the source further. Items only `base` lists (fixed since) are
    not reported in either partition.
    """
    return _partition_drift_items(head, base, STATIC_DRIFT_ITEM_KEYS)


def attribute_source_inventory_drift(
    head: Mapping[str, Any], base: Mapping[str, Any]
) -> dict[str, dict[str, list[Any]]]:
    """Split a `source_inventory_drift` into introduced and inherited items.

    Entry-level items compare whole (a changed source by its full field-diff
    list). An aggregate section is inherited only when `base` lists it too
    AND every entry-level item is inherited: the aggregates are sums over the
    entries, so once this change moved any entry it has a share in every
    section that moved with it.
    """
    result = _partition_drift_items(
        head, base, SOURCE_INVENTORY_DRIFT_ENTRY_KEYS
    )
    entries_inherited = not any(result["introduced"].values())
    base_sections = list(base.get("changedSections", ()))
    result["introduced"]["changedSections"] = []
    result["inherited"]["changedSections"] = []
    for section in head.get("changedSections", ()):
        side = (
            "inherited"
            if entries_inherited and section in base_sections
            else "introduced"
        )
        result[side]["changedSections"].append(section)
    return result


def _static_drift_item_line(key: str, item: Any) -> str:
    if key == "lostSources":
        return f"- {item} (no longer declared)"
    if key == "gainedSources":
        return f"+ {item} (new source)"
    if key == "relabelled":
        source, was, now = item
        return f"! {source}: language {was} -> {now}"
    source, was, now = item
    return f"{'+' if now > was else '-'} {source}: {was} -> {now} ({now - was:+d})"


def _source_inventory_drift_item_line(key: str, item: Any) -> str:
    if key == "lostSources":
        return f"- {item} (recorded but no longer declared)"
    if key == "gainedSources":
        return f"+ {item} (declared but absent from the artifact)"
    if key == "changedSources":
        fields = ", ".join(field["field"] for field in item["fields"])
        return f"! {item['source']}: {fields}"
    return f"~ aggregate section {item}"


def format_drift_attribution(
    partition: Mapping[str, Mapping[str, list[Any]]],
    keys: tuple[str, ...],
    item_line: Any,
    base_label: str,
    regenerate_command: str,
) -> str:
    """Render a partition as the labelled block printed after the drift text."""
    lines = [f"attribution against {base_label}:"]
    introduced = [
        item_line(key, item) for key in keys for item in partition["introduced"][key]
    ]
    inherited = [
        item_line(key, item) for key in keys for item in partition["inherited"][key]
    ]
    if introduced:
        lines.append("  introduced by this change:")
        lines.extend(f"    {line}" for line in introduced)
    if inherited:
        lines.append(
            f"  already stale at {base_label} (this change did not put these "
            "there):"
        )
        lines.extend(f"    {line}" for line in inherited)
    if not introduced:
        # Said plainly, because the reader who sees ONLY inherited lines is the
        # one about to dismiss the whole job: the refusal still stands, and
        # the fix is still theirs to carry if they want to publish this tree.
        lines.extend(
            [
                f"  This change introduced none of the drift above; all of it "
                f"was already stale at {base_label}.",
                "  The tree being published is still stale, so the verdict "
                "stands and the remedy is the same one command:",
                f"    {regenerate_command}",
            ]
        )
    return "\n".join(lines)


def _attribution_git(root: Path, *args: str) -> subprocess.CompletedProcess:
    # GIT_INDEX_FILE / GIT_WORK_TREE are dropped: a hook may run with them set
    # for the checkout being pushed, and `worktree add` must not write the
    # temporary tree's index into it.
    env = {
        key: value
        for key, value in os.environ.items()
        if key not in ("GIT_INDEX_FILE", "GIT_WORK_TREE")
    }
    return subprocess.run(
        ["git", *args], cwd=root, capture_output=True, text=True, env=env
    )


def resolve_attribution_base(root: Path, rev: str) -> tuple[str, str]:
    """Return `(sha, short sha)` for REV, or raise `AttributionUnavailable`.

    Refuses when the scanner differs between REV and the one running now. The
    base drift is measured with THIS scanner against an artifact REV's scanner
    wrote, so a scanner edit in the range would surface at REV as drift and
    be mis-reported as inherited -- precisely the drift this change caused.
    """
    resolved = _attribution_git(
        root, "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}"
    )
    if resolved.returncode != 0 or not resolved.stdout.strip():
        raise AttributionUnavailable(f"{rev!r} does not resolve to a commit here")
    sha = resolved.stdout.strip()
    short = _attribution_git(root, "rev-parse", "--short", sha).stdout.strip()
    short = short or sha[:12]
    running = Path(__file__).resolve()
    tracked = root / ATTRIBUTION_SCANNER_PATH
    if tracked.is_file() and tracked.resolve() == running:
        # `git diff` rather than a byte compare so a CRLF checkout of an
        # unchanged scanner is not reported as a scanner change.
        diff = _attribution_git(
            root, "diff", "--quiet", sha, "--", str(ATTRIBUTION_SCANNER_PATH)
        )
        same = diff.returncode == 0
        if diff.returncode not in (0, 1):
            raise AttributionUnavailable(
                f"could not compare {ATTRIBUTION_SCANNER_PATH} with {short}: "
                + first_line(diff.stderr)
            )
    else:
        # Run against another tree (`--repo-root`): what matters is the
        # scanner actually executing, so compare its bytes with REV's blob.
        shown = subprocess.run(
            ["git", "show", f"{sha}:{ATTRIBUTION_SCANNER_PATH.as_posix()}"],
            cwd=root,
            capture_output=True,
        )
        same = shown.returncode == 0 and shown.stdout == running.read_bytes()
    if not same:
        raise AttributionUnavailable(
            f"{ATTRIBUTION_SCANNER_PATH} differs between {short} and the scanner "
            "running now, so drift measured at "
            f"{short} would not be comparable"
        )
    return sha, short


@contextlib.contextmanager
def materialized_revision(root: Path, sha: str):
    """Yield a temporary detached worktree of `sha`; always removed after.

    The `finally` covers exceptions and KeyboardInterrupt alike: a leaked
    worktree is registered in the user's repository and outlives this run.
    """
    scratch = Path(tempfile.mkdtemp(prefix="suite-drift-attribution-"))
    tree = scratch / "tree"
    try:
        added = _attribution_git(
            root, "worktree", "add", "--detach", "--quiet", str(tree), sha
        )
        if added.returncode != 0:
            raise AttributionUnavailable(
                "could not create a worktree of "
                f"{sha[:12]}: {first_line(added.stderr)}"
            )
        yield tree
    finally:
        _attribution_git(root, "worktree", "remove", "--force", str(tree))
        _attribution_git(root, "worktree", "prune")
        shutil.rmtree(scratch, ignore_errors=True)


def _static_drift_at(tree: Path) -> tuple[dict[str, Any], str | None]:
    measured = static_case_counts(tree)
    try:
        recorded = load_static_case_counts(tree)
    except (OSError, ValueError) as error:
        return static_case_count_drift({}, {}), (
            f"{STATIC_CASE_COUNTS_PATH} is unreadable there ({error})"
        )
    return static_case_count_drift(recorded, measured), None


def _source_inventory_drift_at(tree: Path) -> tuple[dict[str, Any], str | None]:
    measured = source_inventory(tree)
    try:
        recorded = load_source_inventory(tree)
    except (OSError, ValueError, InventoryProjectionError) as error:
        empty = {key: [] for key in SOURCE_INVENTORY_DRIFT_ENTRY_KEYS}
        empty["changedSections"] = []
        return empty, f"{SOURCE_INVENTORY_PATH} is unreadable there ({error})"
    return source_inventory_drift(recorded, measured), None


ATTRIBUTION_KINDS: dict[str, tuple[Any, Any, tuple[str, ...], Any, str]] = {
    "static": (
        _static_drift_at,
        attribute_static_case_count_drift,
        STATIC_DRIFT_ITEM_KEYS,
        _static_drift_item_line,
        STATIC_CASE_COUNTS_REGENERATE_COMMAND,
    ),
    "inventory": (
        _source_inventory_drift_at,
        attribute_source_inventory_drift,
        SOURCE_INVENTORY_DRIFT_ENTRY_KEYS + ("changedSections",),
        _source_inventory_drift_item_line,
        SOURCE_INVENTORY_REGENERATE_COMMAND,
    ),
}


def report_drift_attribution(
    root: Path, rev: str, head: Mapping[str, Any], kind: str
) -> str:
    """Return the attribution block for `head`, or one `note:` line.

    Never raises for an attribution failure (KeyboardInterrupt still
    propagates, after the worktree is removed): the drift text and the
    verdict are already decided, and attribution is an annotation on them.
    """
    drift_at, attribute, keys, item_line, regenerate = ATTRIBUTION_KINDS[kind]
    try:
        sha, short = resolve_attribution_base(root, rev)
        with materialized_revision(root, sha) as tree:
            try:
                base, unreadable = drift_at(tree)
            except (Exception, SystemExit) as error:  # noqa: BLE001
                # `parse_repro_tests` signals a malformed table with
                # SystemExit; at REV that is a reason to skip attribution,
                # not to end this process.
                raise AttributionUnavailable(
                    f"could not measure the drift at {short}: {error}"
                ) from None
    except AttributionUnavailable as error:
        return f"note: drift attribution skipped: {error}."
    block = format_drift_attribution(
        attribute(head, base), keys, item_line, short, regenerate
    )
    if unreadable:
        block = (
            f"note: at {short}, {unreadable}; treating its drift as empty, so "
            "every item below counts as introduced.\n" + block
        )
    return block


def md_table(headers: list[str], rows: list[list[str]]) -> list[str]:
    out = ["| " + " | ".join(headers) + " |", "| " + " | ".join(["---"] * len(headers)) + " |"]
    for row in rows:
        out.append("| " + " | ".join(cell.replace("\n", " ") for cell in row) + " |")
    return out


def fmt_ms(value: int | float | None) -> str:
    if value is None:
        return "not measured"
    seconds = float(value) / 1000.0
    if seconds >= 60:
        return f"{seconds / 60.0:.2f} min ({int(value)} ms)"
    return f"{seconds:.2f} s ({int(value)} ms)"


def failure_excerpt(item: dict[str, Any], max_len: int = 220) -> str:
    # Order matters: prefer the case's OWN account over free-form output.
    #
    # A per-case child runs `<binary> --run "<case>"`, which puts the
    # unittest fork into pmRun -- a mode that registers no console
    # formatter -- so the child prints nothing and `stdout` is empty for
    # every ordinary assertion failure. Reading only stdout/stderr
    # therefore rendered a BLANK excerpt for exactly the failures a
    # reader opens this report to understand, while still filling in for
    # the runner-synthesised harness-fault text. `checkpoints`,
    # `exception` and `harness_error` come from the result document and
    # are the only channels a per-case failure has.
    parts = [
        "\n".join(item.get("checkpoints") or []),
        item.get("exception") or "",
        item.get("harness_error") or "",
        item.get("stdout") or "",
        item.get("stderr") or "",
    ]
    output = "\n".join(part for part in parts if part)
    if not output:
        return ""
    lines = [line.strip() for line in output.splitlines() if line.strip()]
    interesting = [
        line
        for line in lines
        if "Check failed:" in line
        or "Unhandled exception:" in line
        or "Error:" in line
        or "FAILED" in line
        or "Additional info:" in line
    ]
    selected = interesting[-3:] if interesting else lines[-3:]
    excerpt = " / ".join(selected)
    if len(excerpt) > max_len:
        excerpt = excerpt[: max_len - 3] + "..."
    return excerpt.replace("|", "\\|")


FAILURE_SECTION_GROUPS = (
    ("failedTests", "Tests that ran and failed."),
    (
        "harnessErrorTests",
        "Cases the harness could not run (ERROR). These are statements "
        "about the run, not about the tree; each one still fails the run.",
    ),
    (
        "unrecognizedStatusTests",
        "Cases reporting a status this runner does not recognise "
        "(a protocol violation in the test binary).",
    ),
)


def captured_output_cell(record: Mapping[str, Any]) -> str:
    """The digests of a reduced record's captured output, for a table cell."""
    digests = record.get("capturedOutput")
    if not isinstance(digests, Mapping) or not digests:
        return "none"
    return "; ".join(
        f"{field}: {digest.get('bytes')} bytes, sha256 {str(digest.get('sha256', ''))[:16]}"
        for field, digest in sorted(digests.items())
        if isinstance(digest, Mapping)
    )


def render_failed_tests_section(
    latest_runner: dict[str, Any] | None,
    detail_path: str = DEFAULT_CASE_CATALOG.as_posix(),
) -> list[str]:
    """Render "## Failed Tests" covering EVERY non-passing outcome.

    `summarize_runner` deliberately splits the runner's three non-passing
    outcomes -- FAIL (the case ran and failed), ERROR (the harness could
    not obtain a verdict) and an unrecognized status (a protocol
    violation) -- because they demand different responses. This section
    used to render `failedTests` alone, so a run that exited NON-ZERO
    purely on harness errors printed "No failed tests were reported" into
    the tracked baseline, and `harnessErrorTests` /
    `unrecognizedStatusTests` rendered nowhere at all. The split closed a
    hole in the runner and opened the same green-over-red hole one layer
    up, in the artifact a reader actually reads.

    The "nothing to report" sentence is now owed to all three groups
    being empty, so a green sentence can never outrank a red run.

    Split out of `render_report` so this rule can be asserted directly
    rather than through a full inventory build.

    No case's text is rendered here. This section used to carry an excerpt
    of each case's checkpoints, exception, harness error and output, which
    put whatever a failing test printed into the tracked report. A row now
    names the case, its status, a fixed `failureCategory` and the digests
    of its captured output; the text is in the build-local case catalog
    (``detail_path``), and `render_environment_report` renders the
    excerpts there.
    """
    lines: list[str] = ["## Failed Tests", ""]
    if not latest_runner:
        lines.append(
            "No runner summary is available, so failed-test details are "
            "not measured."
        )
        return lines
    rendered_any = False
    for key, caption in FAILURE_SECTION_GROUPS:
        items = latest_runner.get(key) or []
        if not items:
            continue
        rendered_any = True
        lines.append(caption)
        lines.append("")
        rows = []
        for item in items:
            # Reduced here as well as in `split_case_catalog`, so this
            # tracked section never renders a case's text, whatever it is
            # handed.
            record = tracked_runner_record(item)
            rows.append(
                [
                    record.get("qualified_name", ""),
                    record.get("binary_stem", ""),
                    fmt_ms(record.get("duration_ms")),
                    record.get("status", ""),
                    record.get("failureCategory", ""),
                    captured_output_cell(record),
                ]
            )
        lines.extend(
            md_table(
                ["Test", "Binary", "Duration", "Status", "Category", "Captured output"],
                rows,
            )
        )
        lines.append("")
    if rendered_any:
        lines.append(
            "A case's captured output is not copied into this tracked report: "
            "it is named by the SHA-256 and length of its bytes, and the text "
            f"is in the build-local, untracked `{detail_path}` "
            "(`capturedOutput`)."
        )
        lines.append("")
    if not rendered_any:
        lines.append(
            "No failed tests, harness errors or unrecognized statuses were "
            "reported in the latest runner summary."
        )
    return lines


def split_case_catalog(
    data: dict[str, Any],
    case_catalog_path: Path,
    environment_report_path: Path = DEFAULT_ENVIRONMENT_REPORT,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Separate the tracked inventory from the build-local case detail.

    Returns ``(tracked, detail)``. The in-memory ``data`` is left untouched
    so callers that need the full structure (the inventory's own tests,
    which assert per-case identity against each binary's ``--list``) keep
    seeing it.

    The tracked half retains everything the suite's gates depend on and that
    is stable across checkout paths: per-source `sourceCaseCount`,
    `staticCaseCount`, `countSource`, `catalogSuiteCount`, the enumerated
    quarantine with reason codes, the classification aggregates and totals.

    The detail half carries the per-case protocol fields — `bodyHash`,
    `group`, `tags`, `threadsRequired`, `xfail`, `deterministic`, `line`,
    `column` and the case names. See DEFAULT_CASE_CATALOG for why that half
    must not be tracked.

    The detail half ALSO carries every measurement that is a property of the
    machine rather than of the tree, because the tracked artifact claims
    byte-level reproducibility and these fields silently broke that claim:

    * ``footprint`` — a ``du`` over ``build/bin``, ``build/test-bin`` and
      ``build/nimcache`` (multi-GiB). It changes on every build, so the
      tracked artifact changed on every build.
    * ``metadata.runtime.environment`` — ``/nix/store/...`` values, absolute
      and per-evaluation. Not under the repo root, so a guard that only
      looked for ``$REPO_ROOT`` never saw them.
    * ``metadata.runtime.host`` — kernel and glibc version, CPU count.
    * ``metadata.runtime.tools`` — git/nim/nix/python versions.
    * ``metadata.runtime.sourceCheckouts`` — absolute sibling checkout paths
      and their working-tree status.

    What survives into the tracked half from that block is the part that is
    a fact about the *inputs* rather than the *host*: each external
    checkout's revision, keyed by name, with no path.

    And the detail half carries the text each runner record's case produced
    (``stdout``, ``runner_diagnosis``, checkpoints, exception, ...), under
    ``capturedOutput``. The tracked half keeps only its digest and a failure
    category (``tracked_runner_record``), and every string it keeps goes
    through ``redact_credentials_deep``.
    """
    tracked = dict(data)
    tracked_tests: list[dict[str, Any]] = []
    sources: dict[str, Any] = {}
    for item in data.get("tests", []):
        entry = dict(item)
        cases = entry.pop("catalogCases", None)
        if cases is not None:
            sources[entry["source"]] = {
                "binary": entry.get("binary", ""),
                "caseCount": len(cases),
                "cases": cases,
            }
        tracked_tests.append(entry)
    tracked["tests"] = tracked_tests

    catalog_enumeration = dict(tracked.get("catalogEnumeration", {}))
    if catalog_enumeration:
        catalog_enumeration["caseDetailPath"] = case_catalog_path.as_posix()
        catalog_enumeration["caseDetailTracked"] = False
        catalog_enumeration["caseDetailUntrackedReason"] = (
            "bodyHash is a function of the project's absolute path "
            "(campaign defect #52), so tracking per-case detail would "
            "rewrite every hash per checkout path and defeat byte-level "
            "catalog diffing"
        )
        tracked["catalogEnumeration"] = catalog_enumeration

    # --- host-dependent halves move out of the tracked document ----------
    build_footprint = tracked.pop("footprint", None)
    metadata = dict(tracked.get("metadata", {}))
    runtime = dict(metadata.pop("runtime", {}) or {})
    checkouts = runtime.get("sourceCheckouts", {}) or {}
    metadata["sourceCheckoutRevisions"] = {
        name: {
            "head": entry.get("head", ""),
            "branch": entry.get("branch", ""),
            "dirty": bool(entry.get("dirty", False)),
        }
        for name, entry in sorted(checkouts.items())
    }
    # ``git status --short`` names every dirty path in the checkout that
    # generated the run. This repository is public and this artifact is
    # tracked, so a regeneration from a working tree would publish local
    # scratch filenames verbatim. Only the fact of dirtiness is a property of
    # the run worth recording; the file list is not. Same reduction the
    # sibling checkouts above already get.
    repo_status = metadata.pop("status", "")
    metadata["dirty"] = repo_status not in ("", "unknown")
    metadata["runtimeDetailPath"] = case_catalog_path.as_posix()
    metadata["environmentReportPath"] = environment_report_path.as_posix()
    metadata["runtimeDetailTracked"] = False
    metadata["runtimeDetailReason"] = (
        "footprint, host, tool versions, the recorded environment and the "
        "sibling-checkout paths are properties of the machine and of the "
        "moment, not of the tree; keeping them here made the tracked "
        "artifact differ on every build and every host, which is the defect "
        "spec §16.4 forbids for an embedded build timestamp"
    )
    tracked["metadata"] = metadata

    detail = {
        "schema": CASE_CATALOG_SCHEMA,
        "tracked": False,
        "note": (
            "Build-local artifact. NOT tracked in git: bodyHash depends on "
            "the absolute project path (campaign defect #52), so these "
            "values are comparable only within one fixed checkout path. "
            "Once #52 is fixed this becomes the input to M6 cross-host "
            "catalog diffing. This artifact also holds the host-dependent "
            "measurements (footprint, environment, host, tools, checkout "
            "paths) that must not enter the tracked inventory."
        ),
        "head": data.get("metadata", {}).get("head", ""),
        "sourceFingerprint": data.get("metadata", {}).get(
            "sourceFingerprint", ""
        ),
        "retainedCaseFields": list(CATALOG_CASE_FIELDS),
        "sourceCount": len(sources),
        "caseCount": sum(item["caseCount"] for item in sources.values()),
        "sources": sources,
        "runtime": runtime,
        "footprint": build_footprint,
        # The text the tracked half leaves out of each runner record, with
        # the digests the tracked record carries in its place.
        "capturedOutput": captured_output_detail(data),
        # The same for each quarantined binary's `--list-json` probe.
        "catalogProbeOutput": catalog_probe_output_detail(data),
    }
    # The tracked half keeps a digest and a failure category of each case's
    # captured output, never the text (see TRACKED_RUNNER_RECORD_FIELDS), and
    # a digest and the probe status of what a quarantined binary printed
    # (TRACKED_QUARANTINE_FIELDS).
    if "timing" in tracked:
        tracked["timing"] = tracked_timing(tracked["timing"])
    if isinstance(tracked.get("runnerSummaries"), list):
        tracked["runnerSummaries"] = [
            tracked_runner_summary(summary) for summary in tracked["runnerSummaries"]
        ]
    if "catalogEnumeration" in tracked:
        tracked["catalogEnumeration"] = tracked_catalog_enumeration(
            tracked["catalogEnumeration"]
        )
    # Enforced by construction, not by remembering: whatever any future
    # field carries, the tracked half leaves with no absolute path and no
    # credential-shaped text in it.
    tracked = redact_absolute_paths_deep(tracked)
    tracked = redact_credentials_deep(tracked)
    return tracked, detail


def render_catalog_enumeration(data: dict[str, Any]) -> list[str]:
    """Render the case-enumeration provenance and the quarantine list.

    The quarantine is enumerated in full, never summarized to a number: it is
    the mechanism by which a binary that cannot enumerate stays visible and
    shrinkable instead of silently contributing a zero or an unlabelled
    static count.
    """
    catalog = data.get("catalogEnumeration")
    lines: list[str] = ["## Case Enumeration Provenance", ""]
    if not catalog:
        lines.extend(["Not recorded in this inventory.", ""])
        return lines

    if not catalog.get("enabled", True):
        lines.append(
            "Catalog enumeration was DISABLED for this run (`--no-catalog`); "
            "every count below comes from the static source scan."
        )
        lines.append("")

    counts = catalog.get("countSourceCounts", {})
    lines.append(
        "Case counts come from each built binary's `--list-json` catalog "
        "(spec §3.2/§6.5). The static source scan is a labelled fallback only: "
        "it sums every `when`/`else` branch and cannot see cases declared "
        "through wrapper templates."
    )
    lines.append("")
    lines.extend(
        md_table(
            ["Count source", "Test entries", "Meaning"],
            [
                [
                    "catalog",
                    str(counts.get("catalog", 0)),
                    "authoritative: enumerated from the built binary",
                ],
                [
                    "static",
                    str(counts.get("static", 0)),
                    "Python file, or probing disabled; counted by source scan",
                ],
                [
                    "missing-binary",
                    str(counts.get("missing-binary", 0)),
                    "Nim source with no built binary; counted by source scan",
                ],
                [
                    "quarantined",
                    str(counts.get("quarantined", 0)),
                    "binary exists but could not enumerate; contributes 0 "
                    "cases to the total",
                ],
            ],
        )
    )
    lines.append("")
    lines.append(
        "Retained per-case protocol fields: "
        + ", ".join(f"`{field}`" for field in catalog.get("retainedCaseFields", []))
        + "."
    )
    lines.append("")
    if catalog.get("caseDetailPath"):
        lines.append(
            f"Per-case detail is written to `{catalog['caseDetailPath']}`, "
            "which is build-local and **deliberately untracked**: "
            + catalog.get("caseDetailUntrackedReason", "")
            + ". This report and the tracked inventory keep only "
            "path-stable counts."
        )
        lines.append("")

    # State the split where a reader of the EVIDENCE will meet it, not only in
    # the script. Which of the two tracked files answers a question decides
    # whether the answer costs a source scan or a four-hour build, and a
    # reader who does not know that reaches for the wrong one.
    lines.append(
        f"The build-free half of this inventory is tracked separately, in "
        f"`{SOURCE_INVENTORY_PATH}`: the entry set, and each entry's "
        "language, owner, binary, class, classification reason, static case "
        "count, dependency shape and runtime-compiler-flow flag. It is a pure "
        "source scan, so `scripts/check_suite_case_counts.sh` holds it to the "
        "tree at pre-push, in `just lint` and in two workflows, and "
        f"`{SOURCE_INVENTORY_REGENERATE_COMMAND}` refreshes it with nothing "
        "built. Everything else here — the authoritative per-binary case "
        "counts, the count-source census and the quarantine — comes from "
        "probing built binaries and can only be produced by a complete build."
    )
    lines.append("")

    if catalog.get("environmentDegraded"):
        lines.append("> [!WARNING]")
        lines.append("> " + catalog.get("environmentNote", ""))
        lines.append("")

    quarantine = catalog.get("quarantine", [])
    lines.append(f"### Quarantined binaries ({len(quarantine)})")
    lines.append("")
    if not quarantine:
        lines.append("None: every built test binary enumerated its cases.")
        lines.append("")
        return lines
    lines.append(
        "A quarantined binary contributes **0** cases to the authoritative "
        "total. Its static scan is shown for visibility only: substituting "
        "it is exactly the `when`/`else` over-count that made the binary the "
        "enumeration authority in the first place."
    )
    lines.append("")
    # Reduced here as well as in `split_case_catalog`, so this tracked section
    # never renders what a probed binary printed, whatever it is handed: a
    # row names the probe's status, its fixed `detail` and the digest of the
    # binary's output.
    records = [
        tracked_quarantine_record(item) if isinstance(item, Mapping) else item
        for item in quarantine
    ]
    rows = []
    for item in records:
        detail = (item.get("detail") or "").replace("|", "\\|")[:120]
        if item.get("capturedOutput"):
            detail = f"{detail}; {captured_output_cell(item)}".lstrip("; ")
        rows.append(
            [
                f"`{item['source']}`",
                f"`{item['reason']}`",
                str(item["staticCaseCount"]),
                detail,
            ]
        )
    lines.extend(
        md_table(["Source", "Reason", "Static count (excluded)", "Detail"], rows)
    )
    lines.append("")
    if any(item.get("capturedOutput") for item in records):
        lines.append(
            "What a quarantined binary printed is not copied into this tracked "
            "report: it is named by the SHA-256 and length of its bytes, and "
            "the text is in the build-local, untracked case catalog "
            "(`catalogProbeOutput`)."
        )
        lines.append("")
    lines.append("Reason codes:")
    lines.append("")
    for reason in sorted(catalog.get("quarantineReasonCounts", {})):
        lines.append(
            f"- `{reason}` ({catalog['quarantineReasonCounts'][reason]}): "
            + QUARANTINE_REASON_DESCRIPTIONS.get(reason, "unclassified")
        )
    lines.append("")
    return lines


def render_environment_report(
    data: dict[str, Any], build_local: dict[str, Any] | None = None
) -> str:
    """The human-readable measurement environment — BUILD-LOCAL, untracked.

    Everything the tracked baseline report used to carry and could not keep
    stable: the recorded environment (absolute ``/nix/store`` values), the
    host's kernel and glibc version, the tool versions, the sibling
    checkout paths, and a ``du`` over ``build/`` — 5.5 GiB of nimcache that
    changes on every build.

    The information is not lost, it is relocated. A reader who wants to
    know which machine produced a measurement reads this file; a reader
    diffing two checkouts byte-for-byte reads the tracked one.
    """
    metadata = data.get("metadata", {})
    runtime = (build_local or {}).get("runtime") or metadata.get("runtime") or {}
    foot = (build_local or {}).get("footprint")
    if foot is None:
        foot = data.get("footprint") or {"entries": []}

    lines: list[str] = ["# Reprobuild Suite M0 — Measurement Environment", ""]
    lines.append(
        "Generated by `scripts/reprobuild_suite_inventory.py` alongside "
        f"`{DEFAULT_REPORT.as_posix()}`."
    )
    lines.append("")
    lines.append("> [!NOTE]")
    lines.append(
        "> This file is **build-local and untracked**. Every value below is "
        "a property of the machine or of the moment — absolute store paths, "
        "a kernel and glibc version, tool versions, and a `du` over a "
        "multi-GiB nimcache — so keeping it in git would rewrite the "
        "artifact on every build and every host. Spec §16.4 forbids an "
        "embedded build timestamp for exactly that reason; these fields are "
        "the same defect wearing different clothes."
    )
    lines.append("")
    lines.append("## Tree")
    lines.append("")
    lines.extend(
        md_table(
            ["Field", "Value"],
            [
                ["HEAD", metadata.get("head", "")],
                ["Branch", metadata.get("branch", "") or "(detached)"],
                ["Source fingerprint", metadata.get("sourceFingerprint", "")],
            ],
        )
    )
    lines.append("")
    lines.append("## Host")
    lines.append("")
    host = runtime.get("host", {})
    lines.extend(
        md_table(
            ["Field", "Value"],
            [[key, str(host[key])] for key in sorted(host)]
            or [["(not recorded)", ""]],
        )
    )
    lines.append("")
    lines.append("## Tool versions")
    lines.append("")
    tools = runtime.get("tools", {})
    lines.extend(
        md_table(
            ["Tool", "Version"],
            [[key, str(tools[key])] for key in sorted(tools)]
            or [["(not recorded)", ""]],
        )
    )
    lines.append("")
    lines.append("## Recorded environment")
    lines.append("")
    environment = runtime.get("environment", {})
    lines.extend(
        md_table(
            ["Variable", "Value"],
            [
                [key, describe_recorded_environment_value(environment[key])]
                for key in sorted(environment)
            ]
            or [["(none recorded)", ""]],
        )
    )
    lines.append("")
    lines.append("## External source checkouts")
    lines.append("")
    checkouts = runtime.get("sourceCheckouts", {})
    if not checkouts:
        lines.append("No external source checkouts were recorded.")
    else:
        lines.extend(
            md_table(
                ["Name", "Path", "HEAD", "Branch", "Dirty"],
                [
                    [
                        name,
                        str(entry.get("path", "")),
                        str(entry.get("head", "")),
                        str(entry.get("branch", "")),
                        str(entry.get("dirty", "")),
                    ]
                    for name, entry in sorted(checkouts.items())
                ],
            )
        )
    lines.append("")
    lines.append("## Build artifact footprint")
    lines.append("")
    foot_rows = []
    for entry in foot.get("entries", []):
        kib = entry["kib"]
        mib = "not present" if kib is None else f"{kib / 1024.0:.1f} MiB"
        exe = (
            "n/a"
            if entry["executableFiles"] is None
            else str(entry["executableFiles"])
        )
        foot_rows.append([entry["path"], mib, exe])
    lines.extend(
        md_table(["Path", "Size", "Executable files"], foot_rows)
        if foot_rows
        else ["(not measured)"]
    )
    lines.append("")
    # The excerpts the tracked baseline report no longer carries: what the
    # failing cases of the latest runner summary printed. This file is
    # build-local and untracked, so the text may stand here.
    runner_summaries = data.get("runnerSummaries") or []
    latest_runner = runner_summaries[-1] if runner_summaries else None
    failure_rows = []
    for key, _caption in FAILURE_SECTION_GROUPS:
        for item in (latest_runner or {}).get(key) or []:
            failure_rows.append(
                [
                    item.get("qualified_name", ""),
                    item.get("status", ""),
                    failure_category(item),
                    failure_excerpt(item),
                ]
            )
    lines.append("## Failed test output")
    lines.append("")
    lines.extend(
        md_table(["Test", "Status", "Category", "Excerpt"], failure_rows)
        if failure_rows
        else ["(no failing case in the latest runner summary)"]
    )
    lines.append("")
    return "\n".join(lines)


def render_report(
    data: dict[str, Any],
    json_path: str,
    build_local: dict[str, Any] | None = None,
) -> str:
    static = data["static"]
    metadata = data["metadata"]
    environment_report = (
        metadata.get("environmentReportPath")
        or DEFAULT_ENVIRONMENT_REPORT.as_posix()
    )
    lines: list[str] = []
    lines.append("# Reprobuild Suite M0 Baseline")
    lines.append("")
    lines.append("This report is generated by `scripts/reprobuild_suite_inventory.py`.")
    lines.append("")
    lines.append("## Regeneration")
    lines.append("")
    lines.append("Static inventory:")
    lines.append("")
    lines.append("```sh")
    lines.append("direnv exec . python3 scripts/reprobuild_suite_inventory.py")
    lines.append("```")
    lines.append("")
    lines.append("Timed cold plus repeated warm baseline after cleaning repo-local build outputs:")
    lines.append("")
    lines.append("```sh")
    lines.append("REPROBUILD_BENCH_LIVE=1 REPROBUILD_TEST_THREADS=4 direnv exec . python3 scripts/reprobuild_suite_inventory.py --run-suite --clean-first --warm-runs 2 --suite-timeout-seconds 7200")
    lines.append("```")
    lines.append("")
    lines.append("Bounded timing attempt, useful when the full suite is too slow for an interactive audit:")
    lines.append("")
    lines.append("```sh")
    lines.append("REPROBUILD_BENCH_LIVE=1 REPROBUILD_TEST_THREADS=4 direnv exec . python3 scripts/reprobuild_suite_inventory.py --run-suite --clean-first --warm-runs 0 --suite-timeout-seconds 1800")
    lines.append("```")
    lines.append("")
    lines.append("## Source")
    lines.append("")
    lines.extend(
        md_table(
            ["Field", "Value"],
            [
                ["HEAD", metadata["head"]],
                ["HEAD short", metadata["headShort"]],
                ["Branch", metadata["branch"] or "(detached)"],
                ["Source fingerprint", metadata["sourceFingerprint"]],
                [
                    "External source revisions",
                    json.dumps(
                        metadata.get("sourceCheckoutRevisions", {}),
                        sort_keys=True,
                    ),
                ],
                ["Inventory JSON", json_path],
                [
                    "Per-case protocol detail",
                    metadata.get("runtimeDetailPath")
                    or DEFAULT_CASE_CATALOG.as_posix(),
                ],
                ["Measurement environment", environment_report],
            ],
        )
    )
    lines.append("")
    # The host block is deliberately absent from this table. `Runtime env`
    # (absolute /nix/store values), `Host` (kernel + glibc version, CPU
    # count) and `Tool versions` are properties of the machine, and this
    # report is TRACKED: a `du` over a 5.5 GiB nimcache or a kernel bump
    # rewrote it on every regeneration, which is precisely the byte-level
    # comparability spec §16.4 protects when it forbids an embedded
    # `compiled_at`. They are rendered in full in the build-local report
    # named above.
    lines.append(
        "The measurement environment — host kernel and glibc, tool "
        "versions, the recorded environment variables, the sibling "
        f"checkout paths and the build-artifact footprint — is in "
        f"`{environment_report}`. It is build-local and **deliberately "
        "untracked**: every one of those values changes per host or per "
        "build, so carrying them here would rewrite this tracked report "
        "each time it is regenerated even when nothing about the suite "
        "changed."
    )
    lines.append("")
    lines.append("## Counts")
    lines.append("")
    protocol_count = static["measuredProtocolAwareCaseCount"]
    protocol_text = str(protocol_count) if protocol_count is not None else "not measured (requires runner summary)"
    graph_artifacts = static["graphOwnedTestArtifacts"]
    lines.extend(
        md_table(
            ["Metric", "Value"],
            [
                ["Test entries", str(static["testEntryCount"])],
                ["Nim test binaries", str(static["nimTestBinaryCount"])],
                ["Python test files", str(static["pythonTestFileCount"])],
                ["Case count (catalog-authoritative)", str(static["sourceCaseCount"])],
                ["Measured protocol-aware cases", protocol_text],
                ["Graph-owned helper/fixture artifacts", str(len(graph_artifacts))],
                [
                    "Tests with statically detected runtime compiler flows",
                    str(len(data["staticallyDetectedRuntimeCompilerFlows"])),
                ],
                ["Pure-unit consolidation groups", str(len(data["pureUnitConsolidationCandidates"]))],
            ],
        )
    )
    lines.append("")
    lines.extend(render_catalog_enumeration(data))
    lines.append("## Evidence Status")
    lines.append("")
    assessment = data["performanceAssessment"]
    if assessment["status"] == "measured-baseline-complete":
        lines.append(
            "The measured cold-plus-two-warm baseline is complete for this exact "
            "source fingerprint."
        )
    else:
        lines.append(
            "This artifact is authoritative for structural inventory and correctness "
            "facts only. It contains no authoritative cold-run, repeated-warm, or "
            "numeric speedup measurement for this source fingerprint."
        )
        lines.append("")
        lines.append(
            "Earlier contended or rejected timing attempts are diagnostic only and "
            "are intentionally not copied into measured fields. The slow-review file "
            f"retains {data['slowTestReview']['retainedDiagnosticReviewCount']} "
            "source-specific reviews as planning input; they do not satisfy the "
            "current repeated-warm gate."
        )
    lines.append("")
    lines.append("## Theoretical Performance Assessment")
    lines.append("")
    facts = assessment["observedStructuralFacts"]
    lines.append(
        f"The current graph contains {facts['nimTestBinaries']} Nim test binaries, "
        f"{facts['pureUnitTests']} statically classified pure-unit entries in "
        f"{facts['pureUnitConsolidationGroups']} compatible consolidation groups, "
        f"and {facts['staticallyDetectedRuntimeCompilerFlowTests']} tests with "
        "statically detected runtime compiler flows. These are structural counts, "
        "not timing results or an exhaustive semantic proof."
    )
    lines.append("")
    for inference in assessment["inferences"]:
        lines.append(f"- {inference}")
    lines.append("")
    lines.append(
        "The direction of these effects is supported by the graph shape and scheduling "
        "contracts, but their magnitude is unknown. The exclusive lane and longest "
        "dependency chain impose a serial lower bound, and shared-host contention can "
        "distort both cold and warm cache behavior. No numeric speedup is claimed."
    )
    lines.append("")
    lines.append("## Timing")
    lines.append("")
    runs = data["timing"].get("runs", [])
    if not runs:
        lines.append("No cold or warm suite timing has been recorded in this generated report.")
    else:
        timing_rows = []
        for run in runs:
            summary = (run.get("runnerSummary") or {}).get("summary", {})
            partial = run.get("partialLogSummary") or {}
            partial_text = (
                f"{partial.get('total')} ({partial.get('passed')} pass/{partial.get('failed')} fail/"
                f"{partial.get('timedOut')} timeout)"
                if partial
                else ""
            )
            timing_rows.append(
                [
                    str(run.get("attemptIndex", "")),
                    run.get("attemptKind", ""),
                    run["label"],
                    "yes" if run.get("warmArtifactReuse") else "no",
                    str(run["exitCode"]),
                    "yes" if run.get("timedOut") else "no",
                    f"yes (SIG{run.get('abortedBySignal')})" if run.get("aborted") else "no",
                    str(run.get("timeoutSeconds", "")),
                    fmt_ms(run["elapsedMs"]),
                    fmt_ms(summary.get("wall_time_ms")),
                    str(summary.get("total", "n/a")),
                    str(summary.get("passed", "n/a")),
                    str(summary.get("failed", "n/a")),
                    partial_text,
                    run.get("summaryJson") or "missing",
                    run.get("log", ""),
                ]
            )
        lines.extend(
            md_table(
                [
                    "Attempt",
                    "Kind",
                    "Run",
                    "Warm artifact reuse",
                    "Exit",
                    "Timed out",
                    "Aborted",
                    "Timeout s",
                    "Outer time",
                    "Runner wall",
                    "Total",
                    "Passed",
                    "Failed",
                    "Partial log",
                    "Summary",
                    "Log",
                ],
                timing_rows,
            )
        )
    lines.append("")
    lines.append("## Slowest Tests")
    lines.append("")
    latest_runner = data["runnerSummaries"][-1] if data["runnerSummaries"] else None
    if not latest_runner:
        lines.append("No runner summary is available, so slowest-test and warm-run >20s review data is not measured.")
    else:
        rows = []
        for item in latest_runner["slowestTests"][:15]:
            rows.append(
                [
                    item.get("qualified_name", ""),
                    item.get("binary_stem", ""),
                    fmt_ms(item.get("duration_ms")),
                    str(item.get("protocol_aware", "")),
                    item.get("status", ""),
                ]
            )
        lines.extend(md_table(["Test", "Binary", "Duration", "Protocol-aware", "Status"], rows))
        lines.append("")
        candidates = latest_runner.get("warmReviewCandidates", [])
        if candidates:
            lines.append(f"{len(candidates)} tests exceeded the 20-second warm-run review threshold in the latest summary.")
            lines.append("")
            review_rows = []
            for item in sorted(
                candidates,
                key=lambda candidate: candidate.get("duration_ms", 0),
                reverse=True,
            ):
                review = item.get("warmReview", {})
                review_rows.append(
                    [
                        item.get("qualified_name", ""),
                        fmt_ms(item.get("duration_ms")),
                        item.get("source", ""),
                        item.get("testClass", ""),
                        review.get("classification") or "MISSING REVIEW",
                        review.get("justification") or "MISSING REVIEW",
                        review.get("followUp") or "MISSING REVIEW",
                    ]
                )
            lines.extend(
                md_table(
                    [
                        "Test",
                        "Duration",
                        "Source",
                        "Test class",
                        "Warm review",
                        "Justification",
                        "Follow-up",
                    ],
                    review_rows,
                )
            )
            lines.append("")
            reviewed = data["slowTestReview"]["reviewedCount"]
            lines.append(
                f"Warm review coverage: {reviewed}/{len(candidates)}; source: "
                f"`{data['slowTestReview']['path']}`."
            )
        else:
            lines.append("No tests exceeded the 20-second warm-run review threshold in the latest summary.")
    lines.append("")
    lines.extend(
        render_failed_tests_section(
            latest_runner,
            str(
                data.get("metadata", {}).get("runtimeDetailPath")
                or DEFAULT_CASE_CATALOG.as_posix()
            ),
        )
    )
    lines.append("")
    lines.append("## Build Artifact Footprint")
    lines.append("")
    # Which paths are measured is a property of this script and is stable.
    # How large they are is a property of the last build — `build/nimcache`
    # alone is multi-GiB and moves every time anything is compiled — so the
    # sizes live in the build-local environment report.
    lines.append(
        "The following paths are measured on every run: "
        + ", ".join(f"`{item}`" for item in FOOTPRINT_PATHS)
        + ". Their measured sizes and executable-file counts change on "
        "every build and are therefore recorded in "
        f"`{environment_report}`, not here."
    )
    lines.append("")
    lines.append("## Classification")
    lines.append("")
    class_rows = [[name, str(count)] for name, count in sorted(static["classificationCounts"].items())]
    lines.extend(md_table(["Class", "Count"], class_rows))
    lines.append("")
    lines.append("Every test entry and its class is recorded in the JSON inventory.")
    lines.append("")
    lines.append("## Statically Detected Runtime Compiler Flows")
    lines.append("")
    detection = data["runtimeCompilerFlowDetection"]
    lines.append(
        "This static audit combines explicit compiler-command data flow with "
        "trusted Reprobuild compilation-API imports and reachable local wrapper "
        "calls. It is intentionally not exhaustive: "
        + " ".join(detection["limitations"])
    )
    lines.append("")
    if not data["staticallyDetectedRuntimeCompilerFlows"]:
        lines.append(
            "No runtime compiler flows were statically detected in current test bodies."
        )
    else:
        rows = []
        for item in data["staticallyDetectedRuntimeCompilerFlows"]:
            first = item["matches"][0]
            rows.append(
                [
                    item["source"],
                    item["class"],
                    str(first["line"]),
                    ",".join(first["patterns"]),
                    first["snippet"].replace("|", "\\|"),
                ]
            )
        lines.extend(
            md_table(
                ["Source", "Class", "Line", "Detector", "First matching flow"],
                rows,
            )
        )
    lines.append("")
    lines.append("## Graph-Owned Helper Artifacts")
    lines.append("")
    lines.extend(
        md_table(
            ["Kind", "Action", "Output", "Source"],
            [[a["kind"], a["actionId"], a["output"], a["source"]] for a in graph_artifacts],
        )
    )
    lines.append("")
    lines.append("## Pure-Unit Consolidation Candidates")
    lines.append("")
    if not data["pureUnitConsolidationCandidates"]:
        lines.append("No pure-unit consolidation groups with at least two tests were found.")
    else:
        rows = []
        for group in data["pureUnitConsolidationCandidates"][:40]:
            rows.append(
                [
                    group["owner"],
                    ", ".join(group["dependencyShape"]) or "owner-local only",
                    str(group["count"]),
                    str(group["sourceCaseCount"]),
                    ", ".join(group["sources"][:8]) + (" ..." if len(group["sources"]) > 8 else ""),
                ]
            )
        lines.extend(md_table(["Owner", "Dependency shape", "Tests", "Cases", "Sources"], rows))
    lines.append("")
    lines.append("## M0 Completion Note")
    lines.append("")
    if data["timing"].get("complete") and data["slowTestReview"].get("complete"):
        lines.append("The required cold run and repeated warm-run timing baseline is present.")
    else:
        lines.append(
            "The static inventory deliverables are present, but the M0 timing baseline is incomplete "
            "until a cold run plus repeated warm runs complete successfully and every repeated-warm "
            "test above 20 seconds has a recorded review."
        )
        if not data["slowTestReview"].get("complete"):
            if runs:
                lines.append(
                    f"Authoritative slow-test review coverage is "
                    f"{data['slowTestReview']['reviewedCount']}/"
                    f"{data['slowTestReview']['candidateCount']}."
                )
            else:
                lines.append(
                    "Authoritative slow-test review coverage is unavailable until the "
                    "deferred repeated-warm summary defines the current candidate set."
                )
            lines.append(
                f"{data['slowTestReview']['retainedDiagnosticReviewCount']} prior "
                "diagnostic reviews remain available for follow-up planning."
            )
        lines.append(
            "Deferred empirical command: `" +
            data["performanceAssessment"]["deferredMeasurementCommand"] + "`."
        )
        aborted = [run for run in runs if run.get("aborted")]
        if aborted:
            latest = aborted[-1]
            partial = latest.get("partialLogSummary") or {}
            lines.append(
                "The clean single-thread attempt was intentionally aborted/redirected before completion "
                f"after {fmt_ms(latest.get('elapsedMs'))}; partial log results: "
                f"{partial.get('total', 'n/a')} total, {partial.get('passed', 'n/a')} passed, "
                f"{partial.get('failed', 'n/a')} failed."
            )
        failed_clean = [
            run
            for run in runs
            if run.get("attemptKind") == "clean"
            and run.get("cleanFirst") is True
            and run.get("exitCode") != 0
        ]
        if failed_clean:
            latest = failed_clean[-1]
            summary = (latest.get("runnerSummary") or {}).get("summary", {})
            lines.append(
                f"The clean-cold attempt failed after {fmt_ms(latest.get('elapsedMs'))}; "
                f"runner summary: {summary.get('total', 'n/a')} total, "
                f"{summary.get('passed', 'n/a')} passed, {summary.get('failed', 'n/a')} failed; "
                f"log: {latest.get('log', 'n/a')}."
            )
        failed_continuations = [
            run
            for run in runs
            if str(run.get("attemptKind", "")).startswith("continuation")
            and run.get("exitCode") != 0
        ]
        if failed_continuations:
            latest = failed_continuations[-1]
            summary = (latest.get("runnerSummary") or {}).get("summary", {})
            lines.append(
                f"The {latest.get('label')} attempt failed after {fmt_ms(latest.get('elapsedMs'))}; "
                f"runner summary: {summary.get('total', 'n/a')} total, "
                f"{summary.get('passed', 'n/a')} passed, {summary.get('failed', 'n/a')} failed; "
                f"log: {latest.get('log', 'n/a')}."
            )
    lines.append("")
    # The rendered markdown is tracked alongside the JSON and is held to the
    # same property. The un-redacted values remain in the build-local
    # artifact named in the "Detail" row above.
    return redact_absolute_paths("\n".join(lines))


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", default=".", help="repository root")
    parser.add_argument("--json", default=str(DEFAULT_JSON), help="JSON inventory output path")
    parser.add_argument("--write-report", default=str(DEFAULT_REPORT), help="markdown report output path")
    parser.add_argument("--run-suite", action="store_true", help="run scripts/run_tests.sh before generating the report")
    parser.add_argument("--warm-runs", type=int, default=0, help="number of warm suite runs after the cold run")
    parser.add_argument("--clean-first", action="store_true", help="remove repo-local build outputs before the cold run")
    parser.add_argument(
        "--suite-timeout-seconds",
        type=int,
        default=0,
        help="per-suite-run wall timeout; 0 means no timeout",
    )
    parser.add_argument(
        "--case-catalog",
        default=str(DEFAULT_CASE_CATALOG),
        help=(
            "build-local per-case protocol detail output path; deliberately "
            "untracked (see DEFAULT_CASE_CATALOG / campaign defect #52)"
        ),
    )
    parser.add_argument(
        "--environment-report",
        default=str(DEFAULT_ENVIRONMENT_REPORT),
        help=(
            "build-local human-readable measurement-environment report "
            "(host, tool versions, recorded environment, footprint); "
            "deliberately untracked because every value in it changes per "
            "host or per build"
        ),
    )
    parser.add_argument(
        "--write-static-case-counts",
        action="store_true",
        help=(
            "regenerate " + str(STATIC_CASE_COUNTS_PATH) + " from the source "
            "tree and exit. Needs NO built test binaries and runs in under a "
            "minute, which is the whole point: it is the one case-count "
            "surface a contributor can refresh in a normal working tree"
        ),
    )
    parser.add_argument(
        "--check-static-case-counts",
        action="store_true",
        help=(
            "compare the source tree against " + str(STATIC_CASE_COUNTS_PATH)
            + " and exit non-zero on any disagreement, naming the sources "
            "that moved. Needs no built test binaries, so this is the form "
            "`just lint` runs — the gate is reachable before anything is "
            "compiled"
        ),
    )
    parser.add_argument(
        "--write-inventory-sources",
        action="store_true",
        help=(
            "regenerate " + str(SOURCE_INVENTORY_PATH) + " from the source "
            "tree and exit. Needs NO built test binaries, no compiler and no "
            "nix, for the same reason --write-static-case-counts does not: "
            "this is the half of the inventory that is a pure function of "
            "the source text, carved into its own tracked file so a "
            "contributor who adds a test can refresh it in a working tree"
        ),
    )
    parser.add_argument(
        "--check-inventory",
        action="store_true",
        help=(
            "compare " + str(SOURCE_INVENTORY_PATH) + " against the source "
            "tree and exit non-zero on any disagreement, naming the sources "
            "that moved. Needs no built test binaries, no compiler and no "
            "nix — the same reachability the case-count gate has, and for "
            "the same reason: every one of the six times the M0 inventory "
            "went stale, it went stale on an entry-set change a source scan "
            "can see. Says nothing about the catalog-derived half (see "
            "SOURCE_INVENTORY_ENTRY_FIELDS and the block comment above it "
            "for exactly what is and is not covered)"
        ),
    )
    parser.add_argument(
        "--check-declared-sources",
        action="store_true",
        help=(
            "compare the Nim and shell test sources present in the tree against "
            "the entry set repro_tests.nim declares and the uninvoked shell "
            "test baseline, and exit non-zero when a test file exists that "
            "nothing builds, references or runs. Needs no built test binaries, "
            "no compiler and no nix. This is the only gate whose universe is "
            "the FILESYSTEM rather than repro_tests.nim, which is why it is "
            "the only one that can see a test that was never enrolled"
        ),
    )
    parser.add_argument(
        "--check-shape-parity",
        action="store_true",
        help=(
            "compare this file's test-source shape rule against the one in "
            "scripts/generate_test_edges.nim, over the synthetic corpus of "
            "path shapes the generator records in "
            "scripts/reprobuild-test-shape-parity.tsv, and exit non-zero on "
            "any path the two classify differently. Needs no built test "
            "binaries, no compiler and no nix. This is what stops the gate "
            "and the generator agreeing by coincidence on today's tree while "
            "disagreeing about the first file of a new shape that lands"
        ),
    )
    parser.add_argument(
        "--attribute-to",
        metavar="REV",
        default=None,
        help=(
            "with --check-static-case-counts or --check-inventory: when the "
            "tree has drifted, measure the same drift at REV (in a temporary "
            "git worktree, removed afterwards) and say which stale items this "
            "change introduced and which were already stale at REV. Never "
            "changes the verdict or the exit code, and costs nothing on a "
            "clean tree. Skipped with a note when REV does not resolve or "
            "when " + str(ATTRIBUTION_SCANNER_PATH) + " differs between REV "
            "and the running scanner"
        ),
    )
    parser.add_argument(
        "--no-catalog",
        action="store_true",
        help=(
            "skip the built-binary --list-json probe and count every Nim case "
            "with the static source scan (diagnostic only: the static scan "
            "mis-counts when/else branches and wrapper templates)"
        ),
    )
    parser.add_argument(
        "--no-cache",
        action="store_true",
        help=(
            "re-probe every test binary instead of reusing "
            "build/reprobuild-suite-catalog-cache.json; the catalog is still "
            "used (unlike --no-catalog), it is just measured fresh"
        ),
    )
    return parser.parse_args(argv)


# ---------------------------------------------------------------------------
# The suite-artifact actions.
#
# One function per action flag, composed by `SUITE_ARTIFACT_ACTIONS` below.
# Each takes the parsed arguments (the two checks read `--attribute-to` from
# them), returns its own exit status and is otherwise independent of the others:
# `main` runs every requested one and returns the worst status.
#
# "Early exit" in the comments below is kept from when these were arms of an
# `if` chain in `main`, and still says the thing that matters -- every one of
# them runs BEFORE any binary probing, so each stays reachable in a tree with
# nothing built. What is no longer true is that reaching one of them stops the
# others; that was the defect. See `SUITE_ARTIFACT_ACTIONS`.
# ---------------------------------------------------------------------------


def _action_write_static_case_counts(root: Path, args: argparse.Namespace) -> int:
    # Early exit, BEFORE any binary probing: the baseline is a static scan and
    # must stay refreshable in a tree with nothing built. Making it depend on
    # `build_inventory` would recreate the defect it replaces.
    recorded: dict[str, tuple[str, int]] = {}
    if (root / STATIC_CASE_COUNTS_PATH).is_file():
        recorded = load_static_case_counts(root)
    measured = static_case_counts(root)
    drift = static_case_count_drift(recorded, measured)
    written = write_static_case_counts(root, measured)
    print(f"wrote {rel(written, root)} ({len(measured)} sources, "
          f"{drift['measuredTotal']} statically visible cases)")
    if recorded and not drift["clean"]:
        print(format_static_case_count_drift(drift))
    return 0


def _action_check_static_case_counts(root: Path, args: argparse.Namespace) -> int:
    measured = static_case_counts(root)
    drift = static_case_count_drift(load_static_case_counts(root), measured)
    if drift["clean"]:
        print(
            f"{STATIC_CASE_COUNTS_PATH}: "
            f"{drift['measuredTotal']} test cases across "
            f"{len(measured)} sources, as recorded"
        )
        return 0
    print(format_static_case_count_drift(drift), file=sys.stderr)
    if args.attribute_to:
        print(
            "\n" + report_drift_attribution(
                root, args.attribute_to, drift, "static"
            ),
            file=sys.stderr,
        )
    return 1


def _action_write_inventory_sources(root: Path, args: argparse.Namespace) -> int:
    # Same placement and the same reason: BEFORE any binary probing. A gate
    # that needs the build cannot run before the build, and the whole point of
    # this one is that it can.
    recorded_sources: dict[str, Any] | None = None
    if (root / SOURCE_INVENTORY_PATH).is_file():
        # Tolerant HERE and nowhere else. This is the remedy command the
        # gate's refusal prints, so it has to work against whatever is on
        # disk -- including a file written by an older revision of this
        # script that predates a field, which `--check-inventory` would
        # rightly refuse to read. Refusing to REGENERATE such a file would
        # leave a contributor with a gate they cannot satisfy.
        try:
            recorded_sources = load_source_inventory(root)
        except (InventoryProjectionError, json.JSONDecodeError) as error:
            print(
                f"note: {SOURCE_INVENTORY_PATH} could not be read "
                f"({error}); rewriting it from the tree."
            )
    measured_sources = source_inventory(root)
    written = write_source_inventory(root, measured_sources)
    print(
        f"wrote {rel(written, root)} "
        f"({len(measured_sources['tests'])} entries)"
    )
    if recorded_sources is not None:
        drift = source_inventory_drift(recorded_sources, measured_sources)
        if not drift["clean"]:
            print(format_source_inventory_drift(drift))
    return 0


def _action_check_declared_sources(root: Path, args: argparse.Namespace) -> int:
    # Same placement and the same reason: BEFORE any binary probing. This
    # one reads the tree and one generated file and nothing else.
    drift = declared_source_drift(root)
    if drift["clean"]:
        print(
            "declared test sources: "
            f"{drift['candidateCount']} Nim test sources in the tree, all "
            f"enrolled ({drift['declaredCount']} own build edges, "
            f"{drift['bundledCount']} folded into pure-unit bundles); "
            f"{drift['shellCandidateCount']} shell test scripts "
            f"({drift['shellReferencedCount']} referenced, "
            f"{drift['shellBaselineCount']} accepted baseline debt)"
        )
        return 0
    print(format_declared_source_drift(drift), file=sys.stderr)
    return 1


def _action_check_shape_parity(root: Path, args: argparse.Namespace) -> int:
    # Same placement and the same reason: this one reads one generated file
    # and nothing else -- not even the tree.
    drift = shape_parity_drift(root)
    if drift["clean"]:
        print(
            "test-source shape parity: "
            f"{drift['rows']} path shapes classified identically by "
            "scripts/generate_test_edges.nim and by this gate "
            f"({drift['generatorAccepts']} accepted by both, "
            f"{drift['rows'] - drift['generatorAccepts']} refused by both)"
        )
        return 0
    print(format_shape_parity_drift(drift), file=sys.stderr)
    return 1


def _action_check_inventory(root: Path, args: argparse.Namespace) -> int:
    # Same placement and the same reason: BEFORE any binary probing. A gate
    # that needs the build cannot run before the build, and the whole point of
    # this one is that it can.
    if not (root / SOURCE_INVENTORY_PATH).is_file():
        # Fatal, never skipped. A check that passes when the artifact it
        # guards is absent reports green and proves nothing.
        print(
            f"FAIL: {SOURCE_INVENTORY_PATH} not found; there is no "
            "tracked entry set to check. Generate it and commit it:",
            file=sys.stderr,
        )
        print(f"  {SOURCE_INVENTORY_REGENERATE_COMMAND}", file=sys.stderr)
        return 1
    drift = source_inventory_drift(
        load_source_inventory(root), source_inventory(root)
    )
    if drift["clean"]:
        print(
            f"{SOURCE_INVENTORY_PATH}: "
            f"{drift['measuredEntryCount']} entries, "
            "language/owner/binary/class/static-case-count as recorded"
        )
        return 0
    print(format_source_inventory_drift(drift), file=sys.stderr)
    if args.attribute_to:
        print(
            "\n" + report_drift_attribution(
                root, args.attribute_to, drift, "inventory"
            ),
            file=sys.stderr,
        )
    return 1


SUITE_ARTIFACT_ACTIONS: dict[
    str, Callable[[Path, argparse.Namespace], int]
] = {
    "write_static_case_counts": _action_write_static_case_counts,
    "write_inventory_sources": _action_write_inventory_sources,
    "check_static_case_counts": _action_check_static_case_counts,
    "check_inventory": _action_check_inventory,
    "check_declared_sources": _action_check_declared_sources,
    "check_shape_parity": _action_check_shape_parity,
}
"""The six suite-artifact actions, keyed by `parse_args` destination, IN THE
ORDER THEY RUN.

INDEPENDENT ACTIONS, NOT MUTUALLY EXCLUSIVE SUBCOMMANDS. These used to be a
chain of `if args.<flag>: ... return 0` arms in `main`, which is the correct
shape for subcommands and the wrong one for this: every campaign brief in
this repository says

    reprobuild_suite_inventory.py --write-static-case-counts
                                  --write-inventory-sources

and under the chain the first arm regenerated its artifact and returned 0
before the second was ever reached. The second artifact stayed stale and the
run still exited 0, so a truthful "regenerated, exit 0" report was routinely
followed by a red `--check-inventory`. See
`reprobuild-pm/issues/2026-10-09-generate-test-edges-accepts-any-flag-and-
reports-success.md`.

THE ORDER IS THIS TABLE'S, NOT ARGV'S. Writes first, then checks, so that a
write-then-check invocation is coherent whichever way the flags were typed —
the checks see what the writers just produced instead of racing the order
somebody happened to type. Nothing in `main` sorts or re-reads argv; it walks
this table.

A FAILING CHECK DOES NOT STOP THE REST. `main` runs every requested action
and returns the WORST status any of them returned, because a composition that
stopped at the first red would hide every later gate behind it and make a
contributor rediscover the drifts one run at a time.

ONE TABLE, SO A SEVENTH FLAG CANNOT BE FORGOTTEN. `tests/unit/
test_reprobuild_suite_inventory.py`'s `SuiteArtifactActionCompositionTests`
derives the parser's boolean `--write-*` / `--check-*` destinations and
requires them to be exactly this table's keys, so an action flag that parses
but is composed nowhere is a test failure rather than a flag that silently
does nothing.
"""


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    root = Path(args.repo_root).resolve()

    # Every requested action runs, in THIS TABLE's order rather than argv's,
    # and the exit status is the worst any of them returned. When at least one
    # action flag is given the full inventory/report path below is skipped, as
    # it always was: these actions are the build-free surfaces and must stay
    # reachable in a tree with nothing built.
    requested = [name for name in SUITE_ARTIFACT_ACTIONS if getattr(args, name)]
    if requested:
        status = 0
        for name in requested:
            status = max(status, SUITE_ARTIFACT_ACTIONS[name](root, args))
        return status

    json_path = Path(args.json)
    report_path = Path(args.write_report)
    if not json_path.is_absolute():
        json_path = root / json_path
    if not report_path.is_absolute():
        report_path = root / report_path

    run_data = None
    if args.run_suite:
        previous_timing = load_previous_timing(root, json_path, append=not args.clean_first)
        run_data = run_suite(
            root,
            args.warm_runs,
            args.clean_first,
            args.suite_timeout_seconds,
            previous_timing=previous_timing,
        )
    else:
        run_data = load_previous_timing(root, json_path, append=True)

    try:
        data = build_inventory(
            root,
            run_data,
            use_catalog=not args.no_catalog,
            use_catalog_cache=not args.no_cache,
        )
    except CatalogEnvironmentError as exc:
        print(f"reprobuild_suite_inventory: ENVIRONMENT ERROR: {exc}", file=sys.stderr)
        return 2

    case_catalog_path = Path(args.case_catalog)
    if not case_catalog_path.is_absolute():
        case_catalog_path = root / case_catalog_path
    environment_report_path = Path(args.environment_report)
    if not environment_report_path.is_absolute():
        environment_report_path = root / environment_report_path
    # Always record the ROOT-RELATIVE path. The raw argument used to be
    # written straight into the tracked artifact, so `--case-catalog
    # /abs/path` leaked one developer's directory into a file whose whole
    # purpose is to be identical for everyone. Same for the environment
    # report's pointer.
    tracked, case_detail = split_case_catalog(
        data,
        Path(rel(case_catalog_path, root)),
        Path(rel(environment_report_path, root)),
    )

    json_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.parent.mkdir(parents=True, exist_ok=True)
    case_catalog_path.parent.mkdir(parents=True, exist_ok=True)
    environment_report_path.parent.mkdir(parents=True, exist_ok=True)
    report_text = redact_credentials(
        render_report(tracked, rel(json_path, root), case_detail)
    )
    # `newline="\n"` throughout, for the same reason as
    # `write_static_case_counts`: `json_path` and `report_path` are TRACKED,
    # and without it a regeneration on Windows rewrites every line as CRLF.
    # The build-local halves first: they are where the captured output
    # belongs, whatever happens to the tracked ones below.
    case_catalog_path.write_text(
        json.dumps(case_detail, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    environment_report_path.write_text(
        render_environment_report(data, case_detail),
        encoding="utf-8",
        newline="\n",
    )
    # The tracked halves are checked with the rules
    # `scripts/check_report_credentials.py` applies to them as committed,
    # and are not written when anything is found: a document that would be
    # refused at the push is not produced in the first place.
    findings = scan_report_json(
        rel(json_path, root), tracked
    ) + scan_report_text(rel(report_path, root), report_text)
    if findings:
        for finding in findings:
            print(f"reprobuild_suite_inventory: {finding.render()}", file=sys.stderr)
        print(
            "reprobuild_suite_inventory: not writing the tracked inventory and "
            "report: they would carry the text above",
            file=sys.stderr,
        )
        return 1
    json_path.write_text(
        json.dumps(tracked, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
        newline="\n",
    )
    report_path.write_text(report_text, encoding="utf-8", newline="\n")

    print(f"wrote {rel(json_path, root)}")
    print(f"wrote {rel(case_catalog_path, root)} (build-local, untracked)")
    print(f"wrote {rel(report_path, root)}")
    print(
        f"wrote {rel(environment_report_path, root)} (build-local, untracked)"
    )

    if args.run_suite:
        failed = [run for run in data["timing"]["runs"] if run.get("exitCode") != 0]
        return 1 if failed else 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
