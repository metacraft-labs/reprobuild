## Telling the cargo shim from a real cargo, and finding the cargo behind it.
##
## The shim (`shim.nim`, docs/cargo-gc.md "The cargo shim") is a recording
## wrapper installed as a file named `cargo` in a directory that comes first
## on `PATH`. Two programs have to look past it to the cargo it wraps:
##
## - the shim itself, which runs that cargo (`findRealCargo`, keyed by its own
##   image);
## - a tool that resolves "the toolchain's cargo" from `PATH`, such as the
##   Rust convention of the standard provider. The shim is not a toolchain
##   component: a caller that takes it for cargo builds a closed `PATH` from
##   its directory, where the shim then finds no cargo to run
##   (`cargoBehindShim`).
##
## This module depends on nothing else in the library, so such a tool can
## import it without the recorder.

import std/[os, strutils]
when defined(posix):
  import std/posix

const
  ShimBinaryName* = "repro-cargo-shim"
    ## The name the shim is built and installed under (`bin/repro-cargo-shim`);
    ## the `cargo` that goes first on `PATH` is a link to it.
  RealVar* = "REPRO_CARGO_REAL"
    ## The real cargo, when it is not simply the next one on `PATH`.

proc isCargoShim*(cargo: string): bool =
  ## Whether `cargo` (a path found on `PATH`) is the shim: the file it
  ## resolves to through every symbolic link is named `repro-cargo-shim`.
  ## Packaging installs the `cargo` on `PATH` as a link to that file
  ## (docs/cargo-gc.md); a copy of the shim under another name is not
  ## recognised, exactly as the shim itself does not recognise one
  ## (`findRealCargo`).
  if cargo.len == 0: return false
  let resolved = try: expandFilename(cargo) except OSError: cargo
  extractFilename(resolved) == ShimBinaryName.addFileExt(ExeExt)

proc findCargoBehind*(pathVar, explicit, shim: string;
                      tried: openArray[string] = []): string =
  ## The real cargo behind the shim whose image is the file `shim`:
  ## `explicit` (`REPRO_CARGO_REAL`) when it names an executable file, else
  ## the first `cargo` on `pathVar` AFTER the shim's own entry: not the same
  ## file as `shim` (by identity, so a symlink or hard link to the shim is
  ## skipped), not in the directory the shim was found in, and not one of
  ## `tried`. A `cargo` that sits BEFORE the shim on the path is another
  ## wrapper that put itself in front (a repository's dev-bin/cargo); handing
  ## it the call would send it back to the shim, because such a wrapper takes
  ## the first `cargo` that is not itself, which is the shim. So the search
  ## starts after the shim's entry. When the shim is not on `pathVar` at all
  ## (it was run by an absolute path), the whole path is searched. Not
  ## resolved through symlinks, so a rustup proxy still sees the name it
  ## dispatches on. "" when there is none.
  ##
  ## LOOPS. Starting after the shim's entry does not cover every
  ## arrangement: a wrapper AFTER the shim on the path, a wrapper that
  ## re-runs `cargo` through a `PATH` it rewrote (putting the shim back in
  ## front), or the shim run by an absolute path. In each, the candidate the
  ## shim picks calls `cargo`, reaches the shim again, and without more
  ## information the shim would pick the same candidate for ever. `tried` is
  ## that information: the candidates this chain already handed the call to
  ## (`shim.chainState`), compared by identity (device and inode, so another
  ## spelling of the same file is still recognised) and by spelling when a
  ## recorded path no longer exists. A candidate that has been handed the call
  ## and brought it back to the shim is not the real cargo, so the search
  ## passes over it to the next `cargo`.
  when defined(posix):
    proc executableFile(path: string): bool =
      var st: Stat
      stat(path.cstring, st) == 0 and S_ISREG(st.st_mode) and
        access(path.cstring, X_OK) == 0
    if explicit.len > 0 and executableFile(explicit): return explicit
    var self: Stat
    let haveSelf = shim.len > 0 and stat(shim.cstring, self) == 0
    proc isSelf(candidate: string): bool =
      var st: Stat
      haveSelf and stat(candidate.cstring, st) == 0 and
        st.st_dev == self.st_dev and st.st_ino == self.st_ino
    let triedPaths = @tried
    var triedIds: seq[(Dev, Ino)]
    for path in triedPaths:
      var st: Stat
      if stat(path.cstring, st) == 0: triedIds.add (st.st_dev, st.st_ino)
    proc wasTried(candidate: string): bool =
      if candidate in triedPaths: return true
      var st: Stat
      stat(candidate.cstring, st) == 0 and (st.st_dev, st.st_ino) in triedIds
    let dirs = pathVar.split(':')
    # The first entry that is the shim; every entry up to it is skipped.
    var start = 0
    for i, dir in dirs:
      let candidate = (if dir.len == 0: "." else: dir) / "cargo"
      if executableFile(candidate) and isSelf(candidate):
        start = i + 1
        break
    var shimDirs: seq[string]
    for i in start ..< dirs.len:
      let dir = dirs[i]
      let candidate = (if dir.len == 0: "." else: dir) / "cargo"
      if not executableFile(candidate): continue
      if isSelf(candidate):
        shimDirs.add (try: expandFilename(parentDir(candidate)) except OSError: dir)
        continue
      let real = try: expandFilename(parentDir(candidate)) except OSError: ""
      if real.len > 0 and real in shimDirs: continue
      if wasTried(candidate): continue
      return candidate
  ""

proc findRealCargo*(pathVar, explicit: string;
                    tried: openArray[string] = []): string =
  ## `findCargoBehind` for the running shim: the shim is this program's own
  ## image.
  findCargoBehind(pathVar, explicit, getAppFilename(), tried)

proc cargoBehindShim*(shim, pathVar, explicit: string): string =
  ## The cargo a tool resolving "the toolchain's cargo" should take when the
  ## `cargo` it found on `pathVar` is the shim (`isCargoShim`): the cargo the
  ## shim itself would end up running, so the tool and a direct `cargo` call
  ## reach the same program. "" when there is none.
  ##
  ## That is not always the first candidate `findCargoBehind` names. Another
  ## shim can sit behind this one: a dev shell prepends the shim of the
  ## `repro` it found, and a second `repro` (a checkout's own build, a
  ## package) prepends its own in front. At run time the first shim hands
  ## the call to the second, which finds the real cargo. A tool that took the
  ## second shim would be back where it started, so every candidate that is
  ## itself a shim is passed over (added to the candidates already tried) and
  ## the search goes on. `REPRO_CARGO_REAL` naming a shim is passed over the
  ## same way. Each round adds a candidate that was not tried before, so the
  ## loop ends.
  var tried: seq[string]
  var explicit = explicit
  while true:
    let candidate = findCargoBehind(pathVar, explicit, shim, tried)
    if candidate.len == 0 or not isCargoShim(candidate):
      return candidate
    if candidate == explicit: explicit = ""
    else: tried.add candidate
