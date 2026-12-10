## ReproOS-Agent-Harbor-Integration M5 at library level: an accepted change
## becomes a recipe-relative v1 Remix patch, a signed draft overlay manifest
## and a detached export bundle, and the health checks it declares are
## parsed exactly as written.
##
## The pure half of `stage`: no `repro` binary, no generation. The build and
## the interface artifact that `generation.stage` adds are exercised by
## `t_e2e_agent_harbor_change_to_generation_and_remix`.

import std/[os, sequtils, strutils, tempfiles, unittest]

import repro_remix
import repro_peer_cache/auth as peerAuth
import repro_agent_backend

const
  MainHunk = "@@ -1 +1 @@\n" &
    "-int main(void) { return 0; }\n" &
    "+int main(void) { return 1; }\n"

proc wsDiff(file: string): string =
  ## A workspace diff (paths under the recipe directory `hello/`) of a
  ## one-line edit to `file`.
  "diff --git a/hello/" & file & " b/hello/" & file & "\n" &
    "index 1111111..2222222 100644\n" &
    "--- a/hello/" & file & "\n" &
    "+++ b/hello/" & file & "\n" & MainHunk

proc stageReason(diff: string): string =
  try:
    discard recipeRelativePatch(diff, "hello")
    "accepted"
  except StageError as e:
    e.msg

proc bytesOfText(s: string): seq[byte] =
  for c in s: result.add byte(ord(c))

proc digestOf(fill: byte): Digest32 =
  for i in 0 ..< 32: result[i] = fill

suite "M5 — the change as a recipe-relative v1 patch":
  test "a workspace diff is rewritten relative to the recipe directory":
    check recipeRelativePatch(wsDiff("src/main.c"), "hello") ==
      "diff --git a/src/main.c b/src/main.c\n" &
      "index 1111111..2222222 100644\n" &
      "--- a/src/main.c\n" &
      "+++ b/src/main.c\n" & MainHunk

  test "a change to a path outside the recipe is refused":
    # A mode change has no ---/+++ lines: only the header names the path.
    let modeOnly = "diff --git a/other/x b/other/x\n" &
      "old mode 100644\nnew mode 100755\n"
    check "outside the recipe" in stageReason(wsDiff("src/main.c") & modeOnly)
    # A sibling whose name merely starts with the recipe's is outside it.
    check "outside the recipe" in stageReason(
      wsDiff("src/main.c").replace("hello/", "hello-extra/"))

  test "a ---/+++ pair outside the recipe is refused without a git header":
    let bare = "--- a/other/main.c\n+++ b/other/main.c\n" & MainHunk
    check "outside the recipe" in stageReason(bare)

  test "an empty change is refused as nothing to stage":
    check "there is no change to stage" in stageReason("")

  test "a change v1 patches cannot carry is refused with the reader's reason":
    let rename = "diff --git a/hello/a.c b/hello/b.c\n" &
      "similarity index 100%\nrename from hello/a.c\nrename to hello/b.c\n"
    check "cannot be a v1 Remix patch" in stageReason(rename)
    let binary = "diff --git a/hello/logo.png b/hello/logo.png\n" &
      "Binary files a/hello/logo.png and b/hello/logo.png differ\n"
    check "cannot be a v1 Remix patch" in stageReason(binary)

suite "M5 — declared health checks":
  test "every kind is spelled as the manifest spells it":
    let hs = parseHealthChecks("unit-active:a;unit-not-failed:b;" &
      "socket-listening:c;path-exists:d;command-exit-zero:e")
    check hs.mapIt(it.kind) == @[hcUnitActive, hcUnitNotFailed,
      hcSocketListening, hcPathExists, hcCommandExitZero]
    check hs.mapIt(it.target) == @["a", "b", "c", "d", "e"]

  test "the timeout is optional and defaults to 30 seconds":
    let hs = parseHealthChecks("command-exit-zero:greeter:5;path-exists:bin/greeter")
    check hs.len == 2
    check hs[0].timeoutSeconds == 5
    check hs[1].timeoutSeconds == 30

  test "no checks, and empty entries, declare nothing":
    check parseHealthChecks("").len == 0
    check parseHealthChecks("path-exists:bin/greeter;").len == 1

  test "a malformed check is refused, never guessed":
    for spec in ["path-exists", "no-such-kind:x", "path-exists:x:soon"]:
      checkpoint spec
      expect StageError:
        discard parseHealthChecks(spec)

