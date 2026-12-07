## The managed-hook contract tokens earlier reprobuild releases generated, and
## the rules their records obey.
##
## Re-anchoring a hook is explicit; migrating a body an earlier release wrote
## is not (``docs/user-guide/workspace-locking.md``). A managed hook body
## demands a contract token (``reprobuild.managed-hook.v1.<hook>.<16 hex>``):
## a digest of the body the
## writing build generates, rendered with its machine-local site empty, so one
## release yields one token per hook on every machine. Plain ``repro hooks
## ensure`` never replaces a body whose token this build does not generate,
## because a different build is not known to be an older one -- unless the
## token is one an earlier RELEASE generated. Those tokens are recorded here,
## one release at a time, by the release step
## (``scripts/release/managed_hook_release_records.sh record``), which runs
## the releasing tree's own code; ``... check`` rebuilds every record from its
## tag. Nobody types a token.
##
## The record format is one line per (release, hook):
##
##   v0.2.38 reprobuild.managed-hook.v1.pre-push.5d87aed3e3b9c464
##
## Blank lines and lines starting with ``#`` are ignored. The hook is the
## token's middle segment.
##
## This module is pure (no I/O, no imports of the CLI) so the rules can run in
## three places with one definition: at compile time, where the records are
## compiled into a build and a violation fails the build; in the release
## step's validator, which refuses to append a record that breaks them; and in
## the unit test.

import std/[algorithm, strutils, tables]

const ManagedHookTokenPrefix* = "reprobuild.managed-hook.v1."
  ## Kept equal to ``ManagedHookContractPrefix & "."`` in
  ## ``repro_cli_support``; restated so this module imports nothing of it.

type
  ReleaseContractRecord* = object
    release*: string   ## the release tag, ``v<major>.<minor>.<patch>``
    hook*: string      ## the managed hook, read from the token
    contract*: string  ## the token that release generates for ``hook``

  KnownOlderRelease* = object
    ## The releases that generated one token. By the "a superseded token
    ## never returns" rule they are consecutive releases, so the first and
    ## last name all of them.
    first*: string
    last*: string

proc releaseVersion*(tag: string): seq[int] =
  ## ``v0.2.38`` -> ``@[0, 2, 38]``; empty when ``tag`` is not a release tag.
  if tag.len < 2 or tag[0] != 'v':
    return
  for part in tag[1 .. ^1].split('.'):
    if part.len == 0 or not part.allCharsInSet(Digits) or part.len > 9:
      return @[]
    result.add(parseInt(part))
  if result.len != 3:
    result = @[]

proc cmpRelease*(a, b: string): int =
  ## Version order of two release tags (a non-release tag sorts first).
  let va = releaseVersion(a)
  let vb = releaseVersion(b)
  for i in 0 ..< min(va.len, vb.len):
    if va[i] != vb[i]:
      return cmp(va[i], vb[i])
  cmp(va.len, vb.len)

proc hookOfToken*(token: string): string =
  ## The hook a token names, or "" when it is not a well-formed token: the
  ## namespace, a hook name, and a 16-hex digest.
  if not token.startsWith(ManagedHookTokenPrefix):
    return ""
  let rest = token[ManagedHookTokenPrefix.len .. ^1]
  let dot = rest.rfind('.')
  if dot <= 0:
    return ""
  let digest = rest[dot + 1 .. ^1]
  if digest.len != 16 or not digest.allCharsInSet(HexDigits):
    return ""
  rest[0 ..< dot]

proc parseReleaseContractRecords*(text: string):
    tuple[records: seq[ReleaseContractRecord]; errors: seq[string]] =
  ## Every record line of ``text``; a malformed line is an error, never
  ## skipped, because a skipped line is a release this build would not know.
  var lineNo = 0
  for raw in text.splitLines():
    inc lineNo
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    let fields = line.splitWhitespace()
    if fields.len != 2:
      result.errors.add("line " & $lineNo & ": expected '<release> <token>', got '" &
        line & "'")
      continue
    if releaseVersion(fields[0]).len == 0:
      result.errors.add("line " & $lineNo & ": '" & fields[0] &
        "' is not a release tag (v<major>.<minor>.<patch>)")
      continue
    let hook = hookOfToken(fields[1])
    if hook.len == 0:
      result.errors.add("line " & $lineNo & ": '" & fields[1] &
        "' is not a managed-hook contract token")
      continue
    result.records.add(ReleaseContractRecord(release: fields[0], hook: hook,
      contract: fields[1]))

proc releaseContractRecordViolations*(records: seq[ReleaseContractRecord]):
    seq[string] =
  ## The rules a set of records must satisfy:
  ##
  ## * one token per (release, hook): a release generates exactly one body
  ##   per hook;
  ## * a superseded token never returns. Walking the releases in version
  ##   order, once a hook's token has been replaced by another, no later
  ##   release may generate it again. Otherwise a body demanding it could have
  ##   been written by the newer release too, and migrating that body would
  ##   move it backwards.
  var seen = initTable[(string, string), string]()
  for r in records:
    let key = (r.release, r.hook)
    if key in seen:
      if seen[key] != r.contract:
        result.add(r.release & " records two tokens for " & r.hook & ": " &
          seen[key] & " and " & r.contract)
      else:
        result.add(r.release & " records " & r.contract & " twice")
    else:
      seen[key] = r.contract
  var byHook = initTable[string, seq[ReleaseContractRecord]]()
  for r in records:
    byHook.mgetOrPut(r.hook, @[]).add(r)
  var hooks: seq[string]
  for hook in byHook.keys:
    hooks.add(hook)
  hooks.sort()
  for hook in hooks:
    var ordered = byHook[hook]
    ordered.sort(proc (a, b: ReleaseContractRecord): int =
      cmpRelease(a.release, b.release))
    # token -> the last release that generated it, for every token that has
    # since been replaced.
    var superseded = initTable[string, string]()
    var current = ""
    var currentLast = ""
    for r in ordered:
      if r.contract == current:
        currentLast = r.release
        continue
      if r.contract in superseded:
        result.add(r.release & " generates " & r.contract & " for " & hook &
          ", which " & superseded[r.contract] &
          " generated and a later release replaced: a superseded token " &
          "never returns")
      if current.len > 0:
        superseded[current] = currentLast
      current = r.contract
      currentLast = r.release

proc knownOlderReleases*(records: seq[ReleaseContractRecord]):
    Table[string, KnownOlderRelease] =
  ## token -> the first and last release that generated it.
  for r in records:
    if r.contract in result:
      var span = result[r.contract]
      if cmpRelease(r.release, span.first) < 0: span.first = r.release
      if cmpRelease(r.release, span.last) > 0: span.last = r.release
      result[r.contract] = span
    else:
      result[r.contract] = KnownOlderRelease(first: r.release, last: r.release)

proc newestReleaseContracts*(records: seq[ReleaseContractRecord]):
    Table[string, string] =
  ## hook -> the token the newest recorded release generates for it.
  var newest = initTable[string, string]()  # hook -> release
  for r in records:
    if r.hook notin newest or cmpRelease(r.release, newest[r.hook]) > 0:
      newest[r.hook] = r.release
      result[r.hook] = r.contract

proc describeReleaseSpan*(span: KnownOlderRelease): string =
  ## ``reprobuild v0.2.10`` or ``reprobuild v0.2.10 through v0.2.17``.
  if span.first == span.last: "reprobuild " & span.first
  else: "reprobuild " & span.first & " through " & span.last
