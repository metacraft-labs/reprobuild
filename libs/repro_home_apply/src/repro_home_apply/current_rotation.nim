## Apply pipeline step 10: rotate the `current` pointer to the new
## generation.
##
## Per-platform contracts from
## [Home-Profile-Generations-And-State.md] "State Directory" and
## [Launch-Plans-And-Platform-Launchers.md] "Materialization Into
## Home Profile Bin Dirs":
##
##   * Linux / macOS: `<state-dir>/current` is a symlink to
##     `<state-dir>/generations/<gen-id>`. Rotation renames a new
##     symlink over the old one, durably (`writeCurrentGenerationId`),
##     so `current` always names either the old generation or the new
##     one.
##   * Windows: there is no symlink. Instead the pipeline keeps a
##     stable bin dir at `<state-dir>/bin/` (referenced once by the
##     user's PATH) and mirrors the new generation's per-generation
##     `bin/` into it. The `current.txt` text file is updated last;
##     readers that race in between still observe the previous
##     generation's id because the mirror copy is committed before
##     `current.txt`.

import std/[os, strutils]
from repro_core/paths import extendedPath

import repro_home_generations

import ./errors

const
  StableBinDirName* = "bin"
    ## Windows: lives at `<state-dir>/bin/`. On POSIX this name is
    ## unused; the per-generation `bin/` is reached through the
    ## `current` symlink instead.

proc stableBinDir*(stateDir: string): string =
  stateDir / StableBinDirName

proc generationBinDir*(stateDir, generationId: string): string =
  generationDir(stateDir, generationId) / "bin"

proc profileBinComponents*(platform: string): seq[string] =
  ## The directory a user's `PATH` carries to reach the active
  ## generation's launchers, relative to the state directory, on
  ## `platform` (`linux`, `macos`, `windows`): `current/bin` through the
  ## `current` symlink on POSIX, the stable mirror `bin` on Windows
  ## (Home-Profile-Generations-And-State.md "State Directory"). It never
  ## names a generation, so it survives every apply and rollback.
  if platform == "windows": @[StableBinDirName]
  else: @[CurrentSymlinkName, "bin"]

proc profileBinDir*(stateDir: string): string =
  ## `profileBinComponents` of the platform this binary runs on, under
  ## `stateDir`.
  result = stateDir
  for component in profileBinComponents(HostStatePlatform):
    result = result / component

proc defaultProfileBinLocation*(platform: string): StateDirLocation =
  ## The profile bin directory of a host of `platform` that uses the
  ## OS-default state directory (`defaultStateDirLocation`): what
  ## `repro home export` publishes as `concerns.profileBin`, so the Nix side
  ## of a concern split can put the launchers of the concerns Reprobuild
  ## applies on `PATH` without restating the layout
  ## (Gradual-Nix-To-Reprobuild-Migration.md §Concern-scoped apply).
  result = defaultStateDirLocation(platform)
  for component in profileBinComponents(platform):
    result.components.add component

proc profileShareComponents*(platform: string): seq[string] =
  ## The directory that reaches the active generation's shell-completion
  ## tree (`completion_tree`), relative to the state directory, on
  ## `platform`: `current/share` through the `current` symlink on POSIX,
  ## the stable mirror `share` on Windows. Like `profileBinComponents`, it
  ## never names a generation.
  if platform == "windows": @["share"]
  else: @[CurrentSymlinkName, "share"]

proc profileShareDir*(stateDir: string): string =
  ## `profileShareComponents` of the platform this binary runs on, under
  ## `stateDir`: the directory every completion block names.
  result = stateDir
  for component in profileShareComponents(HostStatePlatform):
    result = result / component

proc defaultProfileShareLocation*(platform: string): StateDirLocation =
  ## The completion tree's stable directory on a host of `platform` that
  ## uses the OS-default state directory: what `repro home export`
  ## publishes as `concerns.profileShare`, so the Nix side of a concern
  ## split can make the shells read it without restating the layout.
  result = defaultStateDirLocation(platform)
  for component in profileShareComponents(platform):
    result.components.add component

proc clearDirEntries(dir: string) =
  if not dirExists(extendedPath(dir)):
    return
  for kind, entry in walkDir(extendedPath(dir), relative = false):
    case kind
    of pcFile, pcLinkToFile:
      try:
        removeFile(entry)
      except OSError:
        discard
    of pcDir:
      try:
        removeDir(entry)
      except OSError:
        discard
    of pcLinkToDir:
      when defined(windows):
        # NTFS junction: removeDir would recurse into the target;
        # use `rmdir` which removes the reparse point only.
        try:
          removeDir(entry)
        except OSError:
          discard
      else:
        try:
          removeFile(entry)
        except OSError:
          discard

