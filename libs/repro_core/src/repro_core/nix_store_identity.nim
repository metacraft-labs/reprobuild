## The identity of a `/nix/store` path in a portable record: its store path
## and the NAR hash the store registered for it.
##
## Specified by Edge-Derived-Identities.md § 3.2, the amendment of 2026-11-29
## "the Nix store root", items 1 and 3 to 5 (campaign M19, deliverable 7). A
## Nix store path is input-addressed, not content-addressed: two hosts can
## hold different bytes under one path. So a portable record names every
## access under `/nix/store/<hash>-<name>/…` by that store path, and
## identifies it by the NAR hash of the path, never by the path alone. The
## portable record itself (one input per store path, its entry kind, the
## codec) belongs to campaign M17; this module answers only "what is this
## store path's NAR hash here, or why can it not be stated".
##
## Where an answer comes from, in this order:
##
## 1. A NAR hash a `nix-realise` edge or a provisioning receipt in the run
##    produced for the path (`noteRealisedOutput`). That edge already
##    verified it; the store is not asked again.
## 2. The NAR hash the local store has registered for the path. Nix computes
##    and checks it when it registers a path (a local build hashes what it
##    built; a substitution is refused unless it matches), and
##    `nix path-info --json` reports it from the store database without
##    reading the path's bytes. The second source is required: a process the
##    graph runs loads store paths no edge realises, such as the loader and C
##    library of reprobuild's own record wrapper.
##
## Only the store directory `/nix/store` is bound (`PortableNixStoreDir`,
## item 1): a store path is named by its basename, which is sound only when
## both hosts share the store directory, because it enters every store
## path's hash. Any other store refuses every path.
##
## Every answer is kept for the life of a `NixStoreIdentities`, which is one
## build (item 7): a path collected and registered again under another hash
## during that build keeps its first answer, and the next build asks again.
## That includes the answers that fail closed. A store that could not be
## queried stays unqueryable for the build, so a record and a lookup made in
## the same build never disagree about a path. The one exception is an
## answer that bound nothing being replaced by a realised output of the same
## build (`noteRealisedOutput`): that is new evidence, not a second opinion.
##
## The residual, from the specification (item 7): the hash comes from the
## store database, so bytes changed under a registered path after
## registration, on a writable store, are not seen. `nix store verify` is the
## check for that.
##
## Every answer that is not a binding carries a reason (`NixStoreQueryKind`)
## and a detail naming the path, so a non-portable diagnostic and
## `repro cache explain` can say why.
##
## Cost. One `nix path-info` costs about 150 ms whether it names one path or
## many (measured on nixos-ci-bare-001, Nix 2.34.8, 2026-11-29), so a caller
## that knows its paths up front passes them to `prefetch` in one batch.
##
## Sharing. A `NixStoreIdentities` is guarded by its own lock and condition,
## so one instance may answer several threads at once. It is a `ref`, and
## under ORC its reference count is NOT atomic: copying or dropping the ref
## on several threads at once can corrupt the count and free the object
## while it is in use. So create it once, on the thread that owns the build,
## keep that reference alive until every worker that uses it has been
## joined, and give other threads `view` (a `NixStoreIdentitiesView`, a
## plain pointer) and nothing else. Not a closure: a closure's environment
## is a reference-counted object too, and it holds a counted copy of the
## ref, so handing one to a worker is the same race one level down. A view
## used after the owner's ref is gone is a use-after-free; nothing but this
## rule prevents that.

import std/[base64, json, locks, os, osproc, sets, streams, strtabs, strutils,
  tables]

import ./ambient_execution
import ./nix_store_roots
import ./process_close
from ./process_streams import drainStream

