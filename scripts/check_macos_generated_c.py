#!/usr/bin/env python3
"""Find C pointer types that only macOS tells apart, without a Mac.

    check_macos_generated_c.py NIMCACHE CC SENTINEL

NIMCACHE is a nimcache written by `nim c --compileOnly --os:macosx
<entry>.nim` (scripts/check_portable_engine_closure.sh makes one). CC is any
gcc or clang for this host. Each generated C file is read by CC with
`-fsyntax-only`; nothing is assembled or linked.

WHY. Nim's `uint` is C's `uint64_t`, and `csize_t` is `size_t`. On 64-bit
Linux both are `unsigned long`, so a binding that declares a `size_t *`
parameter as `var uint` compiles. On macOS `uint64_t` is `unsigned long
long`, a different type of the same size, and Clang 23 rejects the call
("incompatible pointer types passing 'NU *' to parameter of type 'size_t
*'"). nim-bearssl has such declarations; the engine called five of them and
did not build on macOS with that compiler while every Linux gate was green.

HOW. A prelude gives `int64_t` and `uint64_t` their macOS types before
Nim's own header reads them, and incompatible pointers are errors.

WHAT IT DOES NOT PROVE. That the C compiles on macOS: this host has no macOS
headers. A file that includes one cannot be read here and is counted as not
checked. Any diagnostic other than an incompatible pointer is ignored, so a
call to a function only macOS declares is not checked either, and a header
both systems have is read in its Linux version. Only the 64-bit
integer types change: `off_t`, also `long long` on macOS, keeps its Linux
type, so a correct pointer to one can be reported here.
SENTINEL, a part of a generated file's name, names a file that must have been
read, so the check fails if it loses its subject.

Exit 0 when no file has an incompatible pointer, 1 when any does, 2 on a
usage or input error, when the sentinel was not read, when CC does not
report a known sample of the defect, or when it refuses a file's command
without reading the file.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PRELUDE = """\
#include <stdint.h>
#include <inttypes.h>
typedef long long repro_macos_int64;
typedef unsigned long long repro_macos_uint64;
#define int64_t repro_macos_int64
#define uint64_t repro_macos_uint64
"""

# A callback whose parameter has the wrong type is the same defect. gcc has one
# flag for both, Clang two. The closing bracket keeps out Clang's
# `...-discards-qualifiers`, which is about `const`.
FLAGS = ["-Werror=incompatible-pointer-types",
         "-Werror=incompatible-function-pointer-types"]
DEFECT = re.compile(
    r"error: .*\[.*-W(error=)?incompatible-(function-)?pointer-types\]")
# An error in a file, as opposed to one about the command line.
LOCATED = re.compile(r"^.+:\d+:\d+: (fatal )?error: ", re.MULTILINE)

# The defect itself. A compiler or a flag that lets this pass finds nothing.
CONTROL = """\
#include <stddef.h>
void takes_size(size_t *n);
void passes_uint64(uint64_t *n) { takes_size(n); }
void callback_uint64(uint64_t *n);
void (*callback)(size_t *n) = callback_uint64;
"""
CONTROL_ERRORS = 2


def syntax_command(compile_cmd: str, source: str, cc: str,
                   prelude: str) -> list[str]:
    """Nim's compile command for `source`, run by `cc` as a syntax check.

    Nim may name the source by its basename and may put options after it.
    """
    args = shlex.split(compile_cmd)
    if len(args) < 2:
        raise ValueError(f"unexpected compile command: {compile_cmd!r}")
    out = [cc]
    skip = False
    for arg in args[1:]:
        if skip:
            skip = False
        elif arg in ("-o", "-MF"):
            skip = True
        # `-w` goes too: Clang lets it silence even a warning made an error.
        elif (arg in ("-c", "-MD", "-w", "-Wfatal-errors")
              or arg.startswith(("-ferror-limit", "-fmax-errors"))
              or os.path.basename(arg) == os.path.basename(source)):
            continue
        else:
            out.append(arg)
    return out + ["-include", prelude, source]


def pointer_errors(stderr: str) -> list[str]:
    return [line for line in stderr.splitlines() if DEFECT.search(line)]


def main(argv: list[str]) -> int:
    if len(argv) != 4:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    cache, cc, sentinel = Path(argv[1]), argv[2], argv[3]
    if shutil.which(cc) is None:
        print(f"check_macos_generated_c: no compiler {cc!r}", file=sys.stderr)
        return 2
    scripts = [p for p in sorted(cache.glob("*.json"))
               if not p.name.startswith("macro_sourcemap")]
    if len(scripts) != 1:
        print(f"check_macos_generated_c: expected one compile script in "
              f"{cache}, found {[p.name for p in scripts]}", file=sys.stderr)
        return 2
    entries = json.loads(scripts[0].read_text()).get("compile", [])

    with tempfile.TemporaryDirectory(prefix="repro-macos-c-") as scratch:
        prelude = Path(scratch) / "macos_integer_types.h"
        prelude.write_text(PRELUDE)
        env = {**os.environ, "LC_ALL": "C"}
        # Clang stops at 20 errors, which could hide the one looked for.
        version = subprocess.run([cc, "--version"], capture_output=True,
                                 text=True, env=env).stdout
        strict = ["-fsyntax-only"]
        if "clang" in version:
            strict += [*FLAGS, "-ferror-limit=0"]
        else:
            strict += FLAGS[:1]

        control = Path(scratch) / "control.c"
        control.write_text(CONTROL)
        result = subprocess.run(
            [cc, *strict, "-include", str(prelude), str(control)],
            capture_output=True, text=True, env=env)
        if len(pointer_errors(result.stderr)) != CONTROL_ERRORS:
            print(f"check_macos_generated_c: {cc} misses the defect this "
                  f"check looks for, so nothing was checked:\n{result.stderr}",
                  file=sys.stderr)
            return 2

        def check(entry: list[str]) -> tuple[str, bool, list[str], str]:
            source, command = entry[0], entry[1]
            result = subprocess.run(
                [*syntax_command(command, source, cc, str(prelude)), *strict],
                cwd=cache, capture_output=True, text=True, env=env)
            # A missing header ends the reading of a file; other errors
            # do not.
            read = "fatal error:" not in result.stderr
            refused = (result.returncode != 0
                       and not LOCATED.search(result.stderr))
            return (Path(source).name, read, pointer_errors(result.stderr),
                    result.stderr if refused else "")

        workers = min(4, os.cpu_count() or 1)
        with ThreadPoolExecutor(workers) as pool:
            results = list(pool.map(check, entries))

    refused = [(name, why) for name, _, _, why in results if why]
    if refused:
        name, why = refused[0]
        print(f"check_macos_generated_c: {cc} refused the command of "
              f"{len(refused)} file(s) without reading them; the first is "
              f"{name}:\n{why[:2000]}", file=sys.stderr)
        return 2
    unread = [name for name, read, _, _ in results if not read]
    bad = [(name, hits) for name, _, hits, _ in results if hits]
    if not any(read and sentinel in name for name, read, _, _ in results):
        print(f"check_macos_generated_c: no file named like {sentinel!r} was "
              f"read ({len(results)} files, {len(unread)} not readable here), "
              f"so this check has lost its subject; re-aim it",
              file=sys.stderr)
        return 2
    for name, hits in bad:
        print(f"check_macos_generated_c: {name}:", file=sys.stderr)
        for line in hits:
            print(f"  {line}", file=sys.stderr)
    print(f"check_macos_generated_c: {len(results) - len(unread)} of "
          f"{len(results)} files read, {len(bad)} with incompatible "
          f"pointers; {len(unread)} need macOS headers and were not checked")
    if bad:
        print("  Declare the parameter with the header's own type: "
              "`var csize_t` for `size_t *`, an importc type for a named one. "
              "Changing only the variable does not help: Nim casts its "
              "address to the declared parameter type.",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
