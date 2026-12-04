## The receipt a Nix provisioning edge writes, and reads back: every output
## the realisation produced, by its store path and the NAR hash the local
## store registered for it, one per line, the executable-bearing output
## first.
##
## WHY THE HASH. A `/nix/store` path is input-addressed: it names how an
## output was built, not its bytes, and two stores can hold different bytes
## under one path (Edge-Derived-Identities.md §3.2 item 1; §10 decision 13
## C6). The receipt is a declared input of every consumer of the tool
## (`withProvisioningReceiptInputs`), so the hashes it carries are what make
## a consumer's key bind the bytes. A tool's profile is `portable` only when
## every output its receipt names carries one
## (External-Package-Catalog-Adapters.md §"M21 Nix Profile Slice").
##
## THE TEXT. A line is `<store path>` followed, when the hash is known, by a
## space and `nar:<SRI>` (`sha256-` and the base64 digest, the spelling
## `nix path-info --json` reports). Lines are joined by `\n` with no trailing
## newline, as the receipt was before it carried hashes. A receipt written
## before then is read as outputs with no hash: it binds nothing, and the
## profile it backs is `local-only`.

import std/strutils

import ./nix_store_identity

type
  NixReceiptEntry* = object
    ## One realised output.
    storePath*: string
    narHash*: string
      ## `sha256-<base64>`, or "" when the store did not state it.

const NarPrefix = "nar:"

template isSriSha256(narHash: string): bool = isSha256Sri(narHash)

proc formatNixReceipt*(entries: openArray[NixReceiptEntry]): string =
  ## The receipt's text for `entries`, in their order. A hash that is not
  ## sha256 in SRI form is left out, so a reader never sees two spellings.
  var lines: seq[string]
  for entry in entries:
    if entry.narHash.len > 0 and isSriSha256(entry.narHash):
      lines.add(entry.storePath & " " & NarPrefix & entry.narHash)
    else:
      lines.add(entry.storePath)
  lines.join("\n")

proc parseNixReceipt*(text: string): seq[NixReceiptEntry] =
  ## The outputs a receipt names. A line that is a path and nothing else, or
  ## whose second field is not `nar:<SRI>`, or that carries more than two
  ## fields, is an output whose hash is not stated. Blank lines are skipped.
  for raw in text.splitLines():
    let fields = raw.strip().splitWhitespace()
    if fields.len == 0:
      continue
    var entry = NixReceiptEntry(storePath: fields[0])
    if fields.len == 2 and fields[1].startsWith(NarPrefix):
      let hash = fields[1][NarPrefix.len .. ^1]
      if isSriSha256(hash):
        entry.narHash = hash
    result.add(entry)

proc nixReceiptBindsEveryOutput*(entries: openArray[NixReceiptEntry]): bool =
  ## Whether the receipt names at least one output and states every output's
  ## hash: what a `portable` profile requires.
  if entries.len == 0:
    return false
  for entry in entries:
    if entry.narHash.len == 0:
      return false
  true

proc storeBasename(path, storeDir: string): string =
  ## The `<hash>-<name>` of `path` when it is an entry of `storeDir` itself,
  ## else "": a path elsewhere is not that store's to state a hash for.
  let cut = path.rfind('/')
  if cut <= 0 or path[0 ..< cut] != storeDir:
    return ""
  path[cut + 1 .. ^1]

proc nixReceiptEntries*(storePaths: openArray[string];
                        ids: NixStoreIdentities): seq[NixReceiptEntry] =
  ## The receipt entries for realised `storePaths`, each with the NAR hash
  ## `ids` holds or asks the store for (one batched query for all of them).
  ## A path the store does not state a hash for, or that is not an entry of
  ## its store directory, is named without one.
  var basenames: seq[string]
  for path in storePaths:
    basenames.add(storeBasename(path, ids.storeDir))
  var asked: seq[string]
  for name in basenames:
    if name.len > 0:
      asked.add(name)
  ids.prefetch(asked)
  for i, path in storePaths:
    var entry = NixReceiptEntry(storePath: path)
    if basenames[i].len > 0:
      let answer = ids.identityOf(basenames[i])
      if answer.kind == nsqBound and isSriSha256(answer.narHash):
        entry.narHash = answer.narHash
    result.add(entry)

proc nixReceiptContradictions*(entries: openArray[NixReceiptEntry];
                               ids: NixStoreIdentities): seq[string] =
  ## The outputs whose stated NAR hash this store does not hold: it states
  ## another hash for the path, or none. A receipt the engine restores or
  ## finds in place was written by some earlier run, perhaps another host's,
  ## so the hashes it states are a claim about bytes this store may not
  ## hold; a consumer keyed on them would match bytes it did not read. An
  ## output the receipt states no hash for claims nothing and is not listed.
  var asked: seq[string]
  for entry in entries:
    if entry.narHash.len > 0:
      let name = storeBasename(entry.storePath, ids.storeDir)
      if name.len > 0:
        asked.add(name)
  ids.prefetch(asked)
  for entry in entries:
    if entry.narHash.len == 0:
      continue
    let name = storeBasename(entry.storePath, ids.storeDir)
    if name.len == 0:
      result.add(entry.storePath)
      continue
    let answer = ids.identityOf(name)
    if answer.kind != nsqBound or answer.narHash != entry.narHash:
      result.add(entry.storePath)
