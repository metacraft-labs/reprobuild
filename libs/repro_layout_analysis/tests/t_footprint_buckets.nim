## Footprint (T1) over a real Cargo target, a synthetic workspace bundle and
## an action-cache directory: every bucket is reported with its portability,
## stale bytes are those `repro cargo gc` would free, and the buckets sum to
## `du --apparent-size --bytes` of the directories read.
##
## FIXTURE: a two-target crate (library and binary, no dependencies) built
## with the real cargo into its own target directory. The first build is
## recorded as a live set; that target is "fresh". A second build under
## another dev-profile opt-level gives every unit a new hash and leaves the
## first build's units, and their incremental state, behind; it is recorded
## as the only retained live set (K = 1), so the first build's units are
## stale.
##
## INDEPENDENT COUNTS: the apparent bytes of the directories, and, for the
## stale bytes, of a hard-link-preserving copy of the target before and
## after a real (not dry-run) `repro cargo gc` with K = 1 and no minimum age.
## The count is a `perl` walk (`File::Find`, `lstat`): every non-directory
## once per inode, symlinks not followed, directories 0 -- what GNU
## `du --apparent-size --bytes -c` totals, on any host. `du -sbc` itself is
## GNU-only (BSD and macOS `du` have no byte unit), so it is used only as a
## cross-check where it exists: the two must agree.
##
## NEGATIVE CONTROL: the fresh target reports zero stale bytes, both with
## its live set and, without one, under the newest-per-crate estimate.
##
## NO MOCKS: real cargo and rustc, a real filesystem, `perl` (and GNU `du`
## where present).

