## The catalog's `nim-fork` recipe is pinned to the fork this repository's
## flake builds.
##
## reprobuild-pm Distribution-And-Packaging.md §5.3, decision N and its
## amendment N1: an installed prefix ships the catalog's `nim-fork`, and
## `.#prefix` refuses it (`reprobuild_dist.nimForkGuardScript`) unless its
## recorded revision is `flake.lock`'s `nim-fork-src`. The two pins live in
## two repositories, and nothing compared them before a prefix build ran:
## reprobuild `02459dc40` moved `nim-fork-src` to `8384ff3f` while the
## catalog stayed at `197089cd`, and every armv7 `.#prefix` build refused
## until both moved (measured 2026-11-12 at reprobuild `7928e5a0f`, catalog
## `2c58192`). This check fails at the commit that moves one pin alone.
##
## Decision N names the recipe's `dist/` trees too: they are the ones the
## fork's derivation adds (`nix/pkgs/by-name/re/reprobuild/nim-fork.nix`, as
## `flake.nix` calls it). The guard compares only the fork's revision, so a
## catalog that moved `NimForkRevision` alone would ship a compiler built
## against other vendored trees than the dev shell's and still pass it; the
## second case catches that. Four of the trees are `flake.lock` inputs
## (`nim-stew-src`, `nim-results-src`, `nim-checksums-src`,
## `nim-nimony-src`). The fifth, codetracer-trace-format-nim, the flake
## derives from the CodeTracer pin (`nix/codetracer-pin.nix`) instead of
## locking it, so it is read from `.github/sibling-repos`, where
## `scripts/check_sibling_lock_pins.py` holds `codetracer-trace-format-nim=`
## to that same evaluation (`ctTraceFormatSrc`).
##
## What it reads, and why those: `flake.lock`'s `nim-fork-src` is the fork
## the dev shell builds; the catalog revision is the one this repository's
## committed `repro.lock` pins (the revision CI clones the sibling at, and
## the one `stage_release_catalog.sh` ships); the recipe is read out of git
## at that revision, not from the sibling's working tree, which may have
## moved.
##
## NO MOCKS: the real lock files and the real catalog checkout. Without a
## checkout holding the pinned revision ($REPROBUILD_PACKAGES_ROOT, else
## ../reprobuild-packages) the case skips with the reason, and fails in a
## gate run.

import std/[json, os, osproc, strutils, unittest]

import repro_core/sibling_source_policy
import repro_test_support/reasoned_skip

const RepoRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir

proc flakeForkRevision(): string =
  parseFile(RepoRoot / "flake.lock")["nodes"]["nim-fork-src"]["locked"][
    "rev"].getStr

proc hex40After(text, marker: string; start = 0): string =
  ## The 40-hex value that immediately follows `marker` at or after `start`,
  ## or "" when there is none. Plain string scanning, not `std/re`: that
  ## module loads libpcre at run time, which no other test here needs and
  ## which a host without it (the stock-compiler Windows build, or any run
  ## outside the dev shell) does not have, so the case would crash instead
  ## of reporting.
  let at = text.find(marker, start)
  if at < 0:
    return ""
  let value = text.substr(at + marker.len, at + marker.len + 39)
  if value.len == 40 and value.allCharsInSet(HexDigits - {'A' .. 'F'}):
    value
  else:
    ""

proc firstHex40From(text: string; start: int): string =
  ## The first run of exactly 40 lowercase hex digits at or after `start`,
  ## or "". A recipe archive's revision is its url's first such run: the
  ## sha256 after it is 64 digits long, so it never matches.
  var i = max(start, 0)
  while i < text.len:
    if text[i] in HexDigits - {'A' .. 'F'}:
      var j = i
      while j < text.len and text[j] in HexDigits - {'A' .. 'F'}:
        inc j
      if j - i == 40:
        return text.substr(i, j - 1)
      i = j
    else:
      inc i
  ""

proc lockedCatalogRevision(): string =
  ## The `reprobuild-packages` deps entry's revision, read the way
  ## `scripts/release/stage_release_catalog.sh` reads it: the one inline
  ## table that names the catalog and carries a 40-hex revision (the
  ## `packages` entry of the same name carries none).
  let text = readFile(RepoRoot / "repro.lock").replace("\r", "")
  const head = "{ name = \"reprobuild-packages\","
  var found: seq[string]
  var at = text.find(head)
  while at >= 0:
    let close = text.find('}', at)
    let entry = if close < 0: text.substr(at) else: text.substr(at, close)
    for marker in ["{ revision = \"", " revision = \"", ",revision = \""]:
      let rev = entry.hex40After(marker)
      if rev.len > 0:
        found.add(rev)
        break
    at = text.find(head, at + head.len)
  doAssert found.len == 1,
    "repro.lock pins " & $found.len & " reprobuild-packages revisions"
  found[0]

