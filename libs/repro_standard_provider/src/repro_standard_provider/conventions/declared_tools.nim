## The tool lists a convention reads when it recognises a package by the
## toolchain it declares.
##
## A package declares the tools its build runs in ``nativeBuildDeps:`` (the
## BUILD-platform tools bucket) or, on a native build, where the build machine
## is the target, in ``uses:``. A cross build (``--target``) refuses a tool in
## ``uses:``, so a package that cross-builds can only declare its compiler in
## ``nativeBuildDeps:``. A convention that recognised a compiler from ``uses:``
## alone would never claim such a package, so recognition and the per-package
## toolchain lookups read both lists, and where a package names tools in both,
## the ``nativeBuildDeps:`` entries come first.
##
## The conventions scan the recipe text line by line (recognition runs before
## the recipe is compiled). ``declaredToolListHeader`` is the one place that
## says which lines open a tool list, so every scan accepts the same headers.

import std/strutils

const
  nativeBuildDepsHeader* = "nativeBuildDeps:"
  usesHeader* = "uses:"

proc declaredToolListHeader*(stripped: string): string =
  ## The tool-list header that the whitespace-stripped, comment-free recipe
  ## line ``stripped`` opens: ``"nativeBuildDeps:"``, ``"uses:"``, or ``""``
  ## when the line opens neither. The caller reads the list's inline entries
  ## from ``stripped[result.len .. ^1]``.
  if stripped.startsWith(nativeBuildDepsHeader):
    nativeBuildDepsHeader
  elif stripped.startsWith(usesHeader):
    usesHeader
  else:
    ""

proc preferNativeBuildDeps*(nativeTools, usesTools: openArray[string]):
    seq[string] =
  ## One package's declared tools, ``nativeBuildDeps:`` entries first, then
  ## the ``uses:`` entries not already named there.
  for tool in nativeTools:
    if result.find(tool) < 0:
      result.add(tool)
  for tool in usesTools:
    if result.find(tool) < 0:
      result.add(tool)