suite "M5 — the draft overlay manifest":
  let tmp = createTempDir("agent-stage-", "")
  let key = generateKeypair()
  let patch = recipeRelativePatch(wsDiff("src/main.c"), "hello")
  let identity = InterfaceIdentity(fingerprint: digestOf(7),
                                   artifactDigest: digestOf(9))
  let rec = OwnershipRecord(package: "hello", version: "1.0",
    recipeName: "Hello_World", catalogRoot: tmp / "My Catalog",
    recipeTreeDigest: "ab".repeat(32))
  let checks = parseHealthChecks("path-exists:z;command-exit-zero:b;" &
                                 "path-exists:a")

  test "the target is the original recipe, and the patch is the change":
    let m = draftManifest(rec, identity, patch, "make it fail",
                          "x86_64-linux", checks, keyIdOf(key))
    check m.remixName == "local/hello_world"
    check m.intent == "make it fail"
    check m.platforms == @["x86_64-linux"]
    check m.targets.len == 1
    check m.targets[0].original.package == "Hello_World"
    check m.targets[0].original.interfaceFingerprint == identity.fingerprint
    check m.targets[0].original.catalogInterfaceArtifact ==
        identity.artifactDigest
    check m.targets[0].original.catalogRevision == rec.recipeTreeDigest
    check m.patches.len == 1
    check m.patches[0].strip == 1
    check m.patches[0].blob.id == blobId(bytesOfText(patch))
    check m.parents.len == 0
    check m.authors == @[Digest32(keyIdOf(key))]

  test "the version follows the patch":
    let other = recipeRelativePatch(wsDiff("src/util.c"), "hello")
    let a = draftManifest(rec, identity, patch, "", "x86_64-linux", @[],
                          keyIdOf(key))
    let b = draftManifest(rec, identity, other, "", "x86_64-linux", @[],
                          keyIdOf(key))
    let again = draftManifest(rec, identity, patch, "", "x86_64-linux", @[],
                              keyIdOf(key))
    check a.version == again.version
    check a.version != b.version

  test "a remix name starts with a letter or digit":
    var r = rec
    r.recipeName = "_private"
    check draftManifest(r, identity, patch, "", "x86_64-linux", @[],
                        keyIdOf(key)).remixName == "local/x_private"

  test "checks and parents are in canonical order, whatever the caller's":
    let m = draftManifest(rec, identity, patch, "compose", "x86_64-linux",
                          checks, keyIdOf(key), parents = @[digestOf(3), digestOf(1),
                                                    digestOf(2)])
    check m.healthChecks.mapIt((it.kind, it.target)) == @[
      (hcPathExists, "a"), (hcPathExists, "z"), (hcCommandExitZero, "b")]
    check m.parents == @[digestOf(1), digestOf(2), digestOf(3)]
    # A composition's manifest is well formed: it signs and stores.
    discard writeOverlay(tmp / "composed", m, patch, key)

  test "the overlay stores the signed manifest and the patch blob":
    let m = draftManifest(rec, identity, patch, "fix", "x86_64-linux", checks,
                          keyIdOf(key))
    let (rid, path) = writeOverlay(tmp / "overlays", m, patch, key)
    check path == tmp / "overlays" / toHex(rid) / "manifest.rbsz"
    let v = decodeAndVerify(bytesOfText(readFile(path)))
    check Digest32(v.id) == rid
    check v.manifest.remixName == m.remixName
    check v.authors.mapIt(Digest32(it)) == @[Digest32(keyIdOf(key))]
    check readFile(path.parentDir / "blobs" /
                   toHex(blobId(bytesOfText(patch)))) == patch

  test "the export bundle carries the manifest and every blob it references":
    let m = draftManifest(rec, identity, patch, "fix", "x86_64-linux", @[],
                          keyIdOf(key))
    let (rid, path) = writeOverlay(tmp / "export", m, patch, key)
    let bundle = readBundle(exportOverlay(path.parentDir))
    check bundle.manifests.len == 1
    check Digest32(bundle.manifests[0].id) == rid
    check bundle.entries.anyIt(it.kind == bekBlob and
                               it.bytes == bytesOfText(patch))

  test "an invalid manifest is refused before anything is stored":
    var m = draftManifest(rec, identity, patch, "", "x86_64-linux", @[],
                          keyIdOf(key))
    m.platforms = @["not a platform"]
    expect RemixError:
      discard writeOverlay(tmp / "invalid", m, patch, key)
    check toSeq(walkDir(tmp / "invalid")).len == 0

  removeDir(tmp)

suite "M5 — the interface identity repro graph names":
  test "output that is not a graph naming an artifact is refused":
    for output in ["not json", "{}", """{"interfacePath": ""}""",
                   """{"interfacePath": "/nonexistent/interface.rbia"}"""]:
      checkpoint output
      expect StageError:
        discard interfaceIdentityFromGraphJson(output)