proc catalogCheckout(): string =
  for candidate in [getEnv("REPROBUILD_PACKAGES_ROOT"),
                    RepoRoot.parentDir / "reprobuild-packages"]:
    if candidate.len > 0 and dirExists(candidate):
      return candidate
  ""

proc flakeInputRevision(input: string): string =
  ## The locked revision of the root input `input`, followed through
  ## `root.inputs` (lock node names move with each relock).
  let nodes = parseFile(RepoRoot / "flake.lock")["nodes"]
  let node = nodes["root"]["inputs"][input].getStr
  nodes[node]["locked"]["rev"].getStr

proc derivedTraceFormatRevision(): string =
  ## `.github/sibling-repos`' one `codetracer-trace-format-nim=<rev>` entry:
  ## the revision the flake derives from the CodeTracer pin, as
  ## `scripts/check_sibling_lock_pins.py` enforces.
  ## Read through `siblingReposEntries`, as clone-siblings reads the file: a
  ## trailing `# comment` is not part of the revision.
  var found: seq[string]
  for entry in siblingReposEntries(
      readFile(RepoRoot / ".github" / "sibling-repos")):
    if entry.hasRef and entry.name == "codetracer-trace-format-nim":
      found.add(entry.reference)
  doAssert found.len == 1 and found[0].len == 40,
    ".github/sibling-repos lists codetracer-trace-format-nim as " & $found
  found[0]

proc lockedRecipe(catalogRev: string): tuple[output: string, exitCode: int] =
  ## The nim-fork recipe as `git show` reads it at `catalogRev`.
  let root = catalogCheckout()
  if root.len == 0:
    (output: "no catalog checkout", exitCode: 1)
  else:
    execCmdEx("git -C " & quoteShell(root) & " show " & catalogRev &
      ":packages/source/nim-fork/repro.nim")

template unreadable(catalogRev, output: string) =
  ## Skip with the reason, or fail it in a gate run.
  let reason = "cannot read packages/source/nim-fork/repro.nim at " &
    "reprobuild-packages " & catalogRev & " (set REPROBUILD_PACKAGES_ROOT " &
    "or clone ../reprobuild-packages): " & output
  if getEnv("REPROBUILD_GATE_RUN") == "1":
    checkpoint(reason)
    check false
  else:
    skip(reason)

suite "the catalog's nim-fork is the fork the flake builds":
  test "the recipe at the locked catalog revision pins flake.lock's nim-fork-src":
    let flakeRev = flakeForkRevision()
    let catalogRev = lockedCatalogRevision()
    let show = lockedRecipe(catalogRev)
    if show.exitCode != 0:
      unreadable(catalogRev, show.output)
    else:
      let recipeRev = show.output.hex40After("NimForkRevision* = \"")
      check recipeRev.len == 40
      checkpoint("flake.lock nim-fork-src is " & flakeRev &
        "; reprobuild-packages " & catalogRev & " pins nim-fork " & recipeRev &
        ". Move the recipe's NimForkRevision and sha256 to the flake's " &
        "revision, then `repro lock update reprobuild-packages`.")
      check recipeRev == flakeRev

  test "the recipe's dist/ trees are the ones the flake's fork derivation vendors":
    let catalogRev = lockedCatalogRevision()
    let show = lockedRecipe(catalogRev)
    if show.exitCode != 0:
      unreadable(catalogRev, show.output)
    else:
      # `(dist/<directory>, the revision reprobuild builds that tree at)`,
      # the five `cp -r` lines of nim-fork.nix's vendoring step.
      let expected = [
        ("codetracer-trace-format-nim", derivedTraceFormatRevision()),
        ("nim-stew", flakeInputRevision("nim-stew-src")),
        ("nim-results", flakeInputRevision("nim-results-src")),
        ("checksums", flakeInputRevision("nim-checksums-src")),
        ("nimony", flakeInputRevision("nim-nimony-src"))]
      for (dir, want) in expected:
        let at = show.output.find("(\"" & dir & "\", PinnedArchive(")
        let got = if at < 0: "" else: show.output.firstHex40From(at)
        if got != want:
          checkpoint("reprobuild-packages " & catalogRev & " vendors dist/" &
            dir & " at " &
            (if got.len == 0: "<no NimForkDist entry>" else: got) &
            "; reprobuild builds it at " & want & ". Move that NimForkDist " &
            "archive's url and sha256, then `repro lock update " &
            "reprobuild-packages`.")
        check want.len == 40
        check got == want