type
  NixStoreQueryKind* = enum
    nsqStoreUnqueryable
      ## Nix could not be run, or its answer could not be read. It is the
      ## zero value on purpose: a default-constructed answer binds nothing.
    nsqOutsideStore
      ## The path is not under the store directory at all. Only
      ## `storePathName` answers this; a basename is never outside.
    nsqNotStorePath
      ## Under the store, but its first component is not a store path name
      ## (`<hash>-<name>`, by Nix's own rules).
    nsqUnregistered
      ## A well-formed store path the store has not registered (never
      ## realised here, or collected).
    nsqRefused
      ## Nothing a record may name: the store directory itself, a
      ## store-internal path such as `.links`, a path that is not resolved
      ## (a `.` or `..` component), any path of a store whose directory is
      ## not `PortableNixStoreDir`, or a realised output that contradicts
      ## the answer already held.
    nsqBound
      ## `narHash` is the path's NAR hash, in SRI form (`sha256-<base64>`).

  NixStoreQuery* = object
    kind*: NixStoreQueryKind
    basename*: string   ## `<hash>-<name>`, when the access named one.
    narHash*: string    ## Set only for `nsqBound`.
    detail*: string     ## Why, naming the path, for every other kind.

  NixStorePathName* = object
    ## What a store access names: a store path's basename, or why none.
    ok*: bool
    basename*: string
    failure*: NixStoreQuery  ## Set when not `ok`.

  Guard = object
    ## The lock and condition, apart from the managed fields, so that only
    ## this object needs a destructor of its own (Nim 2 lifts the rest).
    lock: Lock
    answered: Cond                       ## Signalled when a query finishes.

  NixStoreIdentitiesObj* = object
    ## Fields private; reached through `NixStoreIdentities` (the owner's
    ## ref) or `NixStoreIdentitiesView` (another thread's pointer).
    storeDir: string
    nix: string                          ## The `nix` to ask; "" = none.
    nixResolved: bool                    ## Whether `nix` has been looked up.
    guard: Guard
    known: Table[string, NixStoreQuery]  ## By basename.
    inFlight: HashSet[string]            ## Basenames a query is asking now.
    queries: int
    nixStarts: int

  NixStoreIdentities* = ref NixStoreIdentitiesObj
    ## The answers of one build, shared by the recorder and the lookup. Held
    ## by the thread that owns the build (see "Sharing" in the module doc).

  NixStoreIdentitiesView* = ptr NixStoreIdentitiesObj
    ## The same answers, for another thread: no reference count, so a worker
    ## can use it freely while the owner keeps its `NixStoreIdentities`
    ## alive (`view`).

const
  PortableNixStoreDir* = "/nix/store"
    ## The only store directory whose paths are bound (the amendment's
    ## item 1). Any other store refuses every path.
  NixStoreNameChars = {'A'..'Z', 'a'..'z', '0'..'9', '+', '-', '.', '_',
                       '?', '='}
    ## The characters Nix allows in a store path name (`checkName`,
    ## `src/libstore/path.cc`).
  StoreInternalNames = ["trash"]
    ## Entries of the store directory Nix itself keeps, beside the dot
    ## entries (`.links`): `trash` is where `nix-store --gc` moves what it
    ## deletes (`LocalStore::trashDir`). Neither is a store path. A build's
    ## lock and scratch entries (`<hash>-<name>.lock`, `.chroot`, `.check`)
    ## have well-formed names and are never registered, so they answer
    ## `nsqUnregistered`, which also fails closed.
  Sha256SriPrefix = "sha256-"
  Sha256SriLen = Sha256SriPrefix.len + 44
    ## `sha256-` and the base64 of 32 bytes, padding included.

proc `=destroy`(x: Guard) =
  deinitLock(x.lock)
  deinitCond(x.answered)

proc `=copy`(dest: var Guard; src: Guard) {.error.}
  ## A lock is not copied.

template lock(ids: NixStoreIdentitiesView): Lock = ids.guard.lock
template answered(ids: NixStoreIdentitiesView): Cond = ids.guard.answered

func trimmedDir(dir: string): string =
  result = dir
  while result.len > 1 and result.endsWith("/"):
    result.setLen(result.len - 1)

func refused(detail: string; basename = ""): NixStoreQuery =
  NixStoreQuery(kind: nsqRefused, basename: basename, detail: detail)

proc nameProblem(name: string): string =
  ## "" when `name` (the part after `<hash>-`) is a name Nix accepts:
  ## `checkName` in `src/libstore/path.cc`. A leading `.` is allowed, except
  ## for `.` and `..` themselves and a first dash-separated component that
  ## is `.` or `..`.
  if name.len == 0:
    return "has an empty name"
  if name.len > NixStoreNameMaxLen:
    return "has a name longer than Nix allows"
  if name[0] == '.':
    if name.len == 1 or name[1] == '-':
      return "has a name whose first component is '.'"
    if name[1] == '.' and (name.len == 2 or name[2] == '-'):
      return "has a name whose first component is '..'"
  for c in name:
    if c notin NixStoreNameChars:
      return "has a character Nix does not allow in a name"
  ""

