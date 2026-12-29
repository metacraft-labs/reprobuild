## The C runtimes a build's declared toolchain runs on.
##
## io-mon leaves the raw system calls of a C runtime alone only when its
## launcher lists that runtime, by identity (`FsSnoopRequest.exemptImages`,
## `--exempt-image`). It lists the runtime it runs on itself and the host
## system's; a process on any other one is captured as incomplete, and the
## action that ran it is never reused. A Nix toolchain runs on the glibc of
## its own closure, which is neither of the two whenever `repro` was built
## against another nixpkgs than the project's tools.
##
## WHERE THE LIST COMES FROM, AND WHERE IT MUST NOT. A program chooses its own
## interpreter and libraries, so nothing here is read from the command, its
## ELF headers or a running process. The caller passes store roots that are
## already in the action's key; the Nix database states their closure; a
## runtime is a glibc IN that closure. A runtime a command brings along from
## anywhere else is not listed, and its capture stays incomplete.
##
## WHAT IS LISTED: the loader, `libc.so.6` and `libm.so.6`, never another
## library of the closure (`librustc_driver`, say). The monitor hooks the
## runtime at its exported functions; other libraries stay monitored.
##
## WHOSE GLIBC. Only one whose store entry carries a signature of the public
## nixpkgs cache that Nix verifies against that cache's public key
## (`NixpkgsCachePublicKey`). A glibc that a project builds itself
## may behave differently, so it is not listed. Neither the file names nor "not
## built on this host" tells such a glibc apart: it may come from an
## organisation's own cache, whose key this host trusts for other reasons. A
## nixpkgs glibc compiled locally carries no signature and is not listed, which
## costs reuse and nothing else. A content-addressed entry is not listed
## either, signed or not: its name follows from its bytes, which says nothing
## of who built them, and Nix verifies it without looking at a signature.
##
## The signature covers the entry's path, NAR hash, size and references as the
## local Nix database states them. The entry's contents are not hashed again.

import std/[json, monotimes, os, strtabs, strutils, tables, times]

import ./host_nix_calls
import ./nix_store_roots
import ./paths

const
  GlibcRuntimeFileNames* = ["ld-linux-x86-64.so.2", "libc.so.6", "libm.so.6"]
    ## The files of a glibc that are listed, all three or none.
  NixpkgsCacheKeyName* = "cache.nixos.org-1"
    ## The key the public nixpkgs cache signs with. Not a setting: the keys a
    ## host trusts to substitute from are not evidence of who built a glibc.
  NixpkgsCachePublicKey* = NixpkgsCacheKeyName &
    ":6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
    ## Its public half, Nix's own default for `trusted-public-keys`
    ## (https://nix.dev/manual/nix/latest/command-ref/conf-file.html#conf-trusted-public-keys).
  HostStore = "auto"
    ## `--store`: this host's own store, through its daemon or directly,
    ## whatever store a configuration names.
  RuntimeQueryLimit = initDuration(seconds = 20)
    ## A closure query is a database lookup (tens of milliseconds). One that
    ## takes longer is given up: the captures are then graded incomplete,
    ## which costs reuse and never correctness.
  RuntimeQueryRetryAfter = initDuration(seconds = 300)
    ## How long a failure is remembered. The caller is the build's scheduler:
    ## a Nix that does not answer must cost it one limit per this time, not
    ## one per root.
  MaxListedRuntimes* = 16
    ## io-mon's list holds 128 files, its own defaults included. A runtime
    ## past the limit is not listed, which costs reuse and nothing else.
  NixStorePrefix = "/nix/store/"

proc storeEntryOf(path: string): string =
  ## `/nix/store/<entry>` for a path at or below it; "" for any other path.
  if not path.startsWith(NixStorePrefix):
    return ""
  let entry = path[NixStorePrefix.len .. ^1].split('/', maxsplit = 1)[0]
  if entry.len == 0 or entry[0] == '.': "" else: NixStorePrefix & entry

