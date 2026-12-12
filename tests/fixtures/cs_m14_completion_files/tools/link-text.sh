#!/bin/sh
# Stands in for the linker of `csm14-describe`'s compile in one case of
# test_cs_m14_package_build_generates_completion_files: where the binary
# goes, it writes a file that is not a program and is not executable, the
# way a binary for another machine cannot be run on the build host. The file
# is the compile's objects linked into one relocatable object (`-r`), so it
# carries the program's Executable Protocol Note as a linked program would,
# and nothing can run it. The compile before it (Nim's) is the real one.
out=""
objects=""
# A long link line reaches the linker as `@<response file>`: read it too.
args="$*"
for arg in "$@"; do
  case "$arg" in
    @*)
      while IFS= read -r line || [ -n "$line" ]; do
        args="$args $line"
      done < "${arg#@}"
      ;;
  esac
done
# shellcheck disable=SC2086 # split the collected words on purpose
set -- $args
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -o?*) out="${1#-o}" ;;
    *.o) objects="$objects $1" ;;
  esac
  shift
done
if [ -z "$out" ] || [ -z "$objects" ]; then
  echo "link-text: no -o <output> or no object on the command line" >&2
  exit 1
fi
# The C compiler is on the compile's PATH (no coreutils are): it links the
# objects into one relocatable object, which no loader runs and which the
# linker does not mark executable.
for compiler in "${CC:-}" cc gcc clang; do
  if [ -n "$compiler" ] && command -v "$compiler" >/dev/null 2>&1; then
    # shellcheck disable=SC2086 # one word per object
    exec "$compiler" -r -nostdlib -o "$out" $objects
  fi
done
echo "link-text: no C compiler on PATH" >&2
exit 1
