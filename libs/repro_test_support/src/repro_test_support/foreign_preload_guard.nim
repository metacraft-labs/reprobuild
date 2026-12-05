## A test binary refuses to start under a foreign dynamic-loader preload.
##
## The monitor shim (`librepro_monitor_shim`) is preloaded into every
## monitored child, and what it captures grades the edge's evidence. A library
## that ANOTHER tool preloaded into the test process -- an agent harness
## tracing commands, a profiler, a TLS interceptor -- is inherited by every
## child the test starts, so every monitored edge then runs with a second
## interposer beside the shim. Its activity is attributed to nobody: the
## engine grades the edge a monitor loss or finds entropy drawn by an
## unattributed process, and correctly publishes nothing. Every test that
## asserts a cache hit, a record or a publication then fails, and the failure
## names `unblessed-entropy` or a cache miss -- never the preload.
##
## `scripts/run_tests.sh` already guards a suite run (`foreign_preload_guard`
## in `scripts/lib/foreign_preload.sh`: strip the foreign entries, re-execute
## once without them, refuse when the interposer re-inserts itself). A test
## binary compiled with `nim c` and run by hand -- the way a reviewer checks
## one test -- took no such path. Measured 2026-11-26 from an agent-harbor
## 0.6.17 session (`libah_command_trace_shim.so`, which re-inserts itself even
## after `env -u LD_PRELOAD`): two completion-file and installed-prefix tests
## failed as `unblessed-entropy`, were filed as product defects, and passed
## the moment they were started from a `systemd-run --user` service. This
## module applies the same rule to the binary itself.
##
## THE RULE IS APPLIED WHEN THIS MODULE IS IMPORTED. `repro_test_support`
## exports it and `binary_cache_route` imports it, so every test that imports
## either one is covered without a line of its own. At initialisation, before
## the test module's body and so before its first case, the binary looks for:
##
## * entries of the platform's preload variable (`LD_PRELOAD`;
##   `DYLD_INSERT_LIBRARIES` on macOS) that are not reprobuild's monitor
##   shim; and, on Linux,
## * libraries the loader preloaded although the variable no longer names
##   them (a shim that removes itself from the environment, or
##   `/etc/ld.so.preload`), read from the loader's own list of loaded objects
##   (`mappedPreloads`).
##
## When it finds one it prints the variable, each library and the remedy, and
## exits 1. It is a FAILURE, never a skip: a skipped case reads as a pass, and
## a red case that does not name its cause reads as a product defect, which is
## exactly the misreading this exists to prevent. The guard changes nothing in
## the engine or the monitor; by the owner's decision of 2026-11-07, a foreign
## preload is handled by the test harness ("harness guard only"), and the
## engine's grading of such an edge as a monitor loss is correct.
##
## LISTING MODE. `self_reexec` warns against module-initialisation work
## because, in `--list` / `--catalog` mode, the protocol-carrying unittest has
## pointed descriptor 1 at standard error and a re-executed copy would lose
## the catalog. This module does not re-execute anything: it only writes to
## standard error and exits 1. A listing taken under a foreign preload
## therefore fails, naming the cause, rather than describing cases that could
## not have run correctly under it.
##
## A TEST THAT PRELOADS A LIBRARY OF ITS OWN into a child test binary (to
## recreate an interposer, say) names that library in `TestChosenPreloadVar`
## as well, with `chooseTestPreload`. Only the exact paths listed there are
## accepted; anything else beside them still refuses.
##
## MOCK POLICY: not a test. Nothing here is stubbed.

{.used.}
  # A test imports this module for what its initialisation does.

import std/[os, strutils]

const
  OwnMonitorShimPrefix* = "librepro_monitor_shim"
    ## The basename prefix of reprobuild's own monitor shim, under any of its
    ## build names. The same rule as `foreign_preload_is_own_shim` in
    ## `scripts/lib/foreign_preload.sh`; the falsifier
    ## (`tests/integration/t_run_tests_strips_foreign_preload.nim`) runs both
    ## over one table of names and requires that they agree.
  TestChosenPreloadVar* = "REPRO_TEST_CHOSEN_PRELOAD"
    ## Colon-separated exact paths that the test which started this binary
    ## preloaded into it deliberately. Set with `chooseTestPreload`.

proc preloadVariable*(): string =
  ## The dynamic loader's preload variable on this platform, or "" where the
  ## platform has none (Windows).
  when defined(windows): ""
  elif defined(macosx): "DYLD_INSERT_LIBRARIES"
  else: "LD_PRELOAD"