proc basenameProblem(basename: string): string =
  ## "" when `basename` is a well-formed `<hash>-<name>` store path name.
  if basename.len < NixStoreHashLen + 2:
    return "'" & basename & "' is not a store path name (<hash>-<name>)"
  for i in 0 ..< NixStoreHashLen:
    if basename[i] notin NixBase32Alphabet:
      return "'" & basename & "' does not start with a base-32 store hash"
  if basename[NixStoreHashLen] != '-':
    return "'" & basename & "' has no '-' after its store hash"
  let problem = nameProblem(basename[NixStoreHashLen + 1 .. ^1])
  if problem.len > 0:
    return "'" & basename & "' " & problem
  ""

proc sriProblem(narHash: string): string =
  ## "" when `narHash` is a sha256 hash in SRI form.
  if not narHash.startsWith(Sha256SriPrefix) or narHash.len != Sha256SriLen:
    return "'" & narHash & "' is not a sha256 hash in SRI form"
  try:
    if decode(narHash[Sha256SriPrefix.len .. ^1]).len != 32:
      return "'" & narHash & "' does not decode to 32 bytes"
  except ValueError:
    return "'" & narHash & "' is not valid base64"
  ""

proc isSha256Sri*(narHash: string): bool =
  ## Whether `narHash` is a sha256 hash in SRI form (`sha256-` and the
  ## base64 of 32 bytes), the one spelling a binding carries.
  sriProblem(narHash).len == 0

proc storePathName*(path, storeDir: string): NixStorePathName =
  ## The store path basename an access at `path` names, or why it names
  ## none. `path` is absolute, as the monitor reports it; a read deep inside
  ## a store path names that store path.
  ##
  ## `path` must be where the access RESOLVES, symbolic links followed (the
  ## amendment's item 2). A NAR hash covers a link's target string, not the
  ## bytes behind it, so a link inside a store path that points out of it
  ## must be classified at its target; that is the caller's walk to do, and
  ## this function does not touch the filesystem. A path that is visibly not
  ## resolved (an empty, `.` or `..` component beneath the store) is
  ## refused rather than guessed at: `/nix/store/<h>-x/../../etc/passwd` is
  ## not a read of `<h>-x`.
  let dir = trimmedDir(storeDir)
  let p = trimmedDir(path)
  if p == dir:
    return NixStorePathName(failure: refused(
      "the store directory itself (" & dir & ") is host state, not a store path"))
  if not p.startsWith(dir & "/"):
    return NixStorePathName(failure: NixStoreQuery(kind: nsqOutsideStore,
      detail: path & " is not under the store directory " & dir))
  let parts = p[dir.len + 1 .. ^1].split('/')
  for part in parts:
    if part.len == 0 or part == "." or part == "..":
      return NixStorePathName(failure: refused(
        path & " is not a resolved path (it has an empty, '.' or '..' " &
        "component), so the store path it reads cannot be named"))
  let first = parts[0]
  if first.startsWith(".") or first in StoreInternalNames:
    return NixStorePathName(failure: refused(
      path & " is store-internal (" & dir & "/" & first & ")"))
  let problem = basenameProblem(first)
  if problem.len > 0:
    return NixStorePathName(failure: NixStoreQuery(kind: nsqNotStorePath,
      detail: path & ": " & problem))
  NixStorePathName(ok: true, basename: first)

proc newNixStoreIdentities*(storeDir = nixStoreDir();
                            nix = ""): NixStoreIdentities =
  ## The answers for one build, against the store at `storeDir`, asked with
  ## `nix` (else `REPRO_FOREIGN_ENV_NIX`, else the first `nix` on PATH, the
  ## same `nix` `resolveNixStoreExe` registers roots next to).
  result = NixStoreIdentities(storeDir: trimmedDir(storeDir), nix: nix,
    nixResolved: nix.len > 0)
  initLock(result.guard.lock)
  initCond(result.guard.answered)

proc view*(ids: NixStoreIdentities): NixStoreIdentitiesView =
  ## The pointer another thread uses. Valid while the owner's
  ## `NixStoreIdentities` is alive.
  addr ids[]

proc storeDir*(ids: NixStoreIdentities): string =
  ## The store directory these answers are about, without a trailing `/`.
  ids.storeDir

