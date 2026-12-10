#!/usr/bin/env bash
# Keep the BUILDER log of every derivation a CI step's nix reports as failed.
#
# When a derivation's builder exits non-zero, nix prints the derivation's
# name, at most `--log-lines` (default 25) lines of its output, and a
# `nix log <drv>` hint. The tail is often not enough to say why the build
# failed, and the rest of the output exists only in the nix daemon's log
# store on the runner, which is gone when the job ends. A CI step that drives
# nix therefore keeps each failed derivation's full builder log in
# `test-logs/`, the directory the workflow uploads as its record of the run.
# The contract is reprobuild-pm spec/Testing/CI-Bootstrap-Failure-Evidence.md,
# section "Derivation builder logs".
#
# Usage:
#   ci_nix_builder_logs.sh run <out-dir> <name> -- <command> [args...]
#       Run <command>, passing its stdout through untouched (so the form also
#       works inside `$(...)`) and teeing its stderr -- where nix writes its
#       diagnostics -- into a scratch file. When the command fails, collect
#       from that stderr into <out-dir>. Exits with the command's own status.
#       <name> only labels the scratch file.
#
#   ci_nix_builder_logs.sh collect <build-output> <out-dir>
#       For a step that already keeps its output in a file: scan
#       <build-output> and write each failed derivation's builder log to
#       <out-dir>/nix-builder-<drv-name>.log. Always exits 0 once its
#       arguments are valid -- it runs AFTER a failure, and the caller re-raises
#       that failure's own status.
#
# Which derivations: only those whose BUILDER failed. Nix reports each of
# them with one of these (the wording of Nix 2.34 and the earlier one,
# https://github.com/NixOS/nix/tree/master/src/libstore/build):
#
#   error: Cannot build '<drv>'.            followed by  Reason: builder failed ...
#   error: builder for '<drv>' failed with exit code N
#   error: hash mismatch in fixed-output derivation '<drv>':
#          nix log <drv>                    (the "For full logs, run:" hint,
#                                            on a line of its own)
#   For full logs, run 'nix log <drv>'.     (the same hint, earlier wording)
#
# A `Cannot build` whose reason is `N dependency failed` names a dependent: it
# never ran a builder and has no log, so it is not collected. A build output
# also names every `.drv` it builds, fetches or garbage-collects, which is why
# this does not take every store path in the text: run 41201815981 did, sorted
# them, asked `nix log` for an unrelated fetch derivation first, and the
# failure of that one lookup ended the loop before it reached the derivation
# that failed.
#
# Every lookup is independent: a log nix cannot produce is recorded as such in
# the derivation's file and the next one is still tried. `nix log` reads the
# daemon's log store by path, so it answers even after the `.drv` itself has
# been garbage-collected (measured with Nix 2.34.8).
#
# Every lookup is bounded, so collection ends within MAX_DERIVATIONS times
# both bounds whatever the log store holds:
#
#   time   `nix log` runs under `timeout`, which signals its whole process
#          group; a lookup that runs out of time is recorded in its file as a
#          log nix could not produce, like any other failed lookup.
#   bytes  the file keeps at most the last KEPT_BYTES of a log, after a first
#          line naming how many bytes were dropped. The bound holds while the
#          log is read: the output streams through `tail -c`, which keeps only
#          the last KEPT_BYTES in memory, and nothing is written until the log
#          has ended, so no file -- in <out-dir> or the scratch directory --
#          ever holds more than the bound and that one line. A log within the
#          bound is kept whole, with no added line.

set -uo pipefail

# Bound the work for an output that names an implausible number of failures;
# the first ones are the ones that explain the rest.
readonly MAX_DERIVATIONS=20
# Lines of each builder log echoed into the job log, beside the full file,
# and the bytes they may take (a log can be one enormous line).
readonly TAIL_LINES=80
readonly TAIL_BYTES=$((64 * 1024))
# Per lookup: the time `nix log` may take, and the bytes of its log kept.
readonly LOOKUP_SECONDS=60
readonly KEPT_BYTES=$((64 * 1024 * 1024))
# The bytes of `nix log`'s own error output kept for a failed lookup.
readonly ERROR_BYTES=4096

