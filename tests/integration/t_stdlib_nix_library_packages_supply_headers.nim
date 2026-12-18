## A recipe that compiles against a stdlib library package under
## `--tool-provisioning=nix` finds the library's header, its shared library
## and its pkg-config module.
##
## ## The defect this protects against
##
## The stdlib packages `ncurses`, `readline`, `zlib`, `xz`, `pcre2` and
## `sqlite` named a single nixpkgs output (the default one, or `pcre2.out`). nixpkgs splits these
## packages: the shared libraries are in `out` (the CLI in `bin`), and the
## headers and `.pc` files are in `dev`. `resolveNixTool` threads every
## realized output's `include/`, `lib/` and `lib/pkgconfig` onto CPATH,
## LIBRARY_PATH and PKG_CONFIG_PATH, but only the outputs it realized, so a
## consumer got no `zlib.h`, `lzma.h`, `ncurses.h`, `readline/readline.h`,
## `pcre2.h` or `sqlite3.h`. An autotools configure then skips the feature
## silently: CPython built "successfully" without `zlib`, `_lzma`,
## `_curses`, `readline` and `_sqlite3`.
##
## ## What is exercised, and what is mocked
##
## MOCK POLICY -- NO MOCKS. Each case takes the REGISTERED stdlib package
## (the modules below are imported for their `package` blocks) as `uses:`
## projects it (`profileToolUse`), realizes it through the engine's real
## Nix tool resolver (`resolveNixTool`: the provisioning edge, the
## `reprobuild-nix-daemon` helper and the host's Nix, against the canonical
## nixpkgs pin), and then runs what a configure probe runs: it compiles and
## links a C program that includes the package's header and calls one of
## its symbols, runs it, and asks `pkg-config --exists` for the package's
## module. The probe's CPATH, LIBRARY_PATH and PKG_CONFIG_PATH are composed
## ONLY from the resolved profile's `cpathList`, `libraryPathList` and
## `pkgConfigSearchList`, which is what a consuming action receives.
##
## The C compiler and `pkg-config` are the stdlib's own `gcc` and
## `pkg-config` packages, resolved the same way. They are the catalog's
## tools from the same nixpkgs pin, so the probe does not depend on whether
## the host has a `cc` at all, and the compiler's libc is the one the
## libraries were built against. Neither tool carries the libraries' headers
## (nixpkgs' `gcc` wrapper adds only libc's), so a header the probe finds
## came from the package under test.
##
## ## Skips, each announced
##
## Not Linux or macOS (`resolveNixTool` refuses on Windows), or `nix` is not
## on `PATH`. The first run substitutes the packages from cache.nixos.org.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_core/process_streams
import repro_interface_artifacts
import repro_home_apply/package_catalog
import repro_test_support
import repro_test_support/owned_processes
import repro_test_support/process_fixtures
import repro_test_support/reasoned_skip
import repro_tool_profiles
when not defined(windows):
  import repro_build_engine
# Imported for their ``package`` blocks, which register the stdlib records
# ``profileToolUse`` projects.
{.push warning[UnusedImport]: off.}
import repro_dsl_stdlib/packages/m9r28_longtail
import repro_dsl_stdlib/packages/host_system_tools
import repro_dsl_stdlib/packages/pcre2
import repro_dsl_stdlib/packages/sqlite
import repro_dsl_stdlib/packages/gcc
import repro_dsl_stdlib/packages/pkg_config
{.pop.}

const RepoMarker = "repro.nim"

const PlatformSkipReason =
  "[platform N/A] t_stdlib_nix_library_packages_supply_headers: the " &
    "packages' nix arms are realized natively only on Linux and macOS"
const NoNixSkipReason =
  "[host N/A] t_stdlib_nix_library_packages_supply_headers: nix is not " &
    "on PATH; the packages are realized by Nix"

type LibraryProbe = object
  name: string           ## the stdlib selector, as a recipe's `uses:`
  header: string         ## the header a configure probe includes
  link: string           ## the `-l` flag that links the library
  pkgConfigModule: string
  source: string         ## a program that includes `header`, calls a symbol

