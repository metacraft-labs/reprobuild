## Before-images and rescue for the M70 dotfiles-replacement gate.
##
## The gate holds rollback to the state it found the host in, in three
## steps:
##
## * Pre-flight: before the first apply, capture a
##   before-image of every object a step writes -- for a registry value,
##   whether it exists and, if it does, its type and data; for a file,
##   whether it exists and its bytes -- and keep it outside `~/dotfiles/`
##   and the state directory, so a rollback defect cannot alter it.
## * Step 7: every object of that write set matches its
##   before-image after `repro home rollback`.
## * Forced rollback: before a rollback blocked by drift is
##   forced with `--accept-overwrite`, save the current contents of every
##   drifted object (a file's bytes to a `.repro-rescued` sibling, a
##   registry value's type and data to the recovery log) and record their
##   paths in the recovery log.
##
## The before-images live in the test process's memory and in the
## recovery log the caller keeps outside the state directory; nothing here
## reads them back from anything Reprobuild writes.
##
## Registry reads and writes go through the driver's own primitives, so
## they reach the `REPRO_REGISTRY_ROOT` fake hive when the caller set it
## and the real `HKCU` otherwise -- whichever the `repro` under test is
## writing.

import std/[os, strutils]

import repro_home_resources

type
  RegistryBeforeImage* = object
    subkey*: string     ## HKCU-relative, as `readRegistryValue` takes it.
    name*: string
    present*: bool
    regType*: uint32
    bytes*: seq[byte]

  FileBeforeImage* = object
    path*: string
    present*: bool
    bytes*: string

  BeforeImages* = object
    ## The write set of a run: every object a step writes, as it was
    ## before the first apply.
    registry*: seq[RegistryBeforeImage]
    files*: seq[FileBeforeImage]

proc hexOf(bytes: openArray[byte]): string =
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii())

proc describe(present: bool; regType: uint32; bytes: openArray[byte]): string =
  if present: "type " & $regType & " data 0x" & hexOf(bytes)
  else: "absent"

proc captureRegistry*(subkey, name: string): RegistryBeforeImage =
  ## The value `HKCU\<subkey>\<name>` as it is now.
  let r = readRegistryValue(subkey, name)
  RegistryBeforeImage(subkey: subkey, name: name, present: r.present,
    regType: r.regType, bytes: r.bytes)

proc captureFile*(path: string): FileBeforeImage =
  ## The file at `path` as it is now.
  if fileExists(path):
    FileBeforeImage(path: path, present: true, bytes: readFile(path))
  else:
    FileBeforeImage(path: path, present: false)

proc describeImage*(img: RegistryBeforeImage): string =
  "HKCU\\" & img.subkey & "\\" & img.name & ": " &
    describe(img.present, img.regType, img.bytes)

proc describeImage*(img: FileBeforeImage): string =
  img.path & ": " &
    (if img.present: $img.bytes.len & " bytes" else: "absent")

proc mismatches*(images: BeforeImages): seq[string] =
  ## Every object of the write set that differs from its before-image,
  ## one line each, naming what was expected and what is there. Empty
  ## when the environment is back where the run found it. A value that
  ## existed must have its recorded type AND data again; one that did not
  ## must be absent.
  for img in images.registry:
    let now = readRegistryValue(img.subkey, img.name)
    let same =
      now.present == img.present and
      (not img.present or
        (now.regType == img.regType and now.bytes == img.bytes))
    if not same:
      result.add("HKCU\\" & img.subkey & "\\" & img.name & ": expected " &
        describe(img.present, img.regType, img.bytes) & ", found " &
        describe(now.present, now.regType, now.bytes))
  for img in images.files:
    let present = fileExists(img.path)
    let same =
      present == img.present and
      (not present or readFile(img.path) == img.bytes)
    if not same:
      result.add(img.path & ": expected " &
        (if img.present: $img.bytes.len & " bytes as captured" else: "absent") &
        ", found " &
        (if present: $getFileSize(img.path) & " bytes that differ"
         else: "absent"))

proc beforeImageLog*(images: BeforeImages): seq[string] =
  ## Recovery-log lines recording the before-images themselves.
  result.add("before-images (pre-flight, before the first apply):")
  for img in images.registry:
    result.add("  " & describeImage(img))
  for img in images.files:
    result.add("  " & describeImage(img))

proc unusedRescuePath(base: string): string =
  ## `base`, or `base.<n>` for the first `n` not taken: a rescue never
  ## overwrites an earlier one (the drift step rescues the same file).
  result = base
  var n = 1
  while fileExists(result) or dirExists(result):
    result = base & "." & $n
    inc n

proc rescueDriftedFile*(path, logDir: string;
                        recoveryLog: var seq[string]): string =
  ## Save the current bytes of a drifted file before a forced rollback
  ## overwrites them: to a `.repro-rescued` sibling, and a copy under
  ## `logDir`. Both paths go into the recovery log. Returns the sibling's
  ## path.
  result = unusedRescuePath(path & ".repro-rescued")
  copyFile(path, result)
  let logCopy = unusedRescuePath(
    logDir / (extractFilename(path) & ".repro-rescued"))
  copyFile(path, logCopy)
  recoveryLog.add("rescued file " & path & " (" & $getFileSize(path) &
    " bytes) -> " & result & " and " & logCopy)

proc rescueDriftedRegistryValue*(subkey, name: string;
                                 recoveryLog: var seq[string]) =
  ## Record the current type and data of a drifted registry value in the
  ## recovery log before a forced rollback overwrites it.
  let r = readRegistryValue(subkey, name)
  recoveryLog.add("rescued registry value HKCU\\" & subkey & "\\" & name &
    ": " & describe(r.present, r.regType, r.bytes))