proc isOwnMonitorShim*(entry: string): bool =
  ## True when `entry` names reprobuild's monitor shim. A basename match is a
  ## classifier for what to keep, not a trust decision: the engine's evidence
  ## grading judges every preload by what it does.
  entry.extractFilename.startsWith(OwnMonitorShimPrefix)

proc splitPreloadList(value: string): seq[string] =
  ## Entries of a preload list. The glibc loader accepts colons and spaces as
  ## separators (ld.so(8), "LD_PRELOAD"); the bash lib splits the same way.
  for entry in value.split({':', ' '}):
    if entry.len > 0: result.add(entry)

proc foreignPreloads*(value: string; chosen = ""): seq[string] =
  ## The entries of the preload list `value` that are neither reprobuild's
  ## monitor shim nor one of the exact paths in the colon-separated `chosen`.
  let accepted = chosen.split(':')
  for entry in splitPreloadList(value):
    if not isOwnMonitorShim(entry) and entry notin accepted:
      result.add(entry)

when defined(linux):
  type
    DlPhdrInfo {.importc: "struct dl_phdr_info", header: "<link.h>".} = object
      dlpi_name: cstring

  proc dl_iterate_phdr(cb: proc (info: ptr DlPhdrInfo; size: csize_t;
      data: pointer): cint {.cdecl.}; data: pointer): cint {.
      importc, header: "<link.h>".}

  proc collectLoadedObject(info: ptr DlPhdrInfo; size: csize_t;
      data: pointer): cint {.cdecl.} =
    cast[ptr seq[string]](data)[].add(
      if info.dlpi_name.isNil: "" else: $info.dlpi_name)
    0

  proc loadedObjects(): seq[string] =
    ## The loader's list of loaded objects, in load order.
    discard dl_iterate_phdr(collectLoadedObject, addr result)

  proc neededLibraries(exe: string): seq[string] =
    ## The `DT_NEEDED` names of the ELF64 little-endian program `exe`, read
    ## from the file on disk (not from the in-memory dynamic section, whose
    ## pointers some glibc versions and architectures relocate in place and
    ## others do not). Any malformed or unsupported file yields @[]. Layout
    ## per the System V gABI, "ELF Header", "Program Header" and "Dynamic
    ## Section": https://www.sco.com/developers/gabi/latest/contents.html
    var f: File
    if not open(f, exe): return
    defer: close(f)
    proc readAt[T](f: File; pos: int64): T =
      f.setFilePos(pos)
      if f.readBuffer(addr result, sizeof(T)) != sizeof(T):
        raise newException(IOError, "short read")
    try:
      var ident: array[6, uint8]
      ident = readAt[array[6, uint8]](f, 0)
      if ident[0] != 0x7f or ident[1] != uint8('E') or ident[2] != uint8('L') or
          ident[3] != uint8('F') or ident[4] != 2 or ident[5] != 1:
        return  # not ELF64 little-endian
      let phoff = readAt[uint64](f, 32)
      let phentsize = readAt[uint16](f, 54)
      let phnum = readAt[uint16](f, 56)
      var loads: seq[tuple[vaddr, offset, filesz: uint64]]
      var dynOffset, dynSize: uint64
      var haveDyn = false
      for i in 0'u64 ..< phnum.uint64:
        let ph = int64(phoff + i * phentsize.uint64)
        let ptype = readAt[uint32](f, ph)
        let offset = readAt[uint64](f, ph + 8)
        let vaddr = readAt[uint64](f, ph + 16)
        let filesz = readAt[uint64](f, ph + 32)
        if ptype == 1: loads.add((vaddr, offset, filesz))      # PT_LOAD
        elif ptype == 2:                                       # PT_DYNAMIC
          (dynOffset, dynSize, haveDyn) = (offset, filesz, true)
      if not haveDyn: return
      var strtab = 0'u64
      var haveStrtab = false
      var needed: seq[uint64]
      var pos = dynOffset
      while pos + 16 <= dynOffset + dynSize:
        let tag = readAt[int64](f, int64(pos))
        let val = readAt[uint64](f, int64(pos + 8))
        pos += 16
        case tag
        of 0: break                                            # DT_NULL
        of 1: needed.add(val)                                  # DT_NEEDED
        of 5: (strtab, haveStrtab) = (val, true)               # DT_STRTAB
        else: discard
      if not haveStrtab: return
      var strtabOffset = -1'i64
      for load in loads:
        if strtab >= load.vaddr and strtab < load.vaddr + load.filesz:
          strtabOffset = int64(strtab - load.vaddr + load.offset)
      if strtabOffset < 0: return
      for nameAt in needed:
        f.setFilePos(strtabOffset + int64(nameAt))
        var name = ""
        while true:
          var c: char
          if f.readBuffer(addr c, 1) != 1 or c == '\0': break
          name.add(c)
          if name.len > 4096: return @[]
        if name.len > 0: result.add(name)
    except IOError, OSError, RangeDefect, OverflowDefect:
      return @[]

  proc mappedPreloads*(): seq[string] =
    ## Libraries the loader preloaded into this process, whether or not the
    ## preload variable still names them. glibc's loaded-object list starts
    ## with the program itself and the vDSO, then holds every preloaded
    ## object (`LD_PRELOAD`, then `/etc/ld.so.preload`), and only then the
    ## program's `DT_NEEDED` libraries; `dlopen`ed objects come last
    ## (measured on this tree's glibc 2.42: `[], linux-vdso.so.1,
    ## libah_command_trace_shim.so, libdl.so.2, ...`). So every object before
    ## the first one named in the program's `DT_NEEDED` is a preload. When
    ## the program's needed list cannot be read, or none of it is found, the
    ## answer is @[]: no verdict rather than a false refusal.
    # Compared by basename on both sides: a `DT_NEEDED` entry is a path, not
    # a soname, when the program was linked against a library that has no
    # `DT_SONAME` by path, and the loader's name for it is then that path.
    var needed: seq[string]
    for entry in neededLibraries("/proc/self/exe"):
      needed.add(entry.extractFilename)
    if needed.len == 0: return
    let objects = loadedObjects()
    var candidates: seq[string]
    for i, name in objects:
      if i == 0: continue  # the program itself
      if name.len == 0 or name.startsWith("linux-vdso") or
          name.startsWith("linux-gate"):
        continue
      if name.extractFilename in needed:
        return candidates
      candidates.add(name)
    @[]  # no needed library found: the order assumption does not hold here

