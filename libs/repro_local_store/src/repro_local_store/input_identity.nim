## The ONE identity function of an observed input, shared by every verifier
## walk: the local action cache (`repro_local_store.refreshedInputs`), the
## portable memo (`portable_memo.currentIdentity`, and the recorder in
## `portable_fingerprint.computePortableFingerprint`) and the two-phase peer
## cache (`two_phase.observedIdentity`).
##
## Spec: Edge-Derived-Identities.md §3.5, owner decision 2026-10-27 (§10
## decision 12): "There MUST be exactly one function that maps (a resolved
## path, the kind of observation) to an identity, covering a regular file's
## content; the entry kind, including a symbolic link as such, a dangling
## link, a directory, a special file and absence; the executable bit; a
## directory's membership. All three walks MUST call it. The local walk may
## keep XXH3 as the content digest and the others BLAKE3-256, as a parameter
## of that function, but the kind, link, mode and absence rules are the
## function's, not the caller's." The differential test
## `libs/repro_peer_cache/tests/t_verifier_walks_agree.nim` runs the three
## walks over one corpus and requires one verdict per case.
##
## What a caller supplies, and nothing else:
##   * the CONTENT DIGEST of a regular file (`ContentDigestFn`): XXH3 locally,
##     BLAKE3-256 under the published-digest domain portably;
##   * how a link's TARGET TEXT is rendered (`TargetRenderFn`): verbatim
##     locally; logicalized by the roots portably, so an absolute target
##     inside a checkout reads the same on every checkout.
##
## THE IDENTITY TEXT. One grammar for every walk (the portable record codec,
## `rbpm-v5`, parses exactly these; agreed with its owner 2026-11-29, the
## probe of an executable file, `exec`, added with `rbpm-v4`, and what a
## probed link lands on added with `rbpm-v5`):
##
##   READ    absent | directory | special | unreadable
##           | file:<digest> | exec:<digest>
##           | symlink:<len>:<target>=><resolved>
##   PROBE   absent | file | exec | directory | special
##           | symlink:<len>:<target>=><landed>
##
## where `<resolved>` is the READ identity of what the link resolves to
## (`file:`, `exec:`, `directory`, `special` or `unreadable`), `<landed>` is
## the PROBE identity of what it resolves to (`file`, `exec`, `directory`
## or `special`), and either is `unresolved:<reason>` when the link does not
## resolve (`absent`, `loop`, `denied` or `errno-<n>`; see
## `EntryFacts.unresolvedReason`). `<len>` is the byte length of the
## rendered target, so no target text can forge a field boundary. A probe
## never binds bytes: it observed what stands at the path, and behind a
## link, what the link lands on. A probe of a regular file states its
## executable bit (`exec` when set, `file` when clear): a tool that tests a
## path for execute permission, as a compiler driver searching for a helper
## program does, branches on the bit without reading the file, and follows
## a link to do it.
##
## The rules this owns, each of which used to be spelled by each walk:
##   * a symbolic link is identified AS a link, by its target text, and a
##     read through it also binds what it resolves to. Retargeting a link at
##     equal bytes, replacing it by a regular file with the target's bytes,
##     and retargeting a dangling link are all changes;
##   * the executable bit is the owner's execute permission (`S_IXUSR`, the
##     bit git records as `100755`) of the resolved regular file. Windows has
##     no such bit, and states false for every file;
##   * a device, FIFO or socket is `special` and is never opened: opening a
##     FIFO for reading waits for a writer that may never come;
##   * membership is the listing `membershipEntries` returns.

import std/[algorithm, os, strutils]

from repro_core/link_target import readSymlinkTarget
from repro_core/paths import extendedPath
import ./pattern_scoped_enumeration

when defined(posix):
  from std/posix import nil

type
  EntryKind* = enum
    ## What stands at a path. `ekSymlink` only for the entry AT the path,
    ## never for what a link resolves to.
    ekAbsent = "absent"
    ekFile = "file"
    ekDirectory = "directory"
    ekSymlink = "symlink"
    ekSpecial = "special"

  EntryFacts* = object
    ## Everything the identity rules need from the filesystem: one `lstat`,
    ## plus a `readlink` and a `stat` when the path is a link.
    kind*: EntryKind
      ## The entry at the path itself, not following a link.
    linkTarget*: string
      ## The link's target text, verbatim; set only when `kind == ekSymlink`.
    resolved*: EntryKind
      ## What the path resolves to, following links: equal to `kind` for a
      ## path that is not a link, `ekAbsent` for a link that does not
      ## resolve. Never `ekSymlink`.
    unresolvedReason*: string
      ## For a link that does not resolve, why: `absent` (`ENOENT` /
      ## `ENOTDIR`), `loop` (`ELOOP`), `denied` (`EACCES`) or `errno-<n>`.
      ## A loop that becomes a dangling chain changes what `open` returns
      ## to the action, so the reason is part of the identity. Deliberately
      ## not the whole resolution chain: an intermediate hop the action
      ## inspected itself is recorded by the monitor as an input of its own.
    executable*: bool
      ## The resolved regular file's owner execute bit; false otherwise.

  ContentDigestFn* = proc (path: string): string {.closure, gcsafe.}
    ## The content digest of the regular file at `path`, as lowercase text,
    ## or "" when its bytes cannot be read.

  TargetRenderFn* = proc (target: string): string {.closure, gcsafe.}
    ## How a link's target text is written into an identity.

  MemberKind* = enum
    ## The kind of one directory member, as one `readdir` sweep reports it.
    mkFile = "file"
    mkDirectory = "directory"
    mkLinkToFile = "link-to-file"
    mkLinkToDirectory = "link-to-directory"

  Member* = tuple[name: string, kind: MemberKind]