usage() {
  sed -n '14,27p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# Print the failed derivations named in the file $1, in first-seen order.
failed_derivations() {
  local line pending="" window=0 drv
  local -A seen=()
  local drv_re="(/nix/store/[a-z0-9]{32}-[^\"' ]+\\.drv)"
  emit() {
    [ -n "${seen[$1]:-}" ] && return
    seen[$1]=1
    printf '%s\n' "$1"
  }
  # Only lines near a failure report matter; grep narrows a long build
  # output to them first (`-A 4` keeps the `Reason:` line that follows a
  # `Cannot build`). Colour escapes would split a store path from its quote,
  # so they are stripped first.
  while IFS= read -r line; do
    if [ -n "$pending" ]; then
      if [[ "$line" == *"Reason: builder failed"* ]]; then
        emit "$pending"
        pending=""
      elif [[ "$line" == *"Reason:"* ]] || [ "$window" -le 0 ]; then
        pending=""
      fi
      window=$((window - 1))
    fi
    if [[ "$line" =~ Cannot\ build\ \'${drv_re}\' ]]; then
      pending="${BASH_REMATCH[1]}"
      window=4
    elif [[ "$line" =~ builder\ for\ \'${drv_re}\'\ failed ]] ||
         [[ "$line" =~ fixed-output\ derivation\ \'${drv_re}\' ]] ||
         [[ "$line" =~ ^[[:space:]]*nix\ log\ ${drv_re}[[:space:]]*$ ]] ||
         [[ "$line" =~ run\ \'nix\ log\ ${drv_re}\' ]]; then
      drv="${BASH_REMATCH[1]}"
      emit "$drv"
    fi
  done < <(sed -E $'s/\x1b\\[[0-9;?]*[A-Za-z]//g' "$1" |
             grep -E -A 4 "Cannot build|builder for|fixed-output derivation|nix log")
}

# Write the builder log of derivation $1 to $2, bounded in time and bytes (see
# the header), using the scratch directory $3. Returns the status of the
# lookup -- 124 or 137 when it ran out of time -- with nix's error output, its
# last ERROR_BYTES, in $3/err.
fetch_log() {
  local drv="$1" file="$2" work="$3"
  local count="$work/count" err="$work/err"
  rm -f "$count" "$err"
  if ! mkfifo "$count" 2> "$err"; then
    return 1
  fi
  # nix's stdout reaches the outer pipeline through fd 3; its stderr goes to
  # the bounded error file. `tee` hands the byte count to the last stage
  # through a FIFO, which that stage reads before it writes anything: `tail
  # -c` emits only once the log has ended, so by then the count is final.
  (
    timeout --kill-after=5 "$LOOKUP_SECONDS" nix log "$drv" 2>&1 1>&3 3>&- |
      tail -c "$ERROR_BYTES" > "$err" 3>&-
    exit "${PIPESTATUS[0]}"
  ) 3>&1 |
    tee >(wc -c > "$count") |
    tail -c "$KEPT_BYTES" |
    {
      total=""
      read -r total < "$count"
      [[ "$total" =~ ^[0-9]+$ ]] || total=0
      if [ "$total" -gt "$KEPT_BYTES" ]; then
        printf 'ci_nix_builder_logs: dropped the first %d bytes of this %d-byte log; kept the last %d bytes\n' \
          "$((total - KEPT_BYTES))" "$total" "$KEPT_BYTES"
      fi
      cat
    } > "$file"
  return "${PIPESTATUS[0]}"
}

collect() {
  local output="$1" out_dir="$2" drv name file work status reason count=0
  if [ ! -r "$output" ]; then
    echo "ci_nix_builder_logs: no build output at $output; nothing to collect" >&2
    return 0
  fi
  if ! mkdir -p "$out_dir"; then
    echo "ci_nix_builder_logs: cannot create $out_dir; builder logs NOT kept" >&2
    return 0
  fi
  if ! work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nix-builder-logs.XXXXXX")"; then
    echo "ci_nix_builder_logs: cannot create a scratch directory; builder logs NOT kept" >&2
    return 0
  fi
  while IFS= read -r drv; do
    count=$((count + 1))
    if [ "$count" -gt "$MAX_DERIVATIONS" ]; then
      echo "ci_nix_builder_logs: more than $MAX_DERIVATIONS failed derivations; kept the first $MAX_DERIVATIONS" >&2
      break
    fi
    name="$(basename "$drv" .drv)"
    file="$out_dir/nix-builder-$name.log"
    echo "::group::nix builder log: $drv -> $file" >&2
    fetch_log "$drv" "$file" "$work"
    status=$?
    if [ "$status" -eq 0 ]; then
      tail -n "$TAIL_LINES" "$file" | tail -c "$TAIL_BYTES" >&2
    else
      if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
        reason="did not finish within $LOOKUP_SECONDS seconds"
      else
        reason="failed"
      fi
      # Keep the reason in the file the reader will open, not only here; what
      # a timed-out lookup printed before it was stopped is not kept.
      { echo "nix log $drv $reason; its builder log is not available on this runner:"
        cat "$work/err" 2> /dev/null; } > "$file"
      cat "$file" >&2
    fi
    echo "::endgroup::" >&2
  done < <(failed_derivations "$output")
  rm -rf "$work"
  if [ "$count" -eq 0 ]; then
    echo "ci_nix_builder_logs: $output names no failed derivation build" >&2
  fi
  return 0
}

run() {
  local out_dir="$1" name="$2" scratch rc
  shift 2
  scratch="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nix-step-$name.XXXXXX")" || {
    echo "ci_nix_builder_logs: cannot create a scratch file; running $1 without capture" >&2
    "$@"
    return
  }
  # stdout goes straight to the caller's stdout through fd 3; only stderr
  # enters the pipe, so `$(... run ...)` still captures exactly the command's
  # stdout. The pipeline is synchronous: tee has finished writing when the
  # status is read.
  { "$@" 2>&1 1>&3 3>&- | tee "$scratch" >&2; } 3>&1
  rc=${PIPESTATUS[0]}
  if [ "$rc" -ne 0 ]; then
    collect "$scratch" "$out_dir"
  fi
  rm -f "$scratch"
  return "$rc"
}

main() {
  case "${1:-}" in
    collect)
      [ "$#" -eq 3 ] || usage
      collect "$2" "$3"
      ;;
    run)
      [ "$#" -ge 5 ] && [ "$4" = "--" ] || usage
      local out_dir="$2" name="$3"
      shift 4
      run "$out_dir" "$name" "$@"
      ;;
    *)
      usage
      ;;
  esac
}

main "$@"
