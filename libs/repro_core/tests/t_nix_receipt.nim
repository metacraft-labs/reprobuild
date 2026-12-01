## The receipt a Nix provisioning edge writes: every realised output by its
## store path and the NAR hash the local store registered for it
## (Dependency-Provisioning-In-Build-Graph.md §"Implementation status";
## Edge-Derived-Identities.md §3.2 item 1, §10 decision 13 C6). A store path
## is input-addressed, so the path alone does not name the bytes; the
## receipt is a declared input of every consumer of the tool, and its NAR
## hashes are what make a consumer's key bind those bytes.
##
## MOCK POLICY -- NO MOCKS. The codec cases are plain text. The store cases
## ask this host's real store, with `nix-store --query --hash` and
## `nix hash convert` as the oracle, which the module does not run.

import std/[os, osproc, strutils, unittest]

import repro_core/nix_receipt
import repro_core/nix_store_identity
import repro_core/nix_store_roots
import repro_test_support/reasoned_skip

const
  NoNixReason = "[host N/A] no nix-store on PATH; the receipt asks this " &
    "host's real store"
  Sri = "sha256-hM20uyap1a0M9d344I692r+ik4gTMyj60cQWO+hAYP8="
  PathA = "/nix/store/00000000000000000000000000000000-a"
  PathB = "/nix/store/11111111111111111111111111111111-b-dev"

proc oracleNarHash(storePath: string): string =
  let (b32, c1) = execCmdEx("nix-store --query --hash " &
    quoteShell(storePath))
  doAssert c1 == 0, b32
  let (sri, c2) = execCmdEx("nix hash convert --hash-algo sha256 --to sri " &
    quoteShell(b32.strip()))
  doAssert c2 == 0, sri
  sri.strip()

proc storeRootOf(path: string): string =
  result = path
  while result.len > 0 and parentDir(result) != nixStoreDir():
    result = parentDir(result)

suite "the receipt's text":

  test "each output is its store path and NAR hash, one per line, in order":
    let text = formatNixReceipt([
      NixReceiptEntry(storePath: PathA, narHash: Sri),
      NixReceiptEntry(storePath: PathB, narHash: Sri)])
    check text == PathA & " nar:" & Sri & "\n" & PathB & " nar:" & Sri
    let back = parseNixReceipt(text)
    check back.len == 2
    check back[0] == NixReceiptEntry(storePath: PathA, narHash: Sri)
    check back[1].storePath == PathB
    check nixReceiptBindsEveryOutput(back)

  test "an output whose hash is not known is its path alone":
    let text = formatNixReceipt([
      NixReceiptEntry(storePath: PathA, narHash: Sri),
      NixReceiptEntry(storePath: PathB, narHash: "")])
    check text == PathA & " nar:" & Sri & "\n" & PathB
    let back = parseNixReceipt(text)
    check back[1] == NixReceiptEntry(storePath: PathB, narHash: "")
    check not nixReceiptBindsEveryOutput(back)

  test "a receipt written before NAR hashes reads as paths with none":
    # The engine wrote one store path per line, with no trailing newline.
    let back = parseNixReceipt(PathA & "\n" & PathB)
    check back.len == 2
    check back[0] == NixReceiptEntry(storePath: PathA, narHash: "")
    check back[1] == NixReceiptEntry(storePath: PathB, narHash: "")
    check not nixReceiptBindsEveryOutput(back)

  test "a malformed hash binds nothing, and an empty receipt binds no output":
    for line in [PathA & " nar:", PathA & " nar:md5-abc",
                 PathA & " sha256-hM20", PathA & " nar:" & Sri & " extra"]:
      checkpoint line
      let back = parseNixReceipt(line)
      check back.len == 1
      check back[0].storePath == PathA
      check back[0].narHash == ""
    check parseNixReceipt("").len == 0
    check parseNixReceipt("\n\n").len == 0
    check not nixReceiptBindsEveryOutput(parseNixReceipt(""))

suite "the receipt of outputs in this host's store":

  test "each output's NAR hash is the one the store registered":
    if findExe("nix-store").len == 0:
      skip(NoNixReason)
    else:
      # Two store paths this host's store certainly holds: Nix's own, and
      # one it refers to.
      let a = storeRootOf(expandFilename(hostNixExecutable()))
      let (refs, code) = execCmdEx("nix-store --query --references " &
        quoteShell(a))
      require code == 0
      var b = ""
      for line in refs.splitLines():
        if line.strip().len > 0 and line.strip() != a:
          b = line.strip()
          break
      require b.len > 0
      let entries = nixReceiptEntries([a, b], newNixStoreIdentities())
      check entries.len == 2
      check entries[0] == NixReceiptEntry(storePath: a,
        narHash: oracleNarHash(a))
      check entries[1] == NixReceiptEntry(storePath: b,
        narHash: oracleNarHash(b))
      check nixReceiptBindsEveryOutput(entries)

  test "a path the store does not hold is named without a hash":
    if findExe("nix-store").len == 0:
      skip(NoNixReason)
    else:
      let absent = "/nix/store/0000000000000000000000000000000a-" &
        "reprobuild-not-in-any-store"
      let entries = nixReceiptEntries([absent], newNixStoreIdentities())
      check entries == @[NixReceiptEntry(storePath: absent, narHash: "")]
