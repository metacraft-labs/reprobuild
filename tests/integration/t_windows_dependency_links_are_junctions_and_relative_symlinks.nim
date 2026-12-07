## Cross-Repo-Source-Consumption SC-AREQ3 (§5.2.1): on Windows a
## repository's `.repro/deps/<name>` is a directory junction, the links
## inside a store realisation are relative symbolic links, and when a
## symbolic link cannot be created the refusal names Developer Mode — the
## realisation is never filled with a copy instead.
##
## Exercises the link primitives the engine uses
## (`repro_core/dependency_links`) against the real file system. The
## Developer Mode leg runs only when this host cannot create a symbolic link
## (Developer Mode off and no SeCreateSymbolicLinkPrivilege); on a host that
## can, it is skipped with that reason, because enabling or disabling
## Developer Mode needs elevation a test must not take.
##
## On any other OS the whole case is skipped with a stated reason: junctions
## and the Developer Mode rule exist only on Windows. The POSIX shapes are
## covered by t_lock_pinned_producers_share_one_store_realisation.
##
## Falsifying mutation: making `createRepositoryDependencyLink` create a
## symbolic link (or `createStoreDependencyLink` an absolute junction) fails
## the shape checks; making a failed symlink fall back to a copy fails the
## refusal check.

import std/[os, osproc, strutils, unittest]
import repro_test_support/reasoned_skip

import repro_core/dependency_links
import repro_core/link_target

suite "Windows dependency links":

  test "t_windows_dependency_links_are_junctions_and_relative_symlinks":
    when not defined(windows):
      checkpoint("skipped — directory junctions and the Developer Mode " &
        "rule of SC-AREQ3 exist only on Windows")
      skip("directory junctions exist only on Windows")
    else:
      let scratch = getTempDir() / "deps-links-win-" & $getCurrentProcessId()
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)
      let target = scratch / "store" / "sources" / "lib" / "rev1"
      createDir(target)
      writeFile(target / "marker.txt", "x")

      # A repository link is a junction to the absolute target.
      let repoDeps = scratch / "repo" / ".repro" / "deps"
      createDir(repoDeps)
      createRepositoryDependencyLink(repoDeps / "lib", target)
      check isDirectoryJunction(repoDeps / "lib")
      check fileExists(repoDeps / "lib" / "marker.txt")
      check cmpPaths(resolvedSymlinkTarget(repoDeps / "lib"), target) == 0

      # A store link is a RELATIVE symbolic link, or a Developer Mode refusal.
      let realDeps = scratch / "store" / "sources" / "app" / "rev2" /
        ".repro" / "deps"
      createDir(realDeps)
      var refused = ""
      try:
        createStoreDependencyLink(realDeps / "lib", "../../../../lib/rev1")
      except DependencyLinkError as err:
        refused = err.msg
      if refused.len > 0:
        checkpoint(refused)
        check "Developer Mode" in refused
        # Never a copy in its place.
        check not dirExists(realDeps / "lib")
        check not fileExists(realDeps / "lib" / "marker.txt")
      else:
        check symlinkExists(realDeps / "lib")
        check not isDirectoryJunction(realDeps / "lib")
        check readSymlinkTarget(realDeps / "lib").replace('\\', '/') ==
          "../../../../lib/rev1"
        check fileExists(realDeps / "lib" / "marker.txt")