const Probes = [
  LibraryProbe(name: "zlib", header: "zlib.h", link: "-lz",
    pkgConfigModule: "zlib", source: """
#include <stdio.h>
#include <zlib.h>
int main(void) { printf("%s\n", zlibVersion()); return 0; }
"""),
  LibraryProbe(name: "xz", header: "lzma.h", link: "-llzma",
    pkgConfigModule: "liblzma", source: """
#include <stdio.h>
#include <lzma.h>
int main(void) { printf("%s\n", lzma_version_string()); return 0; }
"""),
  LibraryProbe(name: "ncurses", header: "ncurses.h", link: "-lncurses",
    pkgConfigModule: "ncursesw", source: """
#include <stdio.h>
#include <ncurses.h>
int main(void) { printf("%s\n", curses_version()); return 0; }
"""),
  LibraryProbe(name: "readline", header: "readline/readline.h",
    link: "-lreadline", pkgConfigModule: "readline", source: """
#include <stdio.h>
#include <readline/readline.h>
int main(void) {
  char *(*entry)(const char *) = readline;
  printf("%s %d\n", rl_library_version, entry != NULL);
  return 0;
}
"""),
  LibraryProbe(name: "pcre2", header: "pcre2.h", link: "-lpcre2-8",
    pkgConfigModule: "libpcre2-8", source: """
#include <stdio.h>
#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
int main(void) {
  char version[64];
  if (pcre2_config_8(PCRE2_CONFIG_VERSION, version) < 0) return 1;
  printf("%s\n", version);
  return 0;
}
"""),
  LibraryProbe(name: "sqlite", header: "sqlite3.h", link: "-lsqlite3",
    pkgConfigModule: "sqlite3", source: """
#include <stdio.h>
#include <sqlite3.h>
int main(void) { printf("%s\n", sqlite3_libversion()); return 0; }
""")]

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / RepoMarker) and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

proc findNixDaemon(repoRoot: string): string =
  ## The helper the resolver's provisioning edge talks to (the candidates
  ## `t_nix_tool_resolution_is_a_provisioning_edge` uses).
  for candidate in [
    getEnv("REPROBUILD_NIX_DAEMON_BIN"),
    repoRoot / "build" / "bin" / "reprobuild-nix-daemon",
    repoRoot / "tools" / "reprobuild-nix-daemon" / "reprobuild-nix-daemon"
  ]:
    if candidate.len > 0 and fileExists(candidate):
      return candidate
  raise newException(IOError,
    "reprobuild-nix-daemon missing; set REPROBUILD_NIX_DAEMON_BIN")

proc nixArmOnly(packageId: string): InterfaceToolUse =
  ## The registered stdlib package as `uses: "<packageId>"` projects it,
  ## reduced to its nix arm: this file is about what that arm realizes.
  let (useDef, known) = profileToolUse(packageId)
  doAssert known, "no registered stdlib package " & packageId
  doAssert useDef.nixProvisioning.len >= 1,
    packageId & " has no nix arm"
  result = useDef
  result.nixProvisioning = @[useDef.nixProvisioning[0]]
  checkpoint(packageId & " nix arm: " & result.nixProvisioning[0].selector &
    " -> " & result.nixProvisioning[0].executablePath)

proc joinedSearchList(paths: seq[string]): string =
  paths.join($PathSep)

proc run(exe: string; args: openArray[string]; env: StringTableRef;
         dir: string): tuple[output: string; code: int] =
  let process = startProcess(exe, workingDir = dir, args = args, env = env,
    options = {poStdErrToStdOut})
  result.output = drainStream(process.outputStream)
  result.code = process.waitForExit()
  process.close()

var storeRoot = ""