proc storeQueries*(ids: NixStoreIdentitiesView): int =
  ## How many queries were made of the store (batches, not paths).
  withLock ids.lock:
    result = ids.queries

proc nixStarts*(ids: NixStoreIdentitiesView): int =
  ## How many times `nix` was started: a query, plus a rerun on a Nix that
  ## predates `--json-format`. A test proves memoisation with it.
  withLock ids.lock:
    result = ids.nixStarts

proc precheck(ids: NixStoreIdentitiesView; basename: string;
              answer: var NixStoreQuery): bool =
  ## The answers that need no store: false and `answer` set when `basename`
  ## is refused or malformed here. Called with the lock held.
  if ids.storeDir != PortableNixStoreDir:
    answer = refused("the Nix store is at " & ids.storeDir & ", not " &
      PortableNixStoreDir & ", so its paths cannot be named portably (" &
      basename & ")", basename)
    return false
  if basename.startsWith(".") or basename in StoreInternalNames:
    answer = refused("'" & basename & "' is store-internal", basename)
    return false
  let problem = basenameProblem(basename)
  if problem.len > 0:
    answer = NixStoreQuery(kind: nsqNotStorePath, basename: basename,
      detail: problem)
    return false
  true

proc noteRealisedOutput*(ids: NixStoreIdentitiesView;
                         basename, narHash: string): NixStoreQuery
                        {.raises: [].} =
  ## Record the NAR hash a `nix-realise` edge or a provisioning receipt in
  ## this build produced for `basename` (source 1 of the module doc), and
  ## return the answer now held for it.
  ##
  ## It is held to the same rules as an answer from the store: a store not
  ## at `/nix/store`, a malformed name and a hash that is not sha256 in SRI
  ## form bind nothing. A malformed hash is not recorded at all; the next
  ## question about the path asks the store. It never changes a binding already held: the same
  ## hash is a no-op, and a different one turns the path `nsqRefused` for
  ## the rest of the build, because one build must not name one path by two
  ## identities. It does replace an answer that bound nothing (a path the
  ## store had not registered when it was first asked, realised since).
  withLock ids.lock:
    var answer: NixStoreQuery
    let held = ids.known.getOrDefault(basename)
    let isHeld = basename in ids.known
    if not ids.precheck(basename, answer):
      ids.known[basename] = answer
      result = answer
    elif sriProblem(narHash).len > 0:
      # The edge's report is unusable, but says nothing about the store: it
      # is not held, so a later question asks the store as if no report had
      # come. The caller is told it was refused.
      result = refused("the realised output " & basename & " has the NAR " &
        "hash " & sriProblem(narHash) & "; it was not recorded", basename)
    elif isHeld and held.kind == nsqBound and held.narHash != narHash:
      answer = refused("the realised output " & basename & " has the NAR " &
        "hash " & narHash & ", but " & held.narHash & " was already " &
        "answered for it in this build", basename)
      ids.known[basename] = answer
      result = answer
    elif isHeld and held.kind in {nsqBound, nsqRefused}:
      result = held
    else:
      answer = NixStoreQuery(kind: nsqBound, basename: basename,
        narHash: narHash)
      ids.known[basename] = answer
      result = answer

proc resolveNix(explicit: string): string {.raises: [].} =
  ## The `nix` to ask, or "" when there is none (then every path is
  ## unqueryable, `askStore`).
  try:
    hostNixExecutable(explicit, followSymlinks = false)
  except CatchableError:
    ""

proc runNix(exe: string; args: openArray[string]):
    tuple[output: string; exitCode: int] =
  ## Run Nix directly, no shell, with `hostNixEnvironment` (the caller's
  ## environment minus loader controls: a build may export a profile's
  ## `LD_LIBRARY_PATH`, which Nix must not load), and return merged
  ## stdout/stderr and the exit code.
  ##
  ## Uncontrolled deliberately, for the reason `resolveNixStoreExe` gives:
  ## this asks the developer's own Nix about the developer's own store.
  let env = hostNixEnvironment()
  # The local store is asked (`askBatch`'s `--store auto`); a `NIX_REMOTE`
  # naming another must not be the one Nix reads first.
  env.del("NIX_REMOTE")
  var p = uncontrolledStartProcess(exe, args = args, env = env,
    options = {poStdErrToStdOut})
  try:
    result.output = drainStream(p.outputStream)
    result.exitCode = p.waitForExit()
  finally:
    closeProcessOnce(p)