proc mirrorBinDir(srcBinDir, dstBinDir: string) =
  ## Copy every entry from `srcBinDir` into `dstBinDir`. The src dir
  ## was already populated by `materializeLaunchers`; we copy because
  ## the stable dir lives outside any one generation and survives
  ## rollback.
  createDir(extendedPath(dstBinDir))
  # TODO(win-longpath): walk results escape; needs review
  for kind, entry in walkDir(srcBinDir, relative = false):
    let leaf = extractFilename(entry)
    if leaf.startsWith(".") and leaf.endsWith(".tmp"):
      # A launcher write's temporary file (`repro_core/durable_replace`),
      # left by an apply killed mid-write; never a launcher.
      continue
    let dst = dstBinDir / leaf
    case kind
    of pcFile, pcLinkToFile:
      try:
        copyFile(extendedPath(entry), extendedPath(dst))
      except OSError as err:
        raiseCurrentRotationFailed(dst,
          "could not mirror launcher file into stable bin dir: " & err.msg)
    of pcDir, pcLinkToDir:
      # Phase A has no nested per-command dirs; if a future plan does,
      # extend this with a recursive copy. For now, skip with a
      # diagnostic so corruption is visible rather than silent.
      raiseCurrentRotationFailed(dst,
        "unexpected nested directory in per-generation bin/: " & entry)

proc rotateCurrent*(stateDir, generationId: string) =
  ## Switch the `current` pointer to the new generation.
  ##
  ## After this returns, the user's shell PATH (which has either
  ## `<state-dir>/current/bin` on POSIX or `<state-dir>/bin` on
  ## Windows on it) reaches the new generation's launchers.
  ##
  ## The function NEVER raises after `current` has been advanced —
  ## any post-rotation error is the responsibility of step 11
  ## (manifest commit), and step 11's only failure mode is an I/O
  ## error during CAS seal, which the pipeline classifies as a
  ## "committed-but-unsealed" condition that is recoverable on the
  ## next apply.
  let genDir = generationDir(stateDir, generationId)
  if not dirExists(extendedPath(genDir)):
    raiseCurrentRotationFailed(genDir,
      "expected generation directory does not exist on disk")
  when defined(windows):
    let stable = stableBinDir(stateDir)
    let srcBin = generationBinDir(stateDir, generationId)
    if dirExists(extendedPath(srcBin)):
      # Wipe the stable bin dir, then mirror the new generation's
      # bin entries in. Wiping is safe because every entry in the
      # stable dir was put there by a previous apply and is fully
      # described by the previous generation's activation manifest;
      # the next apply re-populates with the current generation's
      # entries.
      clearDirEntries(stable)
      createDir(extendedPath(stable))
      mirrorBinDir(srcBin, stable)
    writeCurrentGenerationId(stateDir, generationId)
  else:
    writeCurrentGenerationId(stateDir, generationId)

proc resyncStableBin*(stateDir: string) =
  ## Windows: rebuild the stable `<state-dir>\bin\` from the generation
  ## `current` names. `rotateCurrent` empties the stable directory and
  ## copies the new generation's launchers into it before it rewrites
  ## `current.txt`; a crash in between leaves launchers of two
  ## generations, or none, while `current.txt` still names the previous
  ## one. The stable directory is derived state -- `current` is the
  ## authority -- so partial-apply recovery restores it from there. With
  ## no current generation it is emptied. A no-op on POSIX, where the
  ## PATH entry follows the `current` symlink. Raises when a launcher
  ## cannot be replaced (Windows refuses to overwrite a running `.exe`);
  ## recovery treats that as a warning, not a failure.
  when defined(windows):
    let stable = stableBinDir(stateDir)
    let active = readCurrentGenerationId(stateDir)
    clearDirEntries(stable)
    if active.len > 0:
      let srcBin = generationBinDir(stateDir, active)
      if dirExists(extendedPath(srcBin)):
        mirrorBinDir(srcBin, stable)
  else:
    discard stateDir

proc demoteCurrent*(stateDir: string) =
  ## Reset `current` to "no active generation". Used by the partial-
  ## apply recovery path when the only generation present is the one
  ## we just aborted.
  let p = currentPath(stateDir)
  if fileExists(extendedPath(p)) or symlinkExists(extendedPath(p)):
    try: removeFile(extendedPath(p)) except OSError: discard
  when defined(windows):
    clearDirEntries(stableBinDir(stateDir))