proc glibcRuntimeFiles*(storeEntry: string): seq[string] =
  ## The three runtime files of `storeEntry` when it is a glibc: all of
  ## `GlibcRuntimeFileNames` in its `lib`, each a regular file of the entry
  ## itself. Empty otherwise: a link out of the entry names bytes the entry
  ## does not hold.
  for name in GlibcRuntimeFileNames:
    let path = storeEntry / "lib" / name
    let real =
      try: expandFilename(extendedPath(path))
      except OSError: return @[]
    if storeEntryOf(real) != storeEntry or not fileExists(real):
      return @[]
    result.add(real)

type ClosureAnswer = object
  answered: bool
  at: MonoTime
  files: seq[string]

var
  answers {.threadvar.}: Table[string, ClosureAnswer]
    ## By `nix-store`, store and root. A store entry is immutable, so an
    ## answer holds for the life of the thread; a refusal (an entry the store
    ## does not know, a glibc without a valid signature) is asked again after
    ## `RuntimeQueryRetryAfter`.
  silent {.threadvar.}: Table[string, MonoTime]
    ## When a `nix-store` last failed to start or to answer in time. Until
    ## `RuntimeQueryRetryAfter` has passed it is asked nothing.

proc recent(at: MonoTime): bool =
  getMonoTime() - at < RuntimeQueryRetryAfter

proc askNix(exe: string; args: openArray[string]): HostNixResult =
  ## One bounded question to the LOCAL store, whatever store `NIX_REMOTE`
  ## names. Raises when the command cannot be started.
  let env = hostNixEnvironment()
  env.del("NIX_REMOTE")
  runHostNix(exe, args, mergeStderr = false,
    overallLimit = RuntimeQueryLimit, gcWaitLimit = RuntimeQueryLimit,
    env = env)

proc nixpkgsSignedEntries*(pathInfo: string): seq[string] =
  ## The store entries that `pathInfo`, the output of `nix path-info --json`
  ## keyed by path, states a signature of `NixpkgsCacheKeyName` for, and no
  ## content address. Any other shape of output states none. What it states is
  ## a claim: `signatureIsValid` verifies it.
  let node =
    try: parseJson(pathInfo)
    except CatchableError: return @[]
  if node.kind != JObject:
    return
  for path, info in node:
    if info.kind != JObject:
      continue
    # Null for an entry that is not content-addressed; a Nix that leaves the
    # field out then means the same.
    let ca = info{"ca"}
    if ca != nil and ca.kind != JNull:
      continue
    for signature in info{"signatures"}.getElems():
      let parts = signature.getStr().split(':', maxsplit = 1)
      if parts.len == 2 and parts[0] == NixpkgsCacheKeyName and
          parts[1].len > 0:
        result.add(path)
        break

type SignatureAnswer = object
  valid: bool
  at: MonoTime

var signatures {.threadvar.}: Table[string, SignatureAnswer]
  ## By store and store entry, so that an entry in the closures of many roots
  ## is not verified for each of them. Kept per thread; the engine asks from
  ## its scheduler's. A valid signature is remembered until that thread ends. A
  ## refusal is asked again after `RuntimeQueryRetryAfter`, for an entry can be
  ## given a signature later (`nix store copy-sigs`).

proc signatureKey(store, entry: string): string =
  store & "\n" & entry

proc signatureIsValid(nix, store, entry: string): HostNixResult =
  ## Asks Nix to verify the signatures of `entry` against
  ## `NixpkgsCachePublicKey` and no other key; exit code 0 says that one is
  ## valid. The caller has made sure that the entry is not content-addressed.
  ##
  ## `trusted-public-keys` replaces the host's list, `extra-` entries included.
  ## `secret-key-files` is emptied because Nix trusts the public halves of a
  ## host's own signing keys as well. No `--substituter` is named and
  ## `--offline` is given: only what the store itself records is looked at.
  askNix(nix, ["--extra-experimental-features", "nix-command",
    "--store", store,
    "--option", "trusted-public-keys", NixpkgsCachePublicKey,
    "--option", "secret-key-files", "",
    "store", "verify", "--offline", "--no-contents", "--sigs-needed", "1",
    entry])