import std/[json, os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_cargo_gc/[types, gc, record, real_cargo]
import repro_layout_analysis

proc run(cmd, cwd: string; env = ""): string =
  let (output, code) = execCmdEx(env & cmd, workingDir = cwd)
  if code != 0:
    checkpoint(cmd & "\n" & output)
    raise newException(OSError, "command failed (" & $code & "): " & cmd)
  output

const ApparentBytesScript = "use File::Find; my (%seen, $t); " &
  "find({no_chdir => 1, wanted => sub { my @s = lstat($_) or return; " &
  "return if -d _; $t += $s[7] unless $seen{\"$s[0]:$s[1]\"}++; }}, @ARGV); " &
  "print $t + 0, \"\\n\";"

proc gnuDuBytes(paths: openArray[string]): int64 =
  ## `du -sbc`'s total where `du` is GNU's; -1 elsewhere.
  let (version, code) = execCmdEx("du --version")
  if code != 0 or "GNU coreutils" notin version:
    return -1
  var cmd = "du -sbc"
  for p in paths: cmd.add " " & quoteShell(p)
  for line in run(cmd, "/").splitLines:
    if line.endsWith("\ttotal"):
      return parseBiggestInt(line.split('\t')[0])
  raise newException(ValueError, "no du total")

proc duBytes(paths: varargs[string]): int64 =
  ## The apparent bytes under `paths`, hard links counted once across all of
  ## them (see INDEPENDENT COUNTS), cross-checked with GNU `du` when present.
  var cmd = "perl -e " & quoteShell(ApparentBytesScript)
  for p in paths: cmd.add " " & quoteShell(p)
  result = parseBiggestInt(run(cmd, "/").strip())
  let gnu = gnuDuBytes(paths)
  if gnu >= 0:
    checkpoint("perl " & $result & " GNU du " & $gnu)
    doAssert gnu == result, "the portable count disagrees with GNU du"

proc realCargo(): string =
  let found = findExe("cargo", followSymlinks = false)
  if found.len == 0: return ""
  if isCargoShim(found):
    return cargoBehindShim(found, getEnv("PATH"), "")
  found

proc cargoBuild(cargo, project, target: string; optLevel: int): seq[string] =
  ## Build and return cargo's JSON message lines.
  let env = "CARGO_TARGET_DIR=" & quoteShell(target) &
    " CARGO_PROFILE_DEV_OPT_LEVEL=" & $optLevel & " CARGO_INCREMENTAL=1 "
  let output = run(quoteShell(cargo) & " build --offline --quiet " &
    "--message-format=json", project, env)
  for line in output.splitLines:
    if line.startsWith("{"): result.add line

proc recordOnly(target: string; lines: seq[string]) =
  ## Make this build the only retained live set.
  removeDir(target / StoreDirName)
  discard recordLiveSet(target, lines, keepSets = 1)

proc bucket(env: Envelope; name: string): JsonNode =
  for r in env.rows:
    if r["bucket"].getStr == name: return r
  nil

proc bytesOf(env: Envelope; name: string): int64 =
  env.bucket(name)["bytes"]["value"].getBiggestInt

proc footprint(cargoTargets: seq[string]; bundles: seq[string] = @[];
               actionCache: seq[string] = @[]): Envelope =
  footprintEnvelope(FootprintRequest(cargoTargets: cargoTargets,
    bundles: bundles, actionCacheRoots: actionCache,
    cargoKeepSets: 1), EnvelopeScope(repo: "fixture"), MeasuredAgainst())

suite "footprint buckets":
  setup:
    let cargo = realCargo()
    if cargo.len == 0:
      skip("needs cargo")
    let dir = createTempDir("footprint_", "")
    let project = dir / "fixture_pkg"
    createDir(project / "src")
    writeFile(project / "Cargo.toml", "[package]\nname = \"fixture_pkg\"\n" &
      "version = \"0.1.0\"\nedition = \"2021\"\n")
    writeFile(project / "src/lib.rs",
      "pub fn total(v: &[u64]) -> u64 { v.iter().sum() }\n" &
      "pub fn label(n: u32) -> String { format!(\"n={}\", n) }\n")
    writeFile(project / "src/main.rs",
      "fn main() { println!(\"{} {}\", fixture_pkg::total(&[1, 2]), fixture_pkg::label(3)); }\n")
    let target = dir / "target"

  teardown:
    removeDir(dir)

  test "a fresh target has no stale bytes and its buckets sum to du":
    recordOnly(target, cargoBuild(cargo, project, target, 0))
    let env = footprint(@[target])
    checkpoint($env.toJson)
    check bytesOf(env, "stale") == 0
    check bytesOf(env, "outputs") > 0
    check bytesOf(env, "intermediates") > 0
    check bytesOf(env, "tool-owned-caches") > 0
    check env.bucket("tool-owned-caches")["portability"].getStr == "local-only"
    check env.bucket("outputs")["needed_for_correctness"].getBool
    check env.bucket("total")["bytes"]["value"].getBiggestInt == duBytes(target)
    check env.findings.len == 0

  test "without a live set the fresh target is still judged to have no stale units":
    discard cargoBuild(cargo, project, target, 0)
    removeDir(target / StoreDirName)
    let env = footprint(@[target])
    check bytesOf(env, "stale") == 0
    check env.bucket("stale")["stale_method"].getStr.startsWith("newest-per-crate")
    check env.gaps.join("\n").contains("no live set recorded")
    check env.status == esPartial

  test "a rebuilt target reports the superseded units as stale, as cargo gc frees them":
    discard cargoBuild(cargo, project, target, 0)
    recordOnly(target, cargoBuild(cargo, project, target, 1))
    let env = footprint(@[target])
    checkpoint($env.toJson)
    let stale = bytesOf(env, "stale")
    check stale > 0
    check env.bucket("stale")["stale_method"].getStr.startsWith("live-sets")
    let staleOf = env.bucket("stale")["stale_of"]
    check staleOf.hasKey("intermediates")
    check staleOf.hasKey("tool-owned-caches") # the first build's incremental state
    check env.bucket("total")["bytes"]["value"].getBiggestInt == duBytes(target)
    check env.findings.len == 1
    # Independent: what a real sweep of a copy frees.
    let copy = dir / "target-copy"
    discard run("cp -a " & quoteShell(target) & " " & quoteShell(copy), dir)
    let before = duBytes(copy)
    let report = collectGarbage(copy, GcConfig(keepSets: 1, minAgeSeconds: 0))
    check report.errors.len == 0
    let after = duBytes(copy)
    checkpoint("du before " & $before & " after " & $after & " stale " & $stale)
    check before - after == stale
    # The estimate without a live set agrees on this target.
    removeDir(target / StoreDirName)
    let estimated = footprint(@[target])
    check bytesOf(estimated, "stale") > 0

  test "bundle halves, a superseded half and the action cache are buckets of their own":
    let bundle = dir / "bundle"
    let system = bundle / "x86_64-linux"
    for (rel, size) in [("nix/aaa111/part-0000", 3000), ("nix/old999/part-0000", 1200),
                        ("native-store/bbb222/part-0000", 700)]:
      createDir((system / rel).parentDir)
      writeFile(system / rel, repeat('x', size))
    createDir(bundle / "sources/ccc333")
    writeFile(bundle / "sources/ccc333/part-0000", repeat('y', 500))
    writeFile(system / "latest.json",
      """{"halves": {"nix": "aaa111", "native_store": "bbb222", "sources": "ccc333"}}""")
    let cache = dir / "action-cache"
    createDir(cache / "ab")
    writeFile(cache / "ab/record", repeat('z', 900))
    let env = footprint(@[], @[bundle], @[cache])
    checkpoint($env.toJson)
    check bytesOf(env, "bundle-nix") >= 3000
    check bytesOf(env, "bundle-nix") < 4200
    check bytesOf(env, "bundle-native") >= 700
    check bytesOf(env, "bundle-sources") >= 500
    check bytesOf(env, "stale") >= 1200
    check env.bucket("stale")["stale_of"].hasKey("bundle-nix")
    check bytesOf(env, "action-cache") >= 900
    check env.bucket("bundle-nix")["portability"].getStr == "portable"
    check env.bucket("total")["bytes"]["value"].getBiggestInt == duBytes(bundle, cache)