const
  IdAbsent* = "absent"
    ## A read or probe of a path at which nothing stands.
  IdDirectory* = "directory"
    ## A read of a directory (its membership is an enumeration's identity).
  IdSpecial* = "special"
    ## A read of a device, FIFO or socket: never opened.
  IdUnreadable* = "unreadable"
    ## A read of a regular file whose bytes cannot be read. No published
    ## record may carry it (the publication rule refuses such an input), and
    ## locally it is an input with no content identity.
  IdSymlinkPrefix* = "symlink:"
  IdResolvedSeparator* = "=>"
  IdUnresolvedPrefix* = "unresolved:"
    ## After `=>` on a READ or a PROBE of a link that does not resolve,
    ## followed by `EntryFacts.unresolvedReason`.

when defined(posix):
  proc classify(mode: posix.Mode): EntryKind =
    if posix.S_ISREG(mode): ekFile
    elif posix.S_ISDIR(mode): ekDirectory
    else: ekSpecial

proc entryFactsAt*(path: string): EntryFacts =
  ## The facts of the entry at `path` (see `EntryFacts`). Never raises: a
  ## path that cannot be examined at all is absent, and a link whose target
  ## text cannot be read has the empty target.
  let p = extendedPath(path)
  when defined(posix):
    var st: posix.Stat
    if posix.lstat(p.cstring, st) != 0:
      return EntryFacts(kind: ekAbsent, resolved: ekAbsent)
    if posix.S_ISLNK(st.st_mode):
      result.kind = ekSymlink
      try:
        result.linkTarget = readSymlinkTarget(p)
      except OSError:
        result.linkTarget = ""
      var target: posix.Stat
      if posix.stat(p.cstring, target) != 0:
        let err = posix.errno
        result.resolved = ekAbsent
        result.unresolvedReason =
          if err == posix.ENOENT or err == posix.ENOTDIR: "absent"
          elif err == posix.ELOOP: "loop"
          elif err == posix.EACCES: "denied"
          else: "errno-" & $err
      else:
        result.resolved = classify(target.st_mode)
        result.executable = result.resolved == ekFile and
          (int(target.st_mode) and 0o100) != 0
    else:
      result.kind = classify(st.st_mode)
      result.resolved = result.kind
      result.executable = result.kind == ekFile and
        (int(st.st_mode) and 0o100) != 0
  else:
    # Windows: a symbolic link or junction is a reparse point that
    # `symlinkExists` reports without following it. No special files and no
    # executable bit exist here.
    if symlinkExists(p):
      result.kind = ekSymlink
      try:
        result.linkTarget = readSymlinkTarget(p)
      except OSError:
        result.linkTarget = ""
      # What it resolves to, FOLLOWING it: `dirExists`/`fileExists` ask
      # `GetFileAttributesW`, which reports the reparse point itself, so a
      # dangling file link read as a file and a dangling directory link or
      # junction as a directory (found by the independent review of M17
      # deliverables 7/8). `getFileInfo(followSymlink = true)` opens the
      # target; failing to is "does not resolve". Unverified on a Windows
      # host by its author.
      try:
        let info = getFileInfo(p, followSymlink = true)
        result.resolved =
          case info.kind
          of pcDir, pcLinkToDir: ekDirectory
          of pcFile, pcLinkToFile: ekFile
      except OSError:
        result.resolved = ekAbsent
        result.unresolvedReason = "absent"
    elif dirExists(p):
      result.kind = ekDirectory
      result.resolved = ekDirectory
    elif fileExists(p):
      result.kind = ekFile
      result.resolved = ekFile
    else:
      result.kind = ekAbsent
      result.resolved = ekAbsent

func framedTarget*(rendered: string): string =
  ## `<len>:<target>`: the byte length first, so no target text can forge
  ## the `=>` that follows it.
  $rendered.len & ":" & rendered

func fileIdentityText*(digest: string; executable: bool): string =
  ## A read of a regular file: `file:<digest>`, `exec:<digest>`, or
  ## `unreadable` when there is no digest.
  if digest.len == 0: IdUnreadable
  elif executable: "exec:" & digest
  else: "file:" & digest

proc resolvedReadText(path: string; facts: EntryFacts;
                      digest: ContentDigestFn): string =
  case facts.resolved
  of ekFile: fileIdentityText(digest(path), facts.executable)
  of ekDirectory: IdDirectory
  of ekSpecial: IdSpecial
  of ekAbsent, ekSymlink: IdAbsent

