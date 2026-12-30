## Verify-only's per-commit clone reads no system and no global git
## configuration (Unified-Locking-And-Hooks.md §18.2: verify-only fetches
## nothing). A filter driver set there (git-lfs is a common one) would run at
## the clone's checkout for paths the candidate's .gitattributes mark, and
## git-lfs would then fetch from a URL the candidate chose.
##
## * ``t_verify_only_runs_no_host_filter_driver``: a global and a system
##   configuration (given by GIT_CONFIG_GLOBAL and GIT_CONFIG_SYSTEM, which
##   the gate's environment passes on) each define a smudge filter that
##   creates its own marker file. The candidate marks
##   a file for it in a commit below the tip, so the per-commit clone checks
##   that file out. The run passes, the commit's record is in the handoff,
##   and neither marker exists. Vacuity guard: a plain `git clone` of the
##   same repository under each configuration alone runs its filter.
##
## Two layers keep the filter from running, and the test checks the property
## they share, not either layer:
##
## * the environment of the clone's init, gitlink check and checkout reads no
##   system and no global configuration, so no driver is defined there;
## * the clone's own ``.git/info/attributes`` holds ``* -filter -diff
##   -merge``, which outranks every ``.gitattributes`` in the tree, so no
##   filter, diff or merge driver runs for any path of the clone in any git
##   call, whatever configuration that call reads.
##
## Either layer alone keeps the markers absent, so dropping only one of them
## survives this test. Mutant: both layers dropped together (the clone's git
## reads the global and the system configuration again, and the clone has no
## ``info/attributes``); the markers then exist.
##
## Not checked here: a clean filter that the lock computation's later git
## reads of the clone (which keep the process's environment) would run on a
## racily-clean file. Whether a file is racily clean depends on the
## filesystem's timestamp granularity and on timing, so such a case could
## pass without reaching the filter at all.

import std/[os, unittest]
import repro_test_support/reasoned_skip
import verify_only_harness

proc filterConfig(marker: string): string =
  ## A git configuration (global or system) whose smudge filter creates
  ## ``marker``.
  "[filter \"probe\"]\n\tsmudge = touch " & marker & "; cat\n"

suite "verify-only reads no host git configuration":
  test "t_verify_only_runs_no_host_filter_driver":
    when defined(windows):
      skip("the marker filter is a POSIX shell command")
    else:
      let fx = setupVerifyFixture("host-filter")
      let marker = fx.scratch / "filter-ran"
      let global = fx.scratch / "host-gitconfig"
      writeFile(global, filterConfig(marker))
      let systemMarker = fx.scratch / "system-filter-ran"
      let system = fx.scratch / "host-system-gitconfig"
      writeFile(system, filterConfig(systemMarker))
      # The candidate: a commit below the tip marks a file for the filter
      # (the per-commit clone checks it out), then the tip.
      writeFile(fx.app / ".gitattributes", "*.probe filter=probe\n")
      discard fx.g(fx.app, "add .gitattributes")
      let below = fx.commitIn(fx.app, "x.probe", "payload\n", "mark a file")
      let tip = fx.commitIn(fx.app, "a.txt", "a\n")
      let path = fx.handoffPath()
      let res = fx.dispatch(DispatchCall(verifyOnly: @[path],
        refsFile: fx.writeRefs(refsLine(tip, fx.base)),
        env: "env -u GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL=" & q(global) &
          " GIT_CONFIG_SYSTEM=" & q(system)))
      checkpoint(res.output)
      check res.code == 0
      check exists(path)
      if exists(path):
        # Anti-vacuity: the commit with the marked file was checked out.
        var paths: seq[string]
        for r in readHandoff(path).records: paths.add(r.path)
        check recordRel(below) in paths
      check not fileExists(marker)
      check not fileExists(systemMarker)

      # Vacuity guard: each configuration alone runs its filter in a plain
      # clone, so the markers' absence above is the gate's doing.
      let probe = fx.scratch / "filter-ran-probe"
      writeFile(global, filterConfig(probe))
      discard run("GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=" & q(global) &
        " " & q(fx.git) & " clone -q " & q(fx.app) & " " &
        q(fx.scratch / "plain-clone"))
      check fileExists(probe)
      let systemProbe = fx.scratch / "system-filter-ran-probe"
      writeFile(system, filterConfig(systemProbe))
      discard run("env -u GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL=/dev/null " &
        "GIT_CONFIG_SYSTEM=" &
        q(system) & " " & q(fx.git) & " clone -q " & q(fx.app) & " " &
        q(fx.scratch / "plain-clone-system"))
      check fileExists(systemProbe)
