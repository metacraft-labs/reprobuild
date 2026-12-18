## The recipe compile names each library directory it builds against by the
## same root on every host, wherever the directory lies.
##
## A library directory the compile reaches by absolute path gets a named,
## content-identified root (`lib-<parent>-<dir>`), so the compile's record
## crosses hosts whose library trees hold the same bytes
## (Edge-Derived-Identities.md §3.2 item 2, §7.2 step 2). Directories under
## `/opt` and `/var` were skipped with the operating system's own: such a
## library then entered the compile's key by its physical path, and a host
## whose libraries lay under `/opt` (an installed engine's workspace at
## `/opt/ws`) could never share the compile with one whose libraries lay
## elsewhere.
##
## The property: the same library under `/opt/ws` and under `/srv/x` gets the
## same named root. Negative control: a directory of the operating system
## (`/usr/...`) gets none, so the check can see a directory left unnamed.
##
## MOCK POLICY: none. The roots are computed by the production procedure
## from paths that need not exist: it reads no directory for them.

import std/[os, unittest]
import repro_build_engine
import repro_cli_support
import repro_interface_artifacts
import repro_local_store

proc labelFor(config: BuildEngineConfig; dir: string): string =
  ## The label of the root `config` declares for exactly `dir`, or "".
  for root in config.portableRoots:
    if root.path == dir:
      return root.label
  ""

proc withRoots(anchors: openArray[string]): BuildEngineConfig =
  ## A portable configuration (one project root, so portable identity is
  ## on) with the library roots `anchors` add.
  var config = defaultBuildEngineConfig("/nonexistent/cache")
  config.portableRoots = @[
    LogicalRoot(label: "project", path: "/home/u/project", kind: lrkTracked)]
  withLibraryAnchorRoots(config, anchors)

suite "library anchors are named wherever they lie":
  test "a library under /opt is named like the same library elsewhere":
    let atOpt = withRoots(["/opt/ws/io-mon/src"])
    let atSrv = withRoots(["/srv/x/io-mon/src"])
    checkpoint("opt: " & labelFor(atOpt, "/opt/ws/io-mon/src") &
      " srv: " & labelFor(atSrv, "/srv/x/io-mon/src"))
    check labelFor(atSrv, "/srv/x/io-mon/src") == "lib-io_mon-src"
    check labelFor(atOpt, "/opt/ws/io-mon/src") == "lib-io_mon-src"

  test "a library under /var is named too":
    let atVar = withRoots(["/var/lib/ws/io-mon/src"])
    check labelFor(atVar, "/var/lib/ws/io-mon/src") == "lib-io_mon-src"

  test "negative control: an operating-system directory is not named":
    let atUsr = withRoots(["/usr/lib/nim/lib"])
    check labelFor(atUsr, "/usr/lib/nim/lib") == ""

suite "library anchors are mapped out of the provider binary wherever they lie":
  # The compile maps each anchor that is not an operating-system directory
  # out of the C sources' `__FILE__` (`-ffile-prefix-map=<anchor>=.`), or the
  # provider binary embeds the path and its record cannot cross hosts
  # (Caching-Architecture D4). Anchors under `/opt` and `/var` were left
  # unmapped with the operating system's own.
  proc mapped(anchors: openArray[string]; anchor: string): bool =
    "--passC:" & quoteShell("-ffile-prefix-map=" & anchor & "=.") in
      recipeRelativeProviderDefines(anchors)

  test "a library under /opt or /var is mapped":
    let anchors = ["/opt/ws/reprobuild", "/var/lib/ws/io-mon/src", "/usr",
      "/opt", "/usr/lib/nim/lib"]
    check mapped(anchors, "/opt/ws/reprobuild")
    check mapped(anchors, "/var/lib/ws/io-mon/src")

  test "negative control: the operating system's directories are not mapped":
    let anchors = ["/opt/ws/reprobuild", "/usr", "/opt", "/var",
      "/usr/lib/nim/lib"]
    check not mapped(anchors, "/usr")
    check not mapped(anchors, "/opt")
    check not mapped(anchors, "/var")
    check not mapped(anchors, "/usr/lib/nim/lib")