proc jsonLine(output: string): string =
  ## The JSON object in Nix's merged output. `path-info --json` prints it on
  ## one line of stdout; stderr adds lines such as "don't know how to build
  ## these paths" for an unregistered one. A Nix before 2.19 prints a JSON
  ## ARRAY instead, which this does not pick: such a Nix is unqueryable
  ## here, which fails closed.
  for line in output.splitLines():
    if line.startsWith("{"):
      result = line

proc askBatch(ids: NixStoreIdentitiesView; exe: string; basenames: seq[string];
              starts: var int): Table[string, NixStoreQuery] {.raises: [].} =
  ## One `nix path-info --json` over `basenames`, each answered for itself.
  ## Called without the lock held: the query is slow. `starts` counts the
  ## Nix processes started.
  proc unqueryable(detail: string): Table[string, NixStoreQuery] =
    for b in basenames:
      result[b] = NixStoreQuery(kind: nsqStoreUnqueryable, basename: b,
        detail: "cannot ask the Nix store about " & ids.storeDir & "/" & b &
        ": " & detail)
  if exe.len == 0:
    return unqueryable("no nix on PATH (or REPRO_FOREIGN_ENV_NIX)")
  var paths: seq[string] = @[]
  for b in basenames:
    paths.add(ids.storeDir & "/" & b)
  try:
    # `--extra-experimental-features nix-command`: `nix path-info` is a
    # `nix-command` subcommand, still experimental upstream, and a stock
    # install refuses it without the feature ("experimental Nix feature
    # 'nix-command' is disabled"). `--offline`: for an unregistered path
    # `path-info` otherwise asks the substituters over the network whether
    # they could supply it, which is not this question. `--json-format 1` is
    # keyed by full path with SRI hashes; on a Nix that predates the flag (it
    # answers "unrecognised flag"), plain `--json` gives that same shape from
    # 2.19 on. `--store auto`: the LOCAL store, the one whose `/nix/store`
    # the action read (the daemon's, or the local database), whatever
    # `NIX_REMOTE` or `store = ...` in a configuration says. Another store (a
    # chroot store, an ssh builder) still names its paths `/nix/store/<base>`
    # and may have registered other bytes under them; its hash must not bind
    # this host's path. `runNix` also drops `NIX_REMOTE`.
    const base = ["--extra-experimental-features", "nix-command",
                  "--store", "auto", "path-info", "--offline", "--json"]
    inc starts
    var res = runNix(exe, @base & @["--json-format", "1"] & paths)
    if res.exitCode != 0 and "unrecognised flag '--json-format'" in res.output:
      inc starts
      res = runNix(exe, @base & paths)
    let text = jsonLine(res.output)
    if text.len == 0:
      return unqueryable(exe & " path-info exited " & $res.exitCode &
        " with no JSON object: " & res.output.strip())
    let node = parseJson(text)
    if node.kind != JObject:
      return unqueryable("nix path-info answered " & $node.kind &
        ", not an object")
    # Nix keys its answer by the paths in ITS store directory. One that uses
    # another directory than ours (another compiled-in default) answers for
    # none of the paths asked; that is a store we cannot query, not a set of
    # unregistered paths. (Current Nix refuses such a path before printing
    # any JSON, so this is a second line of defence; either way it fails
    # closed, as unqueryable rather than the item-5 "refused".)
    var anyAsked = false
    for p in paths:
      if node.hasKey(p):
        anyAsked = true
        break
    if not anyAsked:
      return unqueryable("nix path-info answered for none of the paths " &
        "asked; its store is not at " & ids.storeDir)
    for b in basenames:
      let p = ids.storeDir & "/" & b
      let entry = node.getOrDefault(p)
      if entry.isNil:
        result[b] = NixStoreQuery(kind: nsqStoreUnqueryable, basename: b,
          detail: "nix path-info gave no answer for " & p)
        continue
      if entry.kind == JNull:
        result[b] = NixStoreQuery(kind: nsqUnregistered, basename: b,
          detail: p & " is not registered in the Nix store")
        continue
      let nar = entry{"narHash"}.getStr()
      let problem = sriProblem(nar)
      if problem.len > 0:
        result[b] = NixStoreQuery(kind: nsqStoreUnqueryable, basename: b,
          detail: "nix path-info gave " & p & " the NAR hash " & problem)
        continue
      result[b] = NixStoreQuery(kind: nsqBound, basename: b, narHash: nar)
  except CatchableError as e:
    return unqueryable(e.msg)