proc chooseTestPreload*[T](env: var T; library: string) =
  ## For a test that starts a child test binary with `library` preloaded on
  ## purpose: set the preload variable in `env` (a string table or table
  ## keyed by variable name) and record the exact path in
  ## `TestChosenPreloadVar`, so the child's guard accepts that one library.
  let v = preloadVariable()
  if v.len == 0: return
  env[v] = library
  env[TestChosenPreloadVar] = library

proc refusalMessage*(variable: string; libraries: openArray[string]): string =
  ## The refusal the guard prints: the variable, every foreign library, why
  ## that fails the test, and how to start it instead.
  result = getAppFilename().extractFilename &
    ": REFUSED: a foreign library is preloaded into this test binary (" &
    variable & " or the loader's preload list):\n"
  for lib in libraries:
    result.add("  " & lib & "\n")
  result.add(
    "  A library preloaded beside reprobuild's monitor shim is inherited by\n" &
    "  every monitored child, so every monitored edge is a monitor loss (or\n" &
    "  draws entropy from an unattributed process): nothing is cached or\n" &
    "  published, and every cache or publication assertion fails without\n" &
    "  naming this library. Start the test from a shell the library is not\n" &
    "  loaded into, for example as a user service:\n" &
    "      systemd-run --user --pipe --wait -- " & getAppFilename() & "\n" &
    "  (a service, not --scope: a scope inherits this shell's preload), or\n" &
    "  through scripts/run_tests.sh, which strips it and refuses when it\n" &
    "  comes back.\n")

proc foreignPreloadsOfThisProcess*(): seq[string] =
  ## Every foreign preload of this process: the preload variable's foreign
  ## entries and, on Linux, the loader's preloaded objects, minus reprobuild's
  ## shim and the test-chosen paths. Deduplicated, in discovery order.
  let v = preloadVariable()
  if v.len == 0: return
  let chosen = getEnv(TestChosenPreloadVar)
  for entry in foreignPreloads(getEnv(v), chosen):
    if entry notin result: result.add(entry)
  when defined(linux):
    let accepted = chosen.split(':')
    for entry in mappedPreloads():
      if isOwnMonitorShim(entry) or entry in accepted: continue
      # The variable may name the library by a relative or symlinked path
      # the loader resolved; report each library once.
      var known = false
      for seen in result:
        if seen == entry or seen.extractFilename == entry.extractFilename:
          known = true
      if not known: result.add(entry)

proc applyForeignPreloadGuard() =
  let foreign = foreignPreloadsOfThisProcess()
  if foreign.len == 0: return
  try:
    stderr.write(refusalMessage(preloadVariable(), foreign))
    stderr.flushFile()
  except IOError:
    discard
  quit(1)

applyForeignPreloadGuard()