proc renderedTarget(facts: EntryFacts; render: TargetRenderFn): string =
  if render == nil: facts.linkTarget else: render(facts.linkTarget)

proc readIdentityOf*(path: string; facts: EntryFacts;
                     digest: ContentDigestFn;
                     render: TargetRenderFn = nil): string =
  ## The identity of an observed READ of `path`, whose facts the caller has
  ## already taken (`entryFactsAt`).
  if facts.kind == ekSymlink:
    result = IdSymlinkPrefix & framedTarget(renderedTarget(facts, render)) &
      IdResolvedSeparator
    if facts.resolved == ekAbsent:
      result.add(IdUnresolvedPrefix & facts.unresolvedReason)
    else:
      result.add(resolvedReadText(path, facts, digest))
  else:
    result = resolvedReadText(path, facts, digest)

proc readIdentityOf*(path: string; digest: ContentDigestFn;
                     render: TargetRenderFn = nil): string =
  ## The identity of an observed READ of `path`, the same on the recording
  ## side and the lookup side of every walk.
  readIdentityOf(path, entryFactsAt(path), digest, render)

func probeKindText(kind: EntryKind; executable: bool): string =
  ## What a probe found at a path that is not a link.
  case kind
  of ekAbsent, ekSymlink: IdAbsent
  of ekFile: (if executable: "exec" else: "file")
  of ekDirectory: IdDirectory
  of ekSpecial: IdSpecial

func probeIdentityText*(facts: EntryFacts; renderedTarget: string): string =
  ## A probe of a link states the link (its target text) and, after `=>`,
  ## what it lands on: the kind, and for a regular file its executable bit,
  ## never its bytes; or `unresolved:<reason>` when it does not resolve. A
  ## tool that tests a path for execute permission follows the link, so a
  ## helper reached through one branches on its target's bit.
  case facts.kind
  of ekSymlink:
    IdSymlinkPrefix & framedTarget(renderedTarget) & IdResolvedSeparator &
      (if facts.resolved == ekAbsent:
         IdUnresolvedPrefix & facts.unresolvedReason
       else: probeKindText(facts.resolved, facts.executable))
  else: probeKindText(facts.kind, facts.executable)

proc probeIdentityOf*(path: string; render: TargetRenderFn = nil): string =
  ## The identity of an observed PROBE of `path`: the kind of what stands
  ## there, and for a link its target text and what it lands on.
  let facts = entryFactsAt(path)
  probeIdentityText(facts, renderedTarget(facts, render))

func membershipName*(member: Member): string =
  ## How a member enters a membership identity: its name, suffixed `/` when
  ## it is a directory or a link to one. THE membership rule of every walk.
  ##
  ## Whether a non-directory member is a file or a link to one is NOT part of
  ## membership: an enumeration observes which entries exist (and which can
  ## be descended into), and a member the action went on to read or probe is
  ## an input of its own, identified as a link there. It is also all that a
  ## produced tree's manifest and the engine's graph view can state for a
  ## directory that does not exist yet (`portable_fingerprint.childNames`),
  ## so a finer rule would make a predicted membership disagree with the one
  ## read from disk.
  case member.kind
  of mkDirectory, mkLinkToDirectory: member.name & "/"
  of mkFile, mkLinkToFile: member.name

proc membershipEntries*(dir: string; ok: var bool;
                        walked: var int64): seq[Member] =
  ## The members of the directory at `dir` (a PATTERN-SCOPED name,
  ## `patternScopedEnumerationPath`, lists only the entries of its directory
  ## that may match its pattern), sorted by name; `ok` is false when it
  ## cannot be listed, which no walk may confuse with an empty listing
  ## (`checkDir = true`: at Nim's default an `opendir` failure yields zero
  ## entries and raises nothing). `walked` counts every entry read, the
  ## pattern-filtered ones included, because that is the work done.
  ## Names only, with each member's kind from the one `readdir` sweep: an
  ## enumeration observes WHICH entries exist, and reads of them are inputs
  ## of their own.
  let (base, pattern) = splitPatternScopedEnumeration(dir)
  ok = true
  walked = 0
  try:
    for kind, entry in walkDir(extendedPath(base), relative = true,
        checkDir = true):
      inc walked
      if pattern.len > 0 and not globComponentMatches(pattern, entry):
        continue
      let member =
        case kind
        of pcFile: mkFile
        of pcDir: mkDirectory
        of pcLinkToFile: mkLinkToFile
        of pcLinkToDir: mkLinkToDirectory
      result.add((name: entry.replace('\\', '/'), kind: member))
  except OSError, IOError:
    ok = false
    return @[]
  result.sort(proc (a, b: Member): int = cmp(a.name, b.name))

proc membershipNames*(dir: string; ok: var bool): seq[string] =
  ## `membershipEntries` written by `membershipName`, sorted.
  var walked = 0'i64
  for member in membershipEntries(dir, ok, walked):
    result.add(membershipName(member))
  result.sort()
