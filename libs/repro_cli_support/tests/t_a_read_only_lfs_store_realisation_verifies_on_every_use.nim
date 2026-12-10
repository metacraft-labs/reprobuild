## A store realisation of a repository with Git LFS files verifies on every
## use, though its `.git` is read-only, whether the LFS files are smudged
## (the objects) or pointers.
##
## Measured 2026-12-10 with repro 0.2.38: `verifyStoreRealisationContent`
## ran `git status` in the read-only realisation, git re-ran the LFS clean
## filter on every stat-dirty path, the filter failed writing
## `.git/lfs/tmp` (EACCES), and every reuse was refused.
##
## The LFS filter here is a stand-in with the same shape as git-lfs (a
## `clean` that stages through `.git/lfs/tmp` and prints a spec/v1 pointer, a
## `smudge` that prints the object), defined in a private global git config,
## so the test needs no git-lfs and reproduces the read-only failure.
##
## Cases:
##   1. smudged and read-only: verifies;
##   2. pointer files and read-only: verifies;
##   3. smudged, one LFS file's content changed before sealing: refused,
##      naming that path (the pointer comparison is not a pass-through);
##   4. a changed ordinary file: refused, naming it.
##
## Falsifiability: with the previous verification (LFS filters left on),
## cases 1 and 2 fail with "`git status` failed".

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_lock
import repro_cli_support

const PinnedName = "lfs-producer"

proc sh(cmd, cwd: string) =
  let (output, code) = execCmdEx(cmd, workingDir = cwd)
  checkpoint(cmd & " -> " & $code & "\n" & output)
  doAssert code == 0, cmd & " failed: " & output

suite "a read-only LFS store realisation verifies on every use":
  var scratch = ""
  var store = ""
  var saved: seq[(string, string)]

  setup:
    saved = @[]
    for name in ["GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM"]:
      if existsEnv(name): saved.add((name, getEnv(name)))
    scratch = createTempDir("repro-lfs-realisation-", "")
    store = scratch / "lfs-store"
    createDir(store)
    let clean = scratch / "lfs-clean"
    writeFile(clean, """#!/bin/sh
set -e
d="$(git rev-parse --git-dir)/lfs"
mkdir -p "$d/tmp"
t=$(mktemp "$d/tmp/obj.XXXXXX")
cat > "$t"
oid=$(sha256sum "$t" | cut -d' ' -f1)
size=$(wc -c < "$t" | tr -d ' ')
cp "$t" "$LFS_FAKE_STORE/$oid"
rm -f "$t"
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize %s\n' "$oid" "$size"
""")
    let smudge = scratch / "lfs-smudge"
    writeFile(smudge, """#!/bin/sh
set -e
oid=$(sed -n 's/^oid sha256://p')
cat "$LFS_FAKE_STORE/$oid"
""")
    for script in [clean, smudge]:
      setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
    let config = scratch / "gitconfig"
    writeFile(config, "[user]\n\tname = t\n\temail = t@t\n" &
      "[commit]\n\tgpgsign = false\n" &
      "[filter \"lfs\"]\n\tclean = " & clean & "\n\tsmudge = " & smudge &
      "\n\trequired = true\n")
    putEnv("GIT_CONFIG_GLOBAL", config)
    putEnv("GIT_CONFIG_NOSYSTEM", "1")
    putEnv("LFS_FAKE_STORE", store)
    let src = scratch / "src"
    createDir(src)
    sh("git init -q", src)
    writeFile(src / ".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
    writeFile(src / "blob.bin", repeat("lfs object payload\n", 4096))
    writeFile(src / "README", "plain file\n")
    sh("git add .gitattributes blob.bin README && git commit -qm one", src)

  teardown:
    if scratch.len > 0 and dirExists(scratch):
      discard execCmdEx("chmod -R u+w " & quoteShell(scratch))
      removeDir(scratch)
    for name in ["GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "LFS_FAKE_STORE"]:
      delEnv(name)
    for (name, value) in saved: putEnv(name, value)

  proc realise(name: string; pointers = false;
               change: proc (root: string) = nil): (LockedDep, string) =
    ## Clone the source as a realisation, use it once while writable (as the
    ## first build does), optionally change it, then seal it read-only.
    let root = scratch / name
    let smudgeOverride = if pointers: "-c filter.lfs.smudge=cat " else: ""
    sh("git " & smudgeOverride & "clone -q " &
      quoteShell("file://" & scratch / "src") & " " & quoteShell(root), scratch)
    sh("git status --porcelain >/dev/null", root)
    if change != nil: change(root)
    sh("chmod -R a-w " & quoteShell(root), scratch)
    let head = execCmdEx("git rev-parse HEAD", workingDir = root).output.strip()
    (LockedDep(name: PinnedName,
      coordinates: Coordinates(kind: ckVcs,
        url: "file://" & scratch / "src", revision: head),
      integrity: "git-sha1:" & head), root)

  proc refusalOf(dep: LockedDep; root: string): string =
    try:
      verifyStoreRealisationContent(dep, root)
    except OSError as err:
      result = err.msg

  test "a smudged read-only realisation verifies":
    let (dep, root) = realise("smudged")
    check readFile(root / "blob.bin").startsWith("lfs object payload")
    let refusal = refusalOf(dep, root)
    checkpoint("refusal: " & refusal)
    check refusal == ""

  test "a read-only realisation of pointer files verifies":
    let (dep, root) = realise("pointers", pointers = true)
    check readFile(root / "blob.bin").startsWith(
      "version https://git-lfs.github.com/spec/v1")
    let refusal = refusalOf(dep, root)
    checkpoint("refusal: " & refusal)
    check refusal == ""

  test "a changed LFS file in a smudged realisation is refused":
    let (dep, root) = realise("changed-lfs", change = proc (root: string) =
      writeFile(root / "blob.bin", repeat("tampered payload!!\n", 4096)))
    let refusal = refusalOf(dep, root)
    checkpoint("refusal: " & refusal)
    check "differ from the pinned revision" in refusal
    check "blob.bin" in refusal

  test "a changed ordinary file is refused":
    let (dep, root) = realise("changed-plain", change = proc (root: string) =
      writeFile(root / "README", "edited\n"))
    let refusal = refusalOf(dep, root)
    checkpoint("refusal: " & refusal)
    check "differ from the pinned revision" in refusal
    check "README" in refusal