proc openStore(): string =
  ## One tool store per test process, and a private helper: the helper's
  ## socket is keyed by user and helper identity, so no other test's helper
  ## (or its response cache) answers these requests.
  if storeRoot.len == 0:
    # A Nix tool's realisation is the graph helper image's `internal
    # nix-realise` process, run under the monitor the engine names; both sit
    # beside the graph-built engine, which this process therefore names as
    # the running one. Done here, per case, rather than at module level, so
    # it never reaches another test compiled into the same group binary.
    discard useGraphBuiltEngine()
    let root = createTempDir("repro-stdlib-headers-", "")
    releaseDirAtProcessExit(root)
    storeRoot = root / "store"
    putEnv("REPROBUILD_NIX_DAEMON_BIN", findNixDaemon(findRepoRoot()))
    putEnv("USER", "repro-stdlib-headers-" & $getCurrentProcessId())
    putEnv("REPRO_CACHE_DISABLE", "1")
  storeRoot

proc closeStore() =
  when not defined(windows):
    if storeRoot.len > 0:
      discard stopUnixSocketServer(nixDaemonSocketPath(nixDaemonHelperKey(
        getEnv("REPROBUILD_NIX_DAEMON_BIN"))))

proc headerDirs(profile: PathOnlyToolProfile; header: string): seq[string] =
  for dir in profile.cpathList:
    if fileExists(dir / header):
      result.add(dir)

proc probeLibrary(probe: LibraryProbe): PathOnlyToolProfile =
  ## Resolve `probe.name`'s nix arm and run the configure-style probe
  ## against the profile it returns. Returns the profile for extra checks.
  let store = openStore()
  let work = store.parentDir / ("probe-" & probe.name)
  createDir(work)
  let previousDir = getCurrentDir()
  setCurrentDir(work)
  defer: setCurrentDir(previousDir)

  let profile = resolveNixTool(nixArmOnly(probe.name), store)
  let gcc = resolveNixTool(nixArmOnly("gcc"), store)
  let pkgConfig = resolveNixTool(nixArmOnly("pkg-config"), store)
  checkpoint(probe.name & " realized: " & $profile.realizedStorePaths)
  checkpoint(probe.name & " CPATH: " & $profile.cpathList)
  checkpoint(probe.name & " LIBRARY_PATH: " & $profile.libraryPathList)
  checkpoint(probe.name & " PKG_CONFIG_PATH: " &
    $profile.pkgConfigSearchList)

  # The header itself, named, before a compiler gets to say it differently.
  let found = profile.headerDirs(probe.header)
  if found.len == 0:
    checkpoint("stdlib package `" & probe.name & "` resolved under " &
      "--tool-provisioning=nix supplies no " & probe.header & ": no " &
      "directory on the profile's CPATH carries it (the nix arm realized " &
      "outputs without headers)")
  check found.len > 0

  # What a consuming action receives, and nothing else: the compiler's and
  # pkg-config's own bin directories, a scratch HOME, and the package's
  # header, library and pkg-config search lists.
  var env = newStringTable(modeCaseSensitive)
  env["PATH"] = joinedSearchList(gcc.pathSearchList &
    pkgConfig.pathSearchList)
  env["HOME"] = work
  env["TMPDIR"] = work
  env["CPATH"] = joinedSearchList(profile.cpathList)
  env["LIBRARY_PATH"] = joinedSearchList(profile.libraryPathList)
  env["PKG_CONFIG_PATH"] = joinedSearchList(profile.pkgConfigSearchList)

  let source = work / "probe.c"
  let binary = work / "probe"
  writeFile(source, probe.source)
  let compiled = run(gcc.resolvedExecutablePath,
    ["-o", binary, source, probe.link], env, work)
  checkpoint("gcc probe.c " & probe.link & " -> " & $compiled.code & "\n" &
    compiled.output)
  if compiled.code != 0:
    checkpoint("stdlib package `" & probe.name & "`: a configure probe " &
      "that includes " & probe.header & " and links " & probe.link &
      " fails to compile and link under --tool-provisioning=nix")
  check compiled.code == 0
  if compiled.code == 0:
    var runEnv = newStringTable(modeCaseSensitive)
    runEnv["PATH"] = env["PATH"]
    when defined(macosx):
      runEnv["DYLD_LIBRARY_PATH"] = env["LIBRARY_PATH"]
    else:
      runEnv["LD_LIBRARY_PATH"] = env["LIBRARY_PATH"]
    let ran = run(binary, [], runEnv, work)
    checkpoint("probe -> " & $ran.code & ": " & ran.output)
    check ran.code == 0
    check ran.output.strip().len > 0

  let exists = run(pkgConfig.resolvedExecutablePath,
    ["--exists", "--print-errors", probe.pkgConfigModule], env, work)
  checkpoint("pkg-config --exists " & probe.pkgConfigModule & " -> " &
    $exists.code & "\n" & exists.output)
  if exists.code != 0:
    checkpoint("stdlib package `" & probe.name & "`: pkg-config module " &
      probe.pkgConfigModule & " is not on the profile's PKG_CONFIG_PATH " &
      "under --tool-provisioning=nix")
  check exists.code == 0
  profile