proc askSignatures(store: string; entries: seq[string]): bool =
  ## Records in `signatures` which of `entries` carry a valid signature. An
  ## entry Nix cannot be asked about is recorded as a refusal. False when Nix
  ## did not answer in time or could not be started.
  for entry in entries:
    signatures[signatureKey(store, entry)] =
      SignatureAnswer(at: getMonoTime())
  let nix =
    try: hostNixExecutable(followSymlinks = false)
    except CatchableError: ""
  if nix.len == 0:
    return false
  # The arguments `nix_store_identity.askBatch` explains; the second form is
  # for a Nix older than `--json-format`.
  let base = @["--extra-experimental-features", "nix-command",
    "--store", store, "path-info", "--offline", "--json"]
  for form in [base & @["--json-format", "1"], base]:
    let asked =
      try: askNix(nix, form & entries)
      except CatchableError: return false
    if asked.tripped != hnbNone:
      return false
    if asked.exitCode == 0:
      for entry in nixpkgsSignedEntries(asked.output):
        if entry notin entries:
          continue
        # One entry per call: the exit code speaks for all that are named.
        let verified =
          try: signatureIsValid(nix, store, entry)
          except CatchableError: return false
        if verified.tripped != hnbNone:
          return false
        signatures[signatureKey(store, entry)] = SignatureAnswer(
          valid: verified.exitCode == 0, at: getMonoTime())
      return true
    if "--json-format" notin asked.errorOutput:
      return true
  true

proc queryRuntimes(nixStore, store, root: string): ClosureAnswer =
  ## One root per query: a root the store does not know fails its own query
  ## and none of the others.
  let asked =
    try: askNix(nixStore, ["--store", store, "-qR", root])
    except CatchableError:
      silent[nixStore] = getMonoTime()
      return ClosureAnswer(at: getMonoTime())
  result.at = getMonoTime()
  if asked.tripped != hnbNone:
    silent[nixStore] = result.at
    return
  if asked.exitCode != 0:
    return
  var found: seq[tuple[entry: string; files: seq[string]]]
  var unanswered: seq[string]
  for line in asked.output.splitLines():
    let entry = storeEntryOf(line.strip())
    if entry.len == 0:
      continue
    let files = glibcRuntimeFiles(entry)
    if files.len > 0:
      found.add((entry, files))
      let known = signatures.getOrDefault(signatureKey(store, entry))
      if not known.valid and
          not (signatures.hasKey(signatureKey(store, entry)) and
            known.at.recent):
        unanswered.add(entry)
  if unanswered.len > 0:
    let answered = askSignatures(store, unanswered)
    result.at = getMonoTime()
    if not answered:
      silent[nixStore] = result.at
  result.answered = true
  for (entry, files) in found:
    if signatures.getOrDefault(signatureKey(store, entry)).valid:
      result.files.add(files)
    else:
      result.answered = false

proc toolchainRuntimeFiles*(toolRoots: openArray[string];
                            nixStore = ""; store = HostStore): seq[string] =
  ## The runtime files of every nixpkgs glibc in the closures of the Nix store
  ## entries among `toolRoots`, without repeats. EVERY ROOT MUST BE IN THE
  ## ACTION'S KEY: a runtime listed here makes a capture complete, and a
  ## complete capture is reused. Empty when there is no such root, no Nix, or
  ## no answer from it. `nixStore` is the `nix-store` to ask ("" is the
  ## host's) and `store` the store it and `nix` are asked about; only tests
  ## name others.
  when defined(linux) and defined(amd64):
    var exe = ""
    for path in toolRoots:
      let root = storeEntryOf(path)
      if root.len == 0:
        continue
      if exe.len == 0:
        exe = resolveNixStoreExe(nixStore)
        if exe.len == 0:
          return
      let key = exe & "\n" & store & "\n" & root
      var known = answers.getOrDefault(key)
      if not known.answered and
          not (answers.hasKey(key) and known.at.recent) and
          not (silent.hasKey(exe) and silent.getOrDefault(exe).recent):
        known = queryRuntimes(exe, store, root)
        answers[key] = known
      for file in known.files:
        if file notin result:
          if result.len >= MaxListedRuntimes * GlibcRuntimeFileNames.len:
            return
          result.add(file)
