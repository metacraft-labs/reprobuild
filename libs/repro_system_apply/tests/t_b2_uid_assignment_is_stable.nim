## A user declared without a ``uid`` gets one UID, assigned once and
## kept: every later generation renders the same UID for that user,
## whatever other users are added or how they sort, and a UID once
## assigned is not given to another user after its owner is removed
## (docs/reproos-config-dsl.md, ``users:``).
##
## Control: a user with an explicit ``uid`` renders exactly that UID.

import std/[os, strutils, unittest]

import repro_system_apply

proc freshStateDir(label: string): string =
  let base = getTempDir() / "reproos-b2-uid-tests" / label
  removeDir(base)
  createDir(base)
  base

proc configBody(users: string): string =
  "system uidStability:\n" &
  "  kernel = reproosKernel\n\n" &
  "  packages = [\n    coreutils,\n    bash,\n  ]\n\n" &
  "  users:\n" & users

proc applyUsers(state, label, users: string; ts: int64): string =
  ## Apply a configuration with the given ``users:`` body and return
  ## the generation's rendered /etc/passwd.
  let dir = state / "cfg-" & label
  createDir(dir)
  let p = dir / "configuration.nim"
  writeFile(p, configBody(users))
  var opts: ApplyOptions
  opts.stateDir = state / "state"
  opts.bootDir = state / "boot"
  opts.runtimeDir = state / "run"
  opts.activationTimestamp = ts
  opts.skipRealize = false
  let rec = planApplyRecord(parseSystemConfigFile(p), opts)
  readFile(rec.generationDir / "etc" / "passwd")

proc uidOf(passwd, name: string): string =
  for line in passwd.splitLines:
    let f = line.split(':')
    if f.len >= 3 and f[0] == name:
      return f[2]
  ""

const Ada = "    user \"ada\":\n      shell = bash\n"
const Aaron = "    user \"aaron\":\n      shell = bash\n"
const Eve = "    user \"eve\":\n      shell = bash\n"
const Fixed = "    user \"fixed\":\n      shell = bash\n      uid = 1500\n"

suite "UID assignment is stable across generations":

  test "control: an explicit uid renders as given":
    let state = freshStateDir("control")
    let passwd = applyUsers(state, "g1", Fixed, 1_700_000_000)
    check uidOf(passwd, "fixed") == "1500"

  test "a user without uid gets a numeric UID":
    let state = freshStateDir("assigned")
    let passwd = applyUsers(state, "g1", Ada, 1_700_000_000)
    let uid = uidOf(passwd, "ada")
    checkpoint "ada's passwd UID field: '" & uid & "'"
    check uid.len > 0
    check uid.allCharsInSet(Digits)

  test "adding a user that sorts first does not move an assigned UID":
    let state = freshStateDir("reorder")
    let before = uidOf(applyUsers(state, "g1", Ada, 1_700_000_000), "ada")
    let after = uidOf(applyUsers(state, "g2", Aaron & Ada, 1_700_000_100), "ada")
    checkpoint "ada before: '" & before & "', after: '" & after & "'"
    check before.len > 0
    check before == after

  test "a removed user's UID is not given to a new user":
    let state = freshStateDir("reuse")
    let adaUid = uidOf(applyUsers(state, "g1", Ada, 1_700_000_000), "ada")
    let eveUid = uidOf(applyUsers(state, "g2", Eve, 1_700_000_100), "eve")
    checkpoint "ada had '" & adaUid & "', eve got '" & eveUid & "'"
    check adaUid.len > 0
    check eveUid.len > 0
    check eveUid != adaUid