proc probeByName(name: string): LibraryProbe =
  for probe in Probes:
    if probe.name == name:
      return probe
  raise newException(KeyError, "no probe for " & name)

template libraryCase(selector: string; extra: untyped) =
  when not (defined(linux) or defined(macosx)):
    skip(PlatformSkipReason)
  else:
    if findExe("nix").len == 0:
      skip(NoNixSkipReason)
    else:
      defer: closeStore()
      let profile {.inject.} = probeLibrary(probeByName(selector))
      extra

suite "stdlib nix library packages supply their headers":
  test "zlib: a configure probe finds zlib.h, libz and zlib.pc":
    libraryCase("zlib"):
      # The arm is anchored on the header, so resolution itself refuses a
      # realization that lacks it.
      check profile.resolvedExecutablePath.endsWith("/include/zlib.h")
      check profile.headerDirs("zlib.h").len > 0

  test "xz: a configure probe finds lzma.h, liblzma and liblzma.pc, " &
      "and bin/xz still resolves":
    libraryCase("xz"):
      # `xz` is also a CLI many recipes run: the selected output, whose
      # `bin/` goes on PATH, must still be the one carrying `bin/xz`.
      checkpoint("xz executable: " & profile.resolvedExecutablePath)
      check profile.resolvedExecutablePath.endsWith("/bin/xz")
      check fileExists(profile.resolvedExecutablePath)
      check profile.pathSearchList.len == 1 and
        fileExists(profile.pathSearchList[0] / "xz")

  test "ncurses: a configure probe finds ncurses.h, libncurses and " &
      "ncursesw.pc":
    libraryCase("ncurses"):
      # The arm is anchored on the header, so resolution itself refuses a
      # realization that lacks it.
      check profile.resolvedExecutablePath.endsWith("/include/ncurses.h")
      check profile.headerDirs("ncurses.h").len > 0

  test "readline: a configure probe finds readline/readline.h, " &
      "libreadline and readline.pc":
    libraryCase("readline"):
      # The arm is anchored on the header, so resolution itself refuses a
      # realization that lacks it.
      check profile.resolvedExecutablePath.endsWith("/include/readline/readline.h")
      check profile.headerDirs("readline/readline.h").len > 0

  test "pcre2: a configure probe finds pcre2.h, libpcre2-8 and " &
      "libpcre2-8.pc":
    libraryCase("pcre2"):
      # The arm is anchored on the header, so resolution itself refuses a
      # realization that lacks it.
      check profile.resolvedExecutablePath.endsWith("/include/pcre2.h")
      check profile.headerDirs("pcre2.h").len > 0

  test "sqlite: a configure probe finds sqlite3.h, libsqlite3 and " &
      "sqlite3.pc":
    libraryCase("sqlite"):
      # The arm is anchored on the header, so resolution itself refuses a
      # realization that lacks it.
      check profile.resolvedExecutablePath.endsWith("/include/sqlite3.h")
      check profile.headerDirs("sqlite3.h").len > 0
