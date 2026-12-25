#!/usr/bin/env bash
# Records the peak memory of each check of scripts/check_nim_sources.sh. Put a
# link to it named `nim` first on PATH, for the sweep only:
#
#   mkdir build/measure && ln -s "$PWD/scripts/measure_nim_check.sh" build/measure/nim
#   REAL_NIM="$(command -v nim)" MEASURE_OUT="$PWD/build/measure/peaks" \
#     PATH="$PWD/build/measure:$PATH" bash scripts/check_nim_sources.sh
#   bash scripts/check_nim_sources.sh --check-peaks build/measure/peaks
#
# Adds one line per check to MEASURE_OUT: <peak in KiB> <exit status> <source>.
# Anything but `nim check` goes to REAL_NIM unchanged.
set -euo pipefail
[[ "${1:-}" == check ]] || exec "${REAL_NIM:?}" "$@"
exec python3 -I -c '
import os, resource, signal, subprocess, sys
child = subprocess.Popen([os.environ["REAL_NIM"]] + sys.argv[1:])
signal.signal(signal.SIGTERM, lambda *_: child.terminate())
status = child.wait()
peak = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
if sys.platform == "darwin":  # bytes there, KiB on Linux: getrusage(2)
    peak //= 1024
status = status if status >= 0 else 128 - status
with open(os.environ["MEASURE_OUT"], "a") as out:
    out.write("%d %d %s\n" % (peak, status, sys.argv[-1]))
sys.exit(status)
' "$@"