proc askStore(ids: NixStoreIdentitiesView; exe: string; basenames: seq[string];
              starts: var int): Table[string, NixStoreQuery] {.raises: [].} =
  ## `askBatch` over `basenames`, split so each `nix` command line fits in
  ## the argument budget `storePathBatches` keeps (one batch in practice: a
  ## record names a few dozen store paths).
  var paths: seq[string] = @[]
  for b in basenames:
    paths.add(ids.storeDir & "/" & b)
  for batch in storePathBatches(paths):
    var names: seq[string] = @[]
    for p in batch:
      names.add(p.extractFilename)
    for b, q in ids.askBatch(exe, names, starts):
      result[b] = q

proc prefetch*(ids: NixStoreIdentitiesView;
               basenames: openArray[string]) {.raises: [].} =
  ## Ask the store, in one query, about every basename in `basenames` not
  ## yet answered in this build. Malformed and refused names are answered
  ## without asking. A basename another thread is already asking about is
  ## not asked again: this waits for that answer.
  var wanted: seq[string] = @[]
  var waitFor: seq[string] = @[]
  var exe = ""
  withLock ids.lock:
    for b in basenames:
      if b in ids.known or b in wanted:
        continue
      if b in ids.inFlight:
        waitFor.add(b)
        continue
      var answer: NixStoreQuery
      if not ids.precheck(b, answer):
        ids.known[b] = answer
      else:
        wanted.add(b)
        ids.inFlight.incl(b)
    if wanted.len > 0:
      inc ids.queries
      if not ids.nixResolved:
        # Resolved once per build, found or not: a host with no `nix`
        # answers every later batch from this, without another PATH scan.
        if ids.nix.len == 0:
          ids.nix = resolveNix("")
        ids.nixResolved = true
      exe = ids.nix
  if wanted.len > 0:
    var starts = 0
    var answers: Table[string, NixStoreQuery]
    try:
      answers = ids.askStore(exe, wanted, starts)
    finally:
      # Whatever happened to the query, even a Defect escaping it, every
      # basename it held leaves `inFlight` with an answer, and the waiters
      # are woken: none of them may wait forever.
      withLock ids.lock:
        ids.nixStarts += starts
        for b in wanted:
          ids.inFlight.excl(b)
          if b notin ids.known:
            ids.known[b] = answers.getOrDefault(b, NixStoreQuery(
              kind: nsqStoreUnqueryable, basename: b,
              detail: "no answer was produced for " & b))
        broadcast(ids.answered)
  if waitFor.len > 0:
    withLock ids.lock:
      for b in waitFor:
        while b notin ids.known:
          wait(ids.answered, ids.lock)

proc identityOf*(ids: NixStoreIdentitiesView;
                 basename: string): NixStoreQuery {.raises: [].} =
  ## The identity of the store path `basename` in this build: its NAR hash,
  ## or why it cannot be stated. Asks the store at most once per basename.
  let fallback = NixStoreQuery(kind: nsqStoreUnqueryable, basename: basename,
    detail: "no answer was produced for " & basename)
  withLock ids.lock:
    if basename in ids.known:
      return ids.known.getOrDefault(basename, fallback)
  ids.prefetch([basename])
  withLock ids.lock:
    result = ids.known.getOrDefault(basename, fallback)

# The owner's spellings: the same procs, through the owner's ref.

proc storeQueries*(ids: NixStoreIdentities): int = ids.view.storeQueries

proc nixStarts*(ids: NixStoreIdentities): int = ids.view.nixStarts

proc noteRealisedOutput*(ids: NixStoreIdentities; basename, narHash: string):
    NixStoreQuery {.raises: [].} =
  ids.view.noteRealisedOutput(basename, narHash)

proc prefetch*(ids: NixStoreIdentities;
               basenames: openArray[string]) {.raises: [].} =
  ids.view.prefetch(basenames)

proc identityOf*(ids: NixStoreIdentities;
                 basename: string): NixStoreQuery {.raises: [].} =
  ids.view.identityOf(basename)
