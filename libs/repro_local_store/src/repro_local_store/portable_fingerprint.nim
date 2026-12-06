## Portable fingerprints — Cache-Scope Phase 3, P3.1.
##
## The action cache's local strong fingerprint (`strongIdentityPayload` in
## `repro_local_store.nim`) is deliberately a LOCAL identity: it hashes each
## observed input's absolute host path byte-for-byte and identifies content by
## mtime (`ffpTimestamp`) or a 64-bit xxh3 local hash. That is exactly right for
## local incrementality and exactly wrong for sharing a result with another
## host, whose checkout lives somewhere else and whose files have other mtimes.
##
## This module computes the PORTABLE identity the specs call for, alongside
## the local one and without touching it:
##
## * Hermetic-Builds-And-Path-Independence.md, Goal B ("cache-key path
##   independence") and "Logical Paths Versus Physical Paths": an observed
##   path is rewritten against the logical root it lives under — the
##   project/recipe root, the workspace, the tool store, a fetched-source
##   root — so two checkouts at different absolute paths agree.
## * Caching-Architecture.md: "portable cache identities and remote
##   substitutes require content-addressed verification" — every input is
##   identified by a BLAKE3-256 content digest (reads), its existence
##   (probes) or a membership digest (enumerations); never an mtime.
## * Filesystem-Policy-And-Observed-Inputs.md, read-only / writable /
##   UNTRACKED roots (BuildXL's mounts): an access under an untracked root
##   (host system directories) does not contribute; an access under NO known
##   root makes the action not portable — it may still cache locally, but a
##   result whose inputs cannot be named portably must not be shared.
##
## BuildXL's model, which the specs follow: the weak fingerprint is the
## action's static description; the strong fingerprint adds the observed
## inputs' content. Both are computed here over LOGICAL paths.
##
## Campaign M17 chunk 2 (the published-trace record `rbpm-v2`,
## Edge-Derived-Identities.md §3.1 and §3.3): every content, membership and
## environment digest is BLAKE3-256 under ONE dedicated domain
## (`PublishedDigestDomain`); an input's identity states what stands at its
## path (`InputEntryKind`) and, for a file, its executable bit (`file:<hex>`
## / `exec:<hex>`), and a probe's identity is the kind it found, not just
## "present"; every input carries its ROLE, declared or observed. These are
## THE identity functions of a published record: the two-phase peer cache
## uses them too (`two_phase.observedIdentity`). The local action cache keeps
## its own XXH3-64 identity, untouched.
##
## Pure over strings and the filesystem: the engine adapts its own action and
## evidence types to these procs, which keeps this module testable alone.

import std/[algorithm, json, options, os, strutils, tables]

from repro_core/link_target import readSymlinkTarget
from repro_core/paths import extendedPath
import ./pattern_scoped_enumeration
import ./nix_store_binding
import ./host_system_identity
export nix_store_binding, host_system_identity
import ./input_identity
export input_identity.TargetRenderFn
import ./receipt_codec
import ./prefix_location
from ./prefix_paths import prefixIdHex
when defined(posix):
  from std/posix import Stat, stat, S_ISREG
  from std/posix import nil

import blake3

type
  LogicalRootKind* = enum
    lrkTracked    ## Accesses contribute to the portable fingerprint.
    lrkUntracked  ## Accesses are deliberately ignored (host system dirs).

  StoreInputCheck* = enum
    ## How a regular file under a STORE root is identified.
    ## Realization writes the store root's physical path into what it
    ## realizes (the store-root toolchain's `PT_INTERP`), so a file's bytes
    ## differ between two store roots that hold the same realization.
    sicNotStore = "not-store"
      ## Not a store root: identified by its bytes, as every other root's
      ## file is. The zero value, so a root built without
      ## the field keeps that rule.
    sicReceipt = "receipt"
      ## A file under a receipted prefix
      ## (`<root>/<…>/prefixes/<package>/<leaf>/<rest>`) is identified by
      ## the receipt's realization hash and `<rest>`
      ## (`storePrefixReceiptDigest`); any other file by its bytes. The
      ## default of `REPRO_STORE_INPUT_CHECK`.
    sicChecksum = "checksum"
      ## The opt-in hardening: every file under the root by its live bytes,
      ## with the root's physical path replaced by its label
      ## (`storeRelocatedContentDigest`). Never trusts a receipt.

  LogicalRoot* = object
    label*: string
      ## Stable logical name, e.g. `project`, `workspace`, `toolstore`. Two
      ## hosts must assign the same label to the equivalent root.
    path*: string
      ## Absolute physical location on THIS host.
    kind*: LogicalRootKind
    storeInputCheck*: StoreInputCheck
      ## How a file under this root is identified when it is the reprobuild
      ## store root; `sicNotStore` for every other root. Only the read
      ## identity consults it (`readIdentity` over the roots), so the
      ## recorder, the lookup and the `cache` commands agree.
    credentials*: seq[string]
      ## Paths beneath this root, relative and `/`-separated, that hold a
      ## CREDENTIAL (Edge-Derived-Identities.md §3.2, the amendment
      ## "configuration roots", item 11: declared credential files, operator
      ## decision of 2026-12-05). A read or probe of one is identified by
      ## presence alone (`credentialIdentity`), never by its bytes, mode or a
      ## link's target, so no key holds a digest of a credential. Declared
      ## by path, never found by parsing a configuration. Empty for every
      ## root that declares none.

const StoreInputCheckEnvVar* = "REPRO_STORE_INPUT_CHECK"
  ## The setting that chooses between `sicReceipt` (default) and
  ## `sicChecksum` for the store root (`parseStoreInputCheck`).

proc parseStoreInputCheck*(value: string): StoreInputCheck =
  ## The value of `REPRO_STORE_INPUT_CHECK`: "" or `receipt` is the default
  ## `sicReceipt`, `checksum` the hardening `sicChecksum`. Any other value
  ## raises `ValueError` naming the accepted ones, never falls back: a
  ## hardening the caller asked for and did not get must not go unnoticed.
  case value.strip()
  of "", $sicReceipt: sicReceipt
  of $sicChecksum: sicChecksum
  else:
    raise newException(ValueError, StoreInputCheckEnvVar & "=" & value &
      " is not a store input check; use " & $sicReceipt & " (the default) " &
      "or " & $sicChecksum)

type
  LogicalPathKind* = enum
    lpkTracked
    lpkUntracked
    lpkOutside  ## Under no known root: cannot be named portably.

  LogicalPath* = object
    kind*: LogicalPathKind
    label*: string
    rel*: string  ## Root-relative, `/`-separated; "" for the root itself.

  PortableInputKind* = enum
    pikRead
    pikProbe
    pikEnumeration
    pikEnvironment
      ## An environment variable the action's processes READ (io-mon's
      ## `mrEnvRead`), keyed `env:<NAME>`, identified by its logicalized
      ## value — the portable half of the local fingerprint's observed
      ## environment. Appended last so older records decode unchanged.

  ObservedEnv* = object
    name*: string
    present*: bool
    value*: string

  InputRole* = enum
    ## Campaign M17 chunk 2 (Edge-Derived-Identities.md §3.1): whether an
    ## input is one the action DECLARED or one its execution was OBSERVED
    ## accessing. A published record keeps the two apart, so a consumer that
    ## misses can say which kind of input differed. `irObserved` is first so
    ## an input built without a role is an observed one, as every input was
    ## before the split.
    irObserved = "observed"
    irDeclared = "declared"
    irTool = "tool"
      ## The program the action executed (its `argv[0]`, resolved), bound by
      ## its identity as an input of its own, so that a record names the tool
      ## that made it even where no access of the tool's image was observed.
      ## At most one per record, and always a read.

  InputEntryKind* = enum
    ## What stands at an input's path, as a published record states it
    ## (Edge-Derived-Identities.md §2.1 / §3.1, "its kind (regular file,
    ## directory, symlink)"). Every access identity below is ONE of these plus,
    ## for a file, its executable bit and content digest; the record codec
    ## (`portable_memo.nim`, since `rbpm-v2`) carries them as separate fields.
    iekAbsent = "absent"
    iekFile = "file"
    iekDirectory = "directory"
    iekSymlink = "symlink"
      ## A symbolic link, identified as a link: its target text
      ## (`symlinkProbeIdentity`) and, for a read through it, what the read
      ## found (`symlinkReadIdentity`). The walks follow links and identify
      ## what they resolve to until they produce this kind.
    iekSpecial = "special"
      ## A device, FIFO or socket: something whose "content" is not a fixed
      ## byte string.
    iekValue = "value"
      ## An environment variable that is set (its identity is the digest of
      ## its logicalized value); an unset one is `iekAbsent`.
    iekNixStoreRoot = "nix-store-root"
      ## A Nix store path as a whole, named `nix-store:<basename>` and
      ## identified by its NAR hash (`nixStoreRootIdentity`): every read,
      ## probe and listing inside the path is this one input. Read access
      ## only, never executable.

  PortableInput* = object
    kind*: PortableInputKind
    path*: string    ## `<label>:<rel>`.
    digest*: string
      ## The input's IDENTITY TEXT: what stands at the path, its executable
      ## bit and its content / membership / value digest, in the one canonical
      ## spelling `readIdentity`, `probeIdentity`,
      ## `membershipHex` and `envIdentity` produce (e.g. `file:<hex>`, `exec:<hex>`,
      ## `directory`, `absent`). The strong fingerprint is computed over it, so
      ## a kind or executable-bit change moves the fingerprint exactly as a
      ## content change does.
    role*: InputRole

  TreeEntryKind* = enum
    tekFile
    tekDirectory
    tekLinkToFile
    tekLinkToDir

  TreeEntry* = object
    rel*: string            ## `/`-separated, relative to the tree root.
    kind*: TreeEntryKind
    identity*: string       ## A file's BLAKE3 digest, a link's target text.
    executable*: bool
      ## A file's executable bit (`executableBit`), part of the tree digest:
      ## a downstream read of the file is identified with it.

  PortableOutput* = object
    ## Cache-Scope P3.2: one output of an action, named portably. A file's
    ## `digest` is its BLAKE3 content digest; a directory's is a tree digest
    ## over its sorted (relative path, entry identity) pairs. This is what
    ## lets a DOWNSTREAM action's portable strong fingerprint be computed from
    ## an upstream memo record instead of an upstream file: a downstream read
    ## of `project:out/x` and this output are the same logical path.
    path*: string    ## `<label>:<rel>`.
    digest*: string
    directory*: bool
    executable*: bool
      ## A file output's executable bit: a downstream action that reads the
      ## output is identified with it (lookup without materialization takes
      ## the read's identity from this record), so it is part of the record.
    entries*: seq[TreeEntry]
      ## For a directory: every entry beneath it, sorted by `rel`. A
      ## downstream action that reads, probes or enumerates INSIDE the
      ## directory is identified from these without the bytes on disk — the
      ## role of BuildXL's opaque-directory content listing.

  PortableOutputs* = object
    portable*: bool
    reason*: string
    outputs*: seq[PortableOutput]

  PortableFingerprint* = object
    portable*: bool
    reason*: string
      ## Empty when portable; otherwise names the first physical path that
      ## could not be expressed against a logical root.
    weakHex*: string
    strongHex*: string
    inputs*: seq[PortableInput]

const
  WeakDomain = "reprobuild.portable.weak.v2"
  StrongDomain = "reprobuild.portable.strong.v2"
    ## v2 (campaign M17 chunk 2, `rbpm-v2`): each input's ROLE (declared or
    ## observed) is framed with it, and its identity text carries its entry
    ## kind and executable bit. A v1 strong fingerprint is never recomputed.
  PublishedDigestDomain* = "reprobuild.published-digest.v1"
    ## THE dedicated hash domain of every digest a published record carries
    ## for an input or output: file content, directory membership and
    ## environment values (Edge-Derived-Identities.md §3.3 and its rider of
    ## 2026-10-27; §10 decision 13). Defined here once; every published digest
    ## is BLAKE3-256 over `frame(PublishedDigestDomain) & frame(<purpose>)`
    ## followed by the payload (`publishedDigestHasher`). A digest of the same
    ## bytes without the domain, or under any other domain, is a different
    ## value and never verifies. The LOCAL hash (XXH3-64, `localHash`) is
    ## untouched: it stays the digest of local records and same-machine checks.
  NixStoreLabel* = "nix-store"
    ## The logical root of Nix store paths: an input `nix-store:<basename>`
    ## names one store path as a whole (`iekNixStoreRoot`).
  ProbeAbsent* = "absent"
    ## The identity of a PROBE whose target does not exist. A probe whose
    ## target exists is identified by the KIND it found (`probeIdentity`):
    ## `file` or `exec` (a regular file, by its executable bit, since
    ## `rbpm-v4`), `directory`, `special`, or a link with what it lands on
    ## (since `rbpm-v5`). (Until `rbpm-v2` every present target
    ## was `present`, so a file replaced by a directory at a probed path went
    ## unseen on the portable walk, while the local walk compared the kind.)

proc normalizeForCompare(path: string): string =
  ## Separator-normalized, and case-folded on Windows where the filesystem is
  ## case-insensitive, so `M:\m\dev` and `m:/m/dev/` compare equal.
  var p = path.replace('\\', '/')
  while p.len > 1 and p.endsWith("/"):
    p.setLen(p.len - 1)
  when defined(windows):
    p = p.toLowerAscii()
  p

proc sortedByLength(roots: openArray[LogicalRoot]): seq[LogicalRoot] =
  ## Longest root first, so a root nested inside another (a project inside a
  ## workspace, a tool store inside a project) wins.
  result = @roots
  result.sort(proc (a, b: LogicalRoot): int =
    cmp(normalizeForCompare(b.path).len, normalizeForCompare(a.path).len))

proc toLogicalPath*(roots: openArray[LogicalRoot]; physical: string):
    LogicalPath =
  ## Rewrite an absolute physical path against the longest matching root.
  ##
  ## LONGEST, which is what keeps a project under a system root tracked: a
  ## project at `/dev/shm/<name>` is a tracked root inside the untracked
  ## `/dev`, and its files take the project's label. The build engine's
  ## volatile-path fold keeps a path under `/dev` for the same reason, that it
  ## is under one of these declared roots (`actionVolatileScope`), so such an
  ## input is named in the portable key rather than left out as untracked.
  let target = normalizeForCompare(physical)
  let original = physical.replace('\\', '/')
  for root in sortedByLength(roots):
    let base = normalizeForCompare(root.path)
    if base.len == 0:
      continue
    if target == base or target.startsWith(base & "/"):
      let kind = if root.kind == lrkUntracked: lpkUntracked else: lpkTracked
      # Keep the ORIGINAL spelling of the relative part: case matters for
      # content on case-sensitive hosts and is merely cosmetic elsewhere.
      # Case folding preserves length and `target` differs from `original`
      # only by it (plus trailing-separator trimming at the END), so the
      # root prefix occupies the same `base.len` characters in both.
      let rel =
        if target == base: ""
        else: original[base.len + 1 .. ^1].strip(leading = false,
          chars = {'/'})
      return LogicalPath(kind: kind, label: root.label, rel: rel)
  LogicalPath(kind: lpkOutside, rel: original)

proc render(path: LogicalPath): string =
  path.label & ":" & path.rel

proc envInputKey*(name: string): string =
  ## `env:<NAME>`; upper-cased on Windows, where names are case-insensitive.
  when defined(windows): "env:" & name.toUpperAscii() else: "env:" & name

const AncestorPrefix* = "^"
  ## A logical path `^<label>:<rest>` names `<rest>` beneath ANY proper
  ## ancestor of root `<label>` — see `ancestorProbeKey`.

proc properAncestors(path: string): seq[string] =
  var current = path.replace('\\', '/')
  while current.len > 1 and current.endsWith("/"):
    current.setLen(current.len - 1)
  while true:
    let slash = current.rfind('/')
    if slash < 0:
      break
    let parent =
      if slash == 0: "/"
      elif slash == 2 and current.len > 1 and current[1] == ':':
        current[0 .. 2]   # a drive root: `M:/`
      else: current[0 ..< slash]
    if parent == current or parent.len == 0:
      break
    result.add(parent)
    if parent == "/" or (parent.len == 3 and parent[1] == ':'):
      break
    current = parent

proc ancestorProbeKey*(roots: openArray[LogicalRoot]; physical: string):
    string =
  ## For a PROBE of a path under no root but beneath a proper ancestor of
  ## a tracked root, the logical key `^<label>:<rest>`; otherwise "".
  ##
  ## Tools look for fixed names in every directory ABOVE the project: node
  ## and npm walk up for `node_modules` and `package.json` and put each
  ## ancestor's `node_modules/.bin` on PATH; a shell or node-gyp probes
  ## well-known install locations. What such a probe learns is whether
  ## `<rest>` exists somewhere up the tree — not at which absolute path,
  ## which is only where this host keeps the checkout. So the probe is
  ## keyed by `<rest>` relative to the ancestry, and its identity is
  ## `present` if `<rest>` exists beneath ANY proper ancestor of the root
  ## (`ancestorProbeIdentity`), computed the same way when recording and
  ## when looking up. That over-approximates what the tool saw, in the
  ## direction of a miss: a file anywhere up the tree on either host flips
  ## it. A read that found content is never keyed this way — content
  ## outside the roots stays non-portable; one that found nothing is an
  ## absent probe (`computePortableFingerprint`).
  let target = normalizeForCompare(physical)
  for root in sortedByLength(roots):
    if root.kind != lrkTracked:
      continue
    for ancestor in properAncestors(root.path):
      var base = normalizeForCompare(ancestor)
      if not base.endsWith("/"):
        base.add("/")
      if target.startsWith(base) and target.len > base.len:
        var rest = target[base.len .. ^1]
        return AncestorPrefix & root.label & ":" & rest
  ""

proc probeIdentity*(roots: openArray[LogicalRoot]; path: string): string

proc ancestorProbeIdentity*(roots: openArray[LogicalRoot]; key: string):
    string =
  ## The identity of an `^<label>:<rest>` key on THIS host: the probe
  ## identity (`probeIdentity`, the KIND found) of `<rest>` beneath the
  ## nearest proper ancestor of root `<label>` that has it, else "absent";
  ## "" when the key names no root here.
  if not key.startsWith(AncestorPrefix):
    return ""
  let colon = key.find(':')
  if colon < 0:
    return ""
  let label = key[AncestorPrefix.len ..< colon]
  let rest = key[colon + 1 .. ^1]
  for root in roots:
    if root.label == label and root.kind == lrkTracked:
      for ancestor in properAncestors(root.path):
        let candidate = ancestor.strip(leading = false, chars = {'/'}) & "/" &
          rest
        if fileExists(extendedPath(candidate)) or
            dirExists(extendedPath(candidate)):
          return probeIdentity(roots, candidate)
      return ProbeAbsent
  ""

proc logicalizeText*(roots: openArray[LogicalRoot]; text: string): string =
  ## Replace every occurrence of a tracked root's physical path inside an
  ## arbitrary string (an argv element, an environment value) with
  ## `${<label>}`. Longest root first; separators and (on Windows) case are
  ## normalized so `M:\m\dev\x` and `m:/m/dev/x` logicalize identically.
  result = text.replace('\\', '/')
  for root in sortedByLength(roots):
    # An untracked root is deliberately NOT a portable name: rewriting it
    # would make a value's identity depend on which untracked roots the
    # caller happened to pass.
    if root.kind != lrkTracked:
      continue
    let base = root.path.replace('\\', '/').strip(leading = false,
      chars = {'/'})
    if base.len == 0:
      continue
    let token = "${" & root.label & "}"
    when defined(windows):
      var i = 0
      var built = ""
      let lower = result.toLowerAscii()
      let needle = base.toLowerAscii()
      while i < result.len:
        let hit = lower.find(needle, i)
        if hit < 0:
          built.add(result[i .. ^1])
          break
        built.add(result[i ..< hit])
        built.add(token)
        i = hit + needle.len
      result = built
    else:
      result = result.replace(base, token)

proc frame(text: string): string =
  ## Length-prefixed so field boundaries cannot be forged by content.
  $text.len & ":" & text

type
  PublishedDigestPurpose* = enum
    ## What a published digest is OF. Framed after `PublishedDigestDomain`,
    ## so a membership digest can never equal a content digest of bytes that
    ## happen to spell the same names.
    pdpContent = "content"
    pdpMembership = "membership"
    pdpEnvironment = "environment"
    pdpNixStoreRoot = "nix-store-root"
      ## The NAR hash of a Nix store path, in SRI form, as the payload.
    pdpStorePrefixReceipt = "store-prefix-receipt"
      ## A file under a receipted prefix of the store root: the receipt's
      ## realization hash and the file's path in the prefix, each framed
      ## (`storePrefixReceiptDigest`).
    pdpStoreRelocatedContent = "store-relocated-content"
      ## A file under the store root under `sicChecksum`: its bytes with the
      ## root's physical path replaced by its label
      ## (`storeRelocatedContentDigest`).
    pdpStoreProvisionReceipt = "store-provision-receipt"
      ## A tarball provisioning receipt under the store root: its identity
      ## fields, without how this host obtained the archive
      ## (`storeProvisionReceiptDigest`).
    pdpCredentialPresence = "credential-presence"
      ## A declared credential file that is present, over an empty payload:
      ## one constant for every credential (`CredentialPresentDigest`).

proc publishedDigestHasher*(purpose: PublishedDigestPurpose): Blake3Hasher =
  ## A BLAKE3-256 hasher already fed the domain prefix of `purpose`; the
  ## caller streams the payload into it and finalizes. The one place the
  ## prefix is spelled (see `PublishedDigestDomain`).
  result = initHasher()
  result.update(frame(PublishedDigestDomain) & frame($purpose))

proc publishedDigestHex*(purpose: PublishedDigestPurpose;
                         payload: openArray[byte]): string =
  let hasher = publishedDigestHasher(purpose)
  defer: hasher.close()
  hasher.update(payload)
  hasher.finalize().toHex()

proc publishedDigestHex*(purpose: PublishedDigestPurpose;
                         payload: string): string =
  publishedDigestHex(purpose, payload.toOpenArrayByte(0, payload.high))

var publishedContentFileReads {.threadvar.}: CountTable[string]

proc publishedContentReadsOf*(path: string): int =
  ## How many times `fileContentHex` has read `path`'s bytes on this thread
  ## since `resetPublishedContentReads`: the measurement behind "one read for
  ## both digests" (`beginPublishedDigestCapture` in `repro_local_store`).
  publishedContentFileReads.getOrDefault(path)

proc resetPublishedContentReads*() =
  publishedContentFileReads = initCountTable[string]()

proc fileContentHex*(path: string): string =
  ## The published content digest of a file: BLAKE3-256 of its bytes under
  ## `PublishedDigestDomain` (purpose `content`), streamed. "" when it cannot
  ## be read, and for a FIFO: opening a FIFO for reading waits for a writer
  ## that may never come, so the open is non-blocking and a FIFO is
  ## identified as unreadable, the way a socket (which cannot be opened at
  ## all) always was. The store's recovery hashes trees it did not write
  ## (``storeTreeDigest``), where a planted FIFO must not hang it.
  publishedContentFileReads.inc(path)
  var f: File
  when defined(posix):
    let fd = posix.open(extendedPath(path).cstring,
      posix.O_RDONLY or posix.O_NONBLOCK or posix.O_CLOEXEC)
    if fd < 0:
      return ""
    var st: Stat
    if posix.fstat(fd, st) != 0 or posix.S_ISFIFO(st.st_mode):
      discard posix.close(fd)
      return ""
    if S_ISREG(st.st_mode):
      # ``O_NONBLOCK`` has no effect on a regular file's reads.
      if not open(f, FileHandle(fd), fmRead):
        discard posix.close(fd)
        return ""
    else:
      # A device keeps its blocking reads, as before.
      discard posix.close(fd)
      if not open(f, extendedPath(path), fmRead):
        return ""
  else:
    if not open(f, extendedPath(path), fmRead):
      return ""
  defer: close(f)
  let hasher = publishedDigestHasher(pdpContent)
  defer: hasher.close()
  var buf: array[65536, byte]
  while true:
    let n = readBytes(f, buf, 0, buf.len)
    if n <= 0:
      break
    hasher.update(buf.toOpenArray(0, n - 1))
  hasher.finalize().toHex()

proc membershipHexOfNames*(names: openArray[string]): string =
  ## Membership digest over child names already suffixed `/` for a
  ## directory (or a link to one). Order-insensitive. Under
  ## `PublishedDigestDomain`, purpose `membership`.
  var sorted = @names
  sorted.sort()
  publishedDigestHex(pdpMembership, sorted.join("\n"))

proc executableBit*(path: string): bool =
  ## The executable bit of the file at `path`, following a symbolic link: the
  ## shared identity function's rule (`input_identity.entryFactsAt`), the
  ## OWNER's execute permission (`S_IXUSR`). Always false on Windows, which
  ## has no such bit (a Windows record states false for every file, and a
  ## record from a host that set it does not verify there: a miss, never a
  ## wrong hit).
  entryFactsAt(path).executable

proc entryKindAt*(path: string): InputEntryKind =
  ## What `path` RESOLVES to, following a symbolic link (a dangling link is
  ## absent). This answers "is there a file to read here", which is what
  ## its callers ask; how a link itself is identified is
  ## `readIdentity`/`probeIdentity`'s, through the shared identity function.
  case entryFactsAt(path).resolved
  of ekAbsent, ekSymlink: iekAbsent
  of ekFile: iekFile
  of ekDirectory: iekDirectory
  of ekSpecial: iekSpecial

proc portableTargetRender*(roots: openArray[LogicalRoot]): TargetRenderFn =
  ## How a portable identity writes a symbolic link's target text: a
  ## relative target verbatim (`rel:<text>`), an absolute one under a
  ## tracked root by its logical path (`abs:<label>:<rel>`), so a link into
  ## the checkout reads the same on every checkout, and any other absolute
  ## target verbatim (`abs:<text>`), which binds this host's layout: a miss
  ## elsewhere, never a wrong hit. The tags keep a relative target that
  ## happens to spell `<label>:<rel>` apart from a logicalized one.
  let owned = @roots
  result = proc (target: string): string {.closure, gcsafe.} =
    if not isAbsolute(target):
      return "rel:" & target
    {.cast(gcsafe).}:
      let logical = toLogicalPath(owned, target)
      if logical.kind == lpkTracked:
        "abs:" & render(logical)
      else:
        "abs:" & target.replace('\\', '/')

const
  ReadOfAbsent* = "absent"
    ## The identity of a READ whose target does not exist.
  ReadOfDirectory* = "directory"
    ## The identity of a READ whose target is a directory.
  ReadOfSpecial* = "special"
    ## The identity of a READ whose target is a device, FIFO or socket.
  ReadOfUnreadable* = "unreadable"
    ## The identity of a READ of a regular file whose bytes cannot be read: a
    ## file with no content digest. No published record may carry one (the
    ## publication rule refuses a regular-file input without a digest).
  EnvUnset* = "unset"
    ## The identity of an observed environment variable that is not set.

func fileIdentity*(digest: string; executable: bool): string =
  ## The identity text of a READ of a regular file: its executable bit and
  ## its published content digest, `file:<hex>` or `exec:<hex>`.
  if digest.len == 0: ReadOfUnreadable
  elif executable: "exec:" & digest
  else: "file:" & digest

func probeIdentityOf*(kind: InputEntryKind; executable = false): string =
  ## The identity text of a PROBE that found `kind`; for a regular file, by
  ## its executable bit (`exec` or `file`).
  case kind
  of iekAbsent: ProbeAbsent
  of iekFile: (if executable: "exec" else: "file")
  of iekDirectory: "directory"
  of iekSymlink: "symlink"
  of iekSpecial: "special"
  of iekValue: "value"
  of iekNixStoreRoot: "nix-store-root"

const
  SymlinkPrefix* = "symlink:"
  ResolvedSeparator* = "=>"
  UnresolvedPrefix* = "unresolved:"
  NarPrefix* = "nar:"

func isUnresolvedReason*(reason: string): bool =
  ## `absent`, `loop`, `denied`, or `errno-<n>` with `n` a decimal number
  ## with no sign and no leading zero.
  if reason in ["absent", "loop", "denied"]:
    return true
  if not reason.startsWith("errno-"):
    return false
  let digits = reason["errno-".len .. ^1]
  if digits.len == 0 or digits.len > 9 or
      (digits.len > 1 and digits[0] == '0'):
    return false
  for ch in digits:
    if ch notin {'0' .. '9'}:
      return false
  true

func symlinkProbeIdentity*(target: string): string =
  ## The identity of a symbolic link as a link: `symlink:<len>:<target>`. The
  ## length frames the target, so a target that contains `:` or `=>` cannot
  ## be read as the rest of the identity. A read or a probe through the link
  ## adds `=>` and what it found there (`symlinkReadIdentity`,
  ## `symlinkLandedProbeIdentity`).
  SymlinkPrefix & $target.len & ":" & target

func symlinkLandedProbeIdentity*(target, landedProbeIdentity: string):
    string =
  ## The identity of a PROBE of a symbolic link: the link
  ## (`symlinkProbeIdentity`), then `=>` and the probe identity of what it
  ## lands on (`file`, `exec`, `directory` or `special`), or
  ## `unresolved:<reason>` when it does not resolve; `landedProbeIdentity`
  ## "" or `ProbeAbsent` is `unresolved:absent`. Never bytes: a probe saw
  ## what stands there. Binding the landing is what keeps a helper whose
  ## executable bit is set behind an unchanged link a change: a tool that
  ## tests a path for execute permission follows the link.
  result = symlinkProbeIdentity(target) & ResolvedSeparator
  if landedProbeIdentity.len == 0 or landedProbeIdentity == ProbeAbsent:
    result.add(UnresolvedPrefix & "absent")
  else:
    result.add(landedProbeIdentity)

func symlinkReadIdentity*(target, resolvedIdentity: string): string =
  ## The identity of a READ through a symbolic link: the link
  ## (`symlinkProbeIdentity`), then `=>` and what the read found behind it:
  ## the read identity of the resolved path (`file:<hex>`, `exec:<hex>`,
  ## `directory`, `special` or `unreadable`), or `unresolved:<reason>` when
  ## the link did not resolve. `resolvedIdentity` "" or `ReadOfAbsent` is
  ## `unresolved:absent`. Binding both is what makes a file changed behind an
  ## unchanged link a different input, as the local walk's link identity
  ## already is; binding the reason keeps a loop that becomes a dangling
  ## chain a change, as the local walk does.
  result = symlinkProbeIdentity(target) & ResolvedSeparator
  if resolvedIdentity.len == 0 or resolvedIdentity == ReadOfAbsent:
    result.add(UnresolvedPrefix & "absent")
  else:
    result.add(resolvedIdentity)

proc nixStoreRootIdentity*(narHash: string): string =
  ## The identity of a Nix store path as a whole: `nar:<hex>`, the published
  ## digest (purpose `nix-store-root`) of its NAR hash in SRI form.
  NarPrefix & publishedDigestHex(pdpNixStoreRoot, narHash)

proc publishedContentDigest(path: string): string {.gcsafe.} =
  {.cast(gcsafe).}:
    fileContentHex(path)

# --- the store root's files -------------------------------------------------
#
# Realization writes the store root's physical path into what it realizes
# (a relocated ELF's interpreter), so a file's bytes differ between two hosts
# whose store roots are at different paths. A file under a receipted prefix of
# the store root is therefore identified by the receipt, and under the
# hardening `sicChecksum` every file under the store root by its bytes with
# the root's physical path normalized. Both replace only the CONTENT
# digest: what stands at the path and its executable bit are stated as for any
# read, so the record codec is unchanged.

proc relativeUnder(physical, rootPath: string): Option[string] =
  ## `physical`'s `/`-separated path below `rootPath`, compared as
  ## `normalizeForCompare` does; `none` when it is not strictly below, or
  ## when any component of the relative part is empty, `.` or `..` (a path
  ## that is not resolved may climb out of the root it is spelled under).
  let p = normalizeForCompare(physical)
  let r = normalizeForCompare(rootPath)
  if r.len == 0 or p.len <= r.len or not p.startsWith(r):
    return none(string)
  var rel = ""
  if r.endsWith("/"):
    rel = physical.replace('\\', '/')[r.len .. ^1]
  elif p[r.len] != '/':
    return none(string)
  else:
    rel = physical.replace('\\', '/')[r.len + 1 .. ^1]
  for part in rel.split('/'):
    if part in ["", ".", ".."]:
      return none(string)
  some(rel)

proc resolvedRootPath(path: string): string =
  ## `path` with every symbolic link resolved (`realpath`), or "" when it
  ## cannot be resolved here. POSIX only: on Windows `expandFilename` does
  ## not resolve links, so a resolution there is never claimed (see
  ## `landedUnder`).
  when defined(posix):
    try:
      result = expandFilename(path)
    except OSError:
      result = ""
  else:
    result = ""

proc landedUnder(path, realRoot: string): Option[string] =
  ## Where a read of `path` lands, relative to the store root whose path with
  ## its links resolved is `realRoot`: `none` when it lands outside it or the
  ## landing cannot be established. The whole path is resolved, not only its
  ## last component: a link to a DIRECTORY inside a prefix
  ## (`<prefix>/etc/ssl/certs -> /etc/ssl/certs`) leads a read to a file the
  ## receipt does not cover, and must be identified where it lands.
  ##
  ## Windows: no resolution is claimed (`resolvedRootPath`). A path is taken
  ## as it is spelled only when no component from the root down is a link
  ## or junction; otherwise `none`, and the file is identified by its bytes.
  if realRoot.len == 0:
    return none(string)
  when defined(posix):
    let landed = resolvedRootPath(path)
    if landed.len == 0:
      return none(string)
    relativeUnder(landed, realRoot)
  else:
    let rel = relativeUnder(path, realRoot)
    if rel.isNone:
      return none(string)
    var at = realRoot
    for part in rel.get().split('/'):
      at = at / part
      if symlinkExists(extendedPath(at)):
        return none(string)
    rel

proc rootSpellings(root: LogicalRoot; realRoot: string): seq[string] =
  ## The spellings of the root a relocated file may carry: as declared and,
  ## when it differs, with its links resolved. Longest first, so a
  ## substitution never replaces a shorter spelling inside a longer one.
  result = @[root.path]
  if realRoot.len > 0 and
      normalizeForCompare(realRoot) != normalizeForCompare(root.path):
    result.add(realRoot)
  result.sort(proc (a, b: string): int = cmp(b.len, a.len))

proc storePrefixReceiptDigest*(rootPath, rel: string): Option[string] =
  ## The content digest of the store-root file at `<rootPath>/<rel>` under
  ## `sicReceipt`, or `none` when no receipt
  ## binds it.
  ##
  ## The first `prefixes` component of `rel` starts the prefix:
  ## `<…>/prefixes/<package>/<leaf>/<rest>`, `<rest>` not empty. The prefix
  ## directory's `.repro-receipt` must decode and name that directory
  ## (`prefixDirMatchesReceipt`: the leaf is its realization-hash name, or its
  ## legacy name at the path it records). The digest is the receipt's
  ## realization hash, in hex, and `<rest>`, each framed, under the purpose
  ## `store-prefix-receipt`. A missing, unreadable or foreign receipt, or a
  ## `rel` with an empty, `.` or `..` component, is `none`: the caller
  ## identifies the file by its bytes, which fails toward a miss.
  let parts = rel.split('/')
  for part in parts:
    if part in ["", ".", ".."]:
      return none(string)
  let first = parts.find("prefixes")
  if first < 0 or first + 3 >= parts.len:
    return none(string)
  let prefixDir = rootPath / parts[0 .. first + 2].join($DirSep)
  var receipt: RealizationReceipt
  try:
    receipt = readReceiptFile(prefixDir / ReceiptFileName)
  except CatchableError:
    return none(string)
  if not prefixDirMatchesReceipt(parts[first .. first + 2].join("/"),
                                 receipt):
    return none(string)
  some(publishedDigestHex(pdpStorePrefixReceipt,
    frame(prefixIdHex(receipt.realizationHash)) &
    frame(parts[first + 3 .. ^1].join("/"))))

const RelocatedRootToken = "\0repro-store-root:"
  ## What a root spelling is replaced with under `sicChecksum`, before the
  ## label. It starts with a single NUL; the file's own NULs are doubled
  ## before the substitution (`storeRelocatedContentDigest`), so a single
  ## NUL in the substituted stream comes only from this token and no bytes
  ## a file held can spell it.

proc storeRelocatedContentDigest*(path: string; spellings: openArray[string];
                                  label: string): string =
  ## The content digest of the store-root file at `path` under
  ## `sicChecksum`: BLAKE3-256, under the purpose
  ## `store-relocated-content`, of its bytes with every occurrence of each
  ## of the root's `spellings` that ends at a path boundary (followed by `/`
  ## or a NUL) replaced by a NUL-led token naming `label`, longest spelling
  ## first. A spelling that continues (`<root>2/…`) names another directory
  ## and is left alone. "" when the file cannot be read, as `fileContentHex`
  ## answers.
  ##
  ## One-to-one: every NUL of the file is doubled first, so the stream
  ## parses back unambiguously (a doubled NUL is the file's, a single one
  ## starts a token), and two files that differ in anything but where their
  ## root is never digest the same. Without it a file holding the token's
  ## bytes verbatim would equal one holding the root's path.
  ##
  ## The limit, measured: two copies agree only when
  ## the roots' paths have the same length, because a relocated ELF also
  ## records the length of the string it holds, and pads it.
  var bytes: string
  try:
    bytes = readFile(extendedPath(path))
  except IOError, OSError:
    return ""
  let token = RelocatedRootToken & label
  bytes = bytes.replace("\0", "\0\0")
  for spelling in spellings:
    if spelling.len > 0:
      bytes = bytes.replace(spelling & "/", token & "/").replace(
        spelling & "\0\0", token & "\0\0")
  publishedDigestHex(pdpStoreRelocatedContent, bytes)

const
  TarballProvisionReceiptSchema = "reprobuild.tarball-provision.v2"
    ## The schema a tarball provisioning edge writes into its receipt
    ## (`repro_tool_profiles`, `TarballProvisionEdgeSchema`, which owns the
    ## format; this module does not link it). A receipt of any other schema
    ## is identified by its bytes.
  TarballProvisionReceiptIdentityFields = ["schema", "digestAlgorithm",
    "digestValue", "packageSelector", "planIndex", "prefix", "executable"]
    ## The fields of that receipt that say WHAT was realized: the verified
    ## archive digest, the package and plan, and the store-relative prefix
    ## (named by its realization hash) and executable. A receipt that lacks
    ## one is not taken for this schema's.
  TarballProvisionReceiptHostFields = ["selectedUrl", "cacheHit"]
    ## The fields that say how THIS host obtained the archive: `selectedUrl`
    ## (a mirror, `cache` when the verified archive was already downloaded,
    ## `existing` for a reused prefix) and `cacheHit` (the prefix was
    ## reused). The archive is verified by its digest either way, so neither
    ## changes a byte of the prefix. These, and only these, are left out:
    ## every other field is bound, so a field a later writer adds is in the
    ## identity whether or not it bumps the schema (fail closed).

proc storeProvisionReceiptDigest*(path: string): Option[string] =
  ## The content digest of a tarball provisioning receipt at `path` under
  ## the store root: the published digest, under the purpose
  ## `store-provision-receipt`, of every field but the host's
  ## (`TarballProvisionReceiptHostFields`), in key order, each name and value
  ## framed.
  ## `none` for a file that is not such a receipt (not JSON, another schema,
  ## or missing a field): the caller identifies it by its bytes.
  ##
  ## A compile edge declares the receipt of the toolchain it runs, so its
  ## bytes are an input of the compile; with `cacheHit` and `selectedUrl` in
  ## them, a consumer that substituted the toolchain and a producer that
  ## downloaded it disagreed on every compile (measured on a producer and a
  ## consumer with separate stores, 2026-12-04).
  if not path.extractFilename.endsWith(".receipt"):
    return none(string)
  var node: JsonNode
  try:
    node = parseJson(readFile(extendedPath(path)))
  except CatchableError:
    return none(string)
  if node.kind != JObject or
      node{"schema"}.getStr() != TarballProvisionReceiptSchema:
    return none(string)
  for field in TarballProvisionReceiptIdentityFields:
    if not node.hasKey(field):
      return none(string)
  var keys: seq[string] = @[]
  for key in node.keys:
    if key notin TarballProvisionReceiptHostFields:
      keys.add(key)
  keys.sort()
  var payload = ""
  for key in keys:
    payload.add(frame(key) & frame($node[key]))
  some(publishedDigestHex(pdpStoreProvisionReceipt, payload))

proc storeAwareDigest(roots: openArray[LogicalRoot];
                      fallback: ContentDigestFn): ContentDigestFn =
  ## `fallback` (the plain content digest), except for a file whose read
  ## LANDS under a store root (`storeInputCheck` other than `sicNotStore`)
  ## that is also the longest root over the landing (a root nested inside
  ## the store root, such as an action cache there, keeps its own rule): the
  ## receipt digest or the relocated-content digest, per the root's
  ## setting. With no store root among `roots`, `fallback` itself.
  type StoreRoot = object
    root: LogicalRoot
    realRoot: string
    spellings: seq[string]
  var stores: seq[StoreRoot] = @[]
  for root in roots:
    if root.kind == lrkTracked and root.storeInputCheck != sicNotStore and
        root.path.len > 0:
      let real =
        when defined(posix): resolvedRootPath(root.path)
        else: root.path
      stores.add(StoreRoot(root: root, realRoot: real,
        spellings: rootSpellings(root, real)))
  if stores.len == 0:
    return fallback
  let allRoots = @roots
  result = proc (path: string): string {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      for store in stores:
        let rel = landedUnder(path, store.realRoot)
        if rel.isNone:
          continue
        # The longest root over the landing decides, as it names it. Asked
        # of both spellings (the resolved landing and the root's declared
        # spelling), because another root may be declared by either: any
        # OTHER root that names the landing takes it back to bytes. A
        # spelling under no root at all (a store root declared through a
        # link, its real path under none) does not.
        let landed = store.realRoot / rel.get()
        for spelled in [landed, store.root.path / rel.get()]:
          let named = toLogicalPath(allRoots, spelled)
          if named.kind != lpkOutside and named.label != store.root.label:
            return fallback(path)
        # A provisioning receipt is identified by what it says was
        # realized, under either setting: it holds no tool bytes.
        let provision = storeProvisionReceiptDigest(landed)
        if provision.isSome:
          return provision.get()
        case store.root.storeInputCheck
        of sicReceipt:
          let bound = storePrefixReceiptDigest(store.realRoot, rel.get())
          return (if bound.isSome: bound.get() else: fallback(path))
        of sicChecksum:
          return storeRelocatedContentDigest(landed, store.spellings,
            store.root.label)
        of sicNotStore:
          return fallback(path)
      fallback(path)

proc credentialPresentDigest*(): string =
  ## The published digest every present credential file is identified by:
  ## purpose `credential-presence` over an empty payload. A constant, so
  ## nothing about the credential's content reaches a key.
  publishedDigestHex(pdpCredentialPresence, "")

proc isDeclaredCredential*(roots: openArray[LogicalRoot];
                           path: string): bool =
  ## Whether `path`, named by the longest of `roots` over it, is one of the
  ## credential files that root declares (`LogicalRoot.credentials`). The
  ## path is compared as spelled, as every root names paths: the monitor
  ## reports the spelling the process used.
  let named = toLogicalPath(roots, path)
  if named.kind != lpkTracked:
    return false
  for root in roots:
    if root.label == named.label and root.kind == lrkTracked:
      for declared in root.credentials:
        if declared.replace('\\', '/').strip(chars = {'/'}) == named.rel:
          return true
  false

proc credentialIdentity*(path: string; probe = false): string =
  ## The identity of a READ (or, with `probe`, a PROBE) of a declared
  ## credential file: what kind of entry `path` resolves to, and nothing
  ## else (Edge-Derived-Identities.md §3.2, the amendment "configuration
  ## roots", item 11). A file, through a link or not, executable or not,
  ## is `file:<credentialPresentDigest>` for a read and `file` for a probe;
  ## a directory and a special file are what the shared identity function
  ## calls them; anything that does not resolve, a dangling link included,
  ## is absent. A link's target text is never part of it: a secrets
  ## manager's link names a per-user runtime directory.
  let facts = entryFactsAt(path)
  case facts.resolved
  of ekFile:
    if probe: "file" else: fileIdentityText(credentialPresentDigest(), false)
  of ekDirectory: IdDirectory
  of ekSpecial: IdSpecial
  of ekAbsent, ekSymlink: IdAbsent

proc readIdentity*(path: string; render: TargetRenderFn = nil): string =
  ## The identity of an observed READ of `path`, the same on the recording
  ## side and the lookup side: what stands there, and for a regular file its
  ## executable bit and published content digest (`fileIdentity`).
  ##
  ## Reads of files that do not exist are common, not exotic: node's module
  ## resolution tries to open `package.json` at every level it walks, and
  ## the monitor records each failed open as a read. The recorder used to
  ## identify such a read as "" (nothing could be hashed) while the lookup
  ## answered "cannot identify" -- so a path set holding even one of them
  ## could never be evaluated, on any host, the recording one included.
  ## gemini-cli's bundle step had 125.
  ##
  ## The rules are the shared identity function's (`input_identity`,
  ## Edge-Derived-Identities.md §3.5 decision 12): a symbolic link is
  ## identified as a link, by its target text rendered with `render`, plus
  ## what a read through it resolves to. The content digest is this
  ## module's published BLAKE3-256 (`fileContentHex`).
  readIdentityOf(path, publishedContentDigest, render)

proc readIdentity*(roots: openArray[LogicalRoot]; path: string): string =
  ## `readIdentity` with a link target written by `portableTargetRender`:
  ## what every portable record and its verifier use. A file under a store
  ## root among `roots` takes its content digest from `storeAwareDigest`
  ## (the receipt, or the relocated bytes).
  if isDeclaredCredential(roots, path):
    return credentialIdentity(path)
  readIdentityOf(path, storeAwareDigest(roots, publishedContentDigest),
    portableTargetRender(roots))

proc readIdentity*(roots: openArray[LogicalRoot]; path: string;
                   knownDigests: Table[string, string]): string =
  ## `readIdentity(roots, path)`, taking the published content digest of
  ## `path` from `knownDigests` when it holds one: the digest the local
  ## recorder computed over the bytes it read for the same execution
  ## (`repro_local_store.beginPublishedDigestCapture`, one read for both
  ## digests). The kind, link and mode rules are the shared identity
  ## function's either way; only where the content digest comes from
  ## differs, and a path the capture does not hold is read as before. A file
  ## under a store root is identified by `storeAwareDigest` before any
  ## capture is consulted: its captured digest is of this host's relocated
  ## bytes.
  if isDeclaredCredential(roots, path):
    return credentialIdentity(path)
  let captured = knownDigests
  let digest = proc (p: string): string {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      if captured.hasKey(p): captured.getOrDefault(p)
      else: fileContentHex(p)
  readIdentityOf(path, storeAwareDigest(roots, digest),
    portableTargetRender(roots))

proc probeIdentity*(path: string; render: TargetRenderFn = nil): string =
  ## The identity of an observed PROBE of `path`: the kind it finds, and for
  ## a symbolic link its target text (`input_identity.probeIdentityOf`).
  probeIdentityOf(path, render)

proc probeIdentity*(roots: openArray[LogicalRoot]; path: string): string =
  ## `probeIdentity` with link targets written by `portableTargetRender`; a
  ## declared credential by presence alone (`credentialIdentity`).
  if isDeclaredCredential(roots, path):
    return credentialIdentity(path, probe = true)
  probeIdentity(path, portableTargetRender(roots))

func namesMatchingScope*(names: openArray[string];
                         pattern: string): seq[string] =
  ## The membership names (each suffixed `/` for a directory, as
  ## `membershipHexOfNames` takes them) whose entry may match `pattern`, or
  ## all of them for an empty pattern. One filter for the listing read from
  ## disk and for the one a graph view predicts, so the two agree.
  for name in names:
    let bare =
      if name.len > 1 and name.endsWith("/"): name[0 ..< name.len - 1]
      else: name
    if pattern.len == 0 or globComponentMatches(pattern, bare):
      result.add(name)

proc membershipHex*(dir: string): string =
  ## Membership digest of a directory: the sorted child names, each suffixed
  ## `/` for a directory. Names only — an enumeration observes WHICH entries
  ## exist, not their content (reads of those entries are separate inputs).
  ## A PATTERN-SCOPED name (`patternScopedEnumerationPath`) digests only the
  ## entries of its directory that may match its pattern.
  ##
  ## The listing is the shared identity function's (`input_identity.
  ## membershipNames`), the one the local walk digests too. "" when the
  ## directory cannot be listed: it used to be listed with Nim's default
  ## `checkDir = false`, under which an unlistable directory has the digest
  ## of an EMPTY one -- a hit for a record made while it was empty.
  var ok = true
  let names = membershipNames(dir, ok)
  if not ok:
    return ""
  membershipHexOfNames(names)

proc envIdentity*(roots: openArray[LogicalRoot]; present: bool;
                  value: string): string =
  ## The identity of an observed environment variable: "unset", or the
  ## published digest (purpose `environment`) of its value with every tracked
  ## root's path logicalized — so a value naming a path inside the project is
  ## the same on every checkout, and one naming a host path (a PATH entry in a
  ## home directory) is not.
  if not present:
    return EnvUnset
  publishedDigestHex(pdpEnvironment, logicalizeText(roots, value))

# --- identity text <-> (entry kind, executable bit, digest) -----------------

type
  IdentityParts* = object
    ## An identity text taken apart, as the `rbpm-v3` record carries it.
    entryKind*: InputEntryKind
    executable*: bool
      ## A file's executable bit; for a read through a link, the bit of the
      ## file it resolved to.
    digest*: string
      ## The content, membership, value or NAR digest; for a read through a
      ## link, the content digest of the file it resolved to.
    linkTarget*: string
      ## A symbolic link's target text; set only for `iekSymlink`.
    resolvedKind*: InputEntryKind
      ## What a READ or a PROBE through a symbolic link found: `iekFile`,
      ## `iekDirectory` or `iekSpecial`, or `iekAbsent` when the link did not
      ## resolve (then `unresolvedReason` says why). `iekAbsent` for every
      ## other identity.
    unresolvedReason*: string
      ## Why a READ or a PROBE through a symbolic link did not resolve:
      ## `absent`, `loop`, `denied` or `errno-<n>`. Set only then.

func isHexDigest(text: string): bool =
  if text.len != 64:
    return false
  for ch in text:
    if ch notin {'0' .. '9', 'a' .. 'f'}:
      return false
  true

func identityParts*(access: PortableInputKind; identity: string;
                    parts: var IdentityParts): bool =
  ## Splits the identity text of an input accessed as `access` into its
  ## entry kind, executable bit and digest. False for a text no identity
  ## function of this module produces for that access.
  ##
  ## The ancestor-probe identity (`ancestorProbeIdentity`) is a probe's.
  parts = IdentityParts()
  if identity.startsWith(SymlinkPrefix):
    # `symlink:<len>:<target>`, then `=>` and what the access found behind
    # it: for a read the read identity of what it resolves to, for a probe
    # the probe identity of what it lands on, or `unresolved:<reason>`. The
    # length is decimal with no sign and no leading zero.
    if access notin {pikRead, pikProbe}:
      return false
    let colon = identity.find(':', SymlinkPrefix.len)
    if colon < 0:
      return false
    let digits = identity[SymlinkPrefix.len ..< colon]
    if digits.len == 0 or digits.len > 9 or
        (digits.len > 1 and digits[0] == '0'):
      return false
    var n = 0
    for ch in digits:
      if ch notin {'0' .. '9'}:
        return false
      n = n * 10 + (ord(ch) - ord('0'))
    if n == 0 or colon + 1 + n > identity.len:
      return false
    parts.entryKind = iekSymlink
    parts.linkTarget = identity[colon + 1 ..< colon + 1 + n]
    let rest = identity[colon + 1 + n .. ^1]
    if not rest.startsWith(ResolvedSeparator):
      return false           # a read or a probe always says what it found
    let resolved = rest[ResolvedSeparator.len .. ^1]
    if resolved.startsWith(UnresolvedPrefix):
      let reason = resolved[UnresolvedPrefix.len .. ^1]
      if not isUnresolvedReason(reason):
        return false
      parts.unresolvedReason = reason
      return true
    if access == pikProbe:
      # What the link lands on, as a probe of it reads: a kind, and a
      # file's executable bit, never a digest.
      var landed: IdentityParts
      if resolved == ProbeAbsent or resolved.startsWith(SymlinkPrefix) or
          not identityParts(pikProbe, resolved, landed):
        return false
      parts.resolvedKind = landed.entryKind
      parts.executable = landed.executable
      return true
    var inner: IdentityParts
    if resolved == ReadOfAbsent or resolved.startsWith(SymlinkPrefix) or
        resolved.startsWith(NarPrefix) or
        not identityParts(pikRead, resolved, inner):
      return false
    parts.resolvedKind = inner.entryKind
    parts.executable = inner.executable
    parts.digest = inner.digest
    return true
  if identity.startsWith(NarPrefix):
    if access != pikRead or not isHexDigest(identity[NarPrefix.len .. ^1]):
      return false
    parts = IdentityParts(entryKind: iekNixStoreRoot,
      digest: identity[NarPrefix.len .. ^1])
    return true
  case access
  of pikRead:
    if identity == ReadOfAbsent: parts.entryKind = iekAbsent
    elif identity == ReadOfDirectory: parts.entryKind = iekDirectory
    elif identity == ReadOfSpecial: parts.entryKind = iekSpecial
    elif identity == ReadOfUnreadable: parts.entryKind = iekFile
    elif identity.startsWith("file:") and isHexDigest(identity[5 .. ^1]):
      parts = IdentityParts(entryKind: iekFile, digest: identity[5 .. ^1])
    elif identity.startsWith("exec:") and isHexDigest(identity[5 .. ^1]):
      parts = IdentityParts(entryKind: iekFile, executable: true,
        digest: identity[5 .. ^1])
    else:
      return false
  of pikProbe:
    case identity
    of ProbeAbsent: parts.entryKind = iekAbsent
    of "file": parts.entryKind = iekFile
    of "exec": parts = IdentityParts(entryKind: iekFile, executable: true)
    of "directory": parts.entryKind = iekDirectory
    of "special": parts.entryKind = iekSpecial
    else: return false
  of pikEnumeration:
    if not isHexDigest(identity):
      return false
    parts = IdentityParts(entryKind: iekDirectory, digest: identity)
  of pikEnvironment:
    if identity == EnvUnset:
      parts.entryKind = iekAbsent
    elif isHexDigest(identity):
      parts = IdentityParts(entryKind: iekValue, digest: identity)
    else:
      return false
  true

func identityFromParts*(access: PortableInputKind; parts: IdentityParts;
                        identity: var string): bool =
  ## Inverse of `identityParts`: the one canonical identity text, or false
  ## for a combination no identity function produces (an executable
  ## directory, a digest on a probe, ...).
  if parts.entryKind != iekSymlink and
      (parts.linkTarget.len != 0 or parts.resolvedKind != iekAbsent or
       parts.unresolvedReason.len != 0):
    return false
  if parts.entryKind == iekSymlink:
    if access notin {pikRead, pikProbe} or parts.linkTarget.len == 0:
      return false
    if access == pikProbe:
      if parts.digest.len != 0:
        return false
      if parts.resolvedKind == iekAbsent:
        if parts.executable or not isUnresolvedReason(parts.unresolvedReason):
          return false
        identity = symlinkProbeIdentity(parts.linkTarget) &
          ResolvedSeparator & UnresolvedPrefix & parts.unresolvedReason
        return true
      if parts.unresolvedReason.len != 0 or
          parts.resolvedKind notin {iekFile, iekDirectory, iekSpecial} or
          (parts.executable and parts.resolvedKind != iekFile):
        return false
      identity = symlinkLandedProbeIdentity(parts.linkTarget,
        probeIdentityOf(parts.resolvedKind, parts.executable))
      return true
    if parts.resolvedKind == iekAbsent:
      if parts.executable or parts.digest.len != 0 or
          not isUnresolvedReason(parts.unresolvedReason):
        return false
      identity = symlinkProbeIdentity(parts.linkTarget) & ResolvedSeparator &
        UnresolvedPrefix & parts.unresolvedReason
      return true
    if parts.unresolvedReason.len != 0 or
        parts.resolvedKind notin {iekFile, iekDirectory, iekSpecial}:
      return false
    var resolved = ""
    if not identityFromParts(pikRead, IdentityParts(
        entryKind: parts.resolvedKind, executable: parts.executable,
        digest: parts.digest), resolved):
      return false
    identity = symlinkReadIdentity(parts.linkTarget, resolved)
    return true
  if parts.entryKind == iekNixStoreRoot:
    if access != pikRead or parts.executable or not isHexDigest(parts.digest):
      return false
    identity = NarPrefix & parts.digest
    return true
  if parts.executable and
      (access notin {pikRead, pikProbe} or parts.entryKind != iekFile):
    return false
  case access
  of pikRead:
    case parts.entryKind
    of iekAbsent, iekDirectory, iekSpecial:
      if parts.digest.len != 0: return false
      identity = (if parts.entryKind == iekAbsent: ReadOfAbsent
                  elif parts.entryKind == iekDirectory: ReadOfDirectory
                  else: ReadOfSpecial)
    of iekFile:
      if parts.digest.len != 0 and not isHexDigest(parts.digest):
        return false
      identity = fileIdentity(parts.digest, parts.executable)
    else:
      return false
  of pikProbe:
    if parts.digest.len != 0 or
        parts.entryKind notin {iekAbsent, iekFile, iekDirectory, iekSpecial}:
      return false
    identity = probeIdentityOf(parts.entryKind, parts.executable)
  of pikEnumeration:
    if parts.entryKind != iekDirectory or not isHexDigest(parts.digest):
      return false
    identity = parts.digest
  of pikEnvironment:
    case parts.entryKind
    of iekAbsent:
      if parts.digest.len != 0: return false
      identity = EnvUnset
    of iekValue:
      if not isHexDigest(parts.digest): return false
      identity = parts.digest
    else:
      return false
  true

type
  PortableKeyDescription* = object
    ## The action's static description exactly as the portable weak
    ## fingerprint frames it: every field already logicalized against the
    ## roots, the environment sorted by name and the declared inputs sorted.
    ## `portableWeakFingerprint` is the digest of this and nothing else, so a
    ## consumer that compares two descriptions (`key_explanation`) compares
    ## the very components the key was computed from, not a re-derivation of
    ## them that could drift.
    argv*: seq[string]
    cwd*: string
    env*: seq[(string, string)]
    declaredInputs*: seq[string]
    staticFields*: seq[string]

proc portableKeyDescription*(roots: openArray[LogicalRoot];
                             argv: openArray[string]; cwd: string;
                             env: openArray[(string, string)];
                             declaredInputs: openArray[string];
                             staticFields: openArray[string] = [];
                             hostIdentity = HostSystemIdentity()):
    PortableKeyDescription =
  ## The action's static description, over logical paths. Environment is
  ## sorted by name; declared inputs are logicalized and sorted, because
  ## their order carries no meaning for what the action computes.
  ## `staticFields` carries the rest of that description — what an argv does
  ## not say: the action kind, a builtin's payload, its declared outputs.
  ## Without them two builtins with the same inputs (argv is empty for both)
  ## would share one identity. Each is logicalized; their order is kept,
  ## since the caller states it.
  ##
  ## A COMPLETE `hostIdentity` is appended as one more static field, its
  ## `canonicalText`, unlogicalized (it names no path). The reads it covers
  ## are left out of the record (`computePortableFingerprint`), so the build
  ## of the operating system they come from has to be part of the key
  ## instead: two hosts share a record only when they run the same build.
  ## An identity that is not complete binds nothing; the reads it would have
  ## covered make the record non-portable instead. The default identity is
  ## never complete, so a caller that has none keeps the description it had.
  for arg in argv:
    result.argv.add(logicalizeText(roots, arg))
  result.cwd = logicalizeText(roots, cwd)
  var envSorted = @env
  envSorted.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))
  for (name, value) in envSorted:
    result.env.add((name, logicalizeText(roots, value)))
  for input in declaredInputs:
    result.declaredInputs.add(logicalizeText(roots, input))
  result.declaredInputs.sort()
  for field in staticFields:
    result.staticFields.add(logicalizeText(roots, field))
  if hostIdentity.isComplete():
    result.staticFields.add(hostIdentity.canonicalText())

proc portableWeakFingerprint*(description: PortableKeyDescription): string =
  ## The portable weak fingerprint of a description: BLAKE3 over its framed
  ## fields, in the order `portableKeyDescription` documents.
  var payload = frame(WeakDomain)
  payload.add(frame($description.argv.len))
  for arg in description.argv:
    payload.add(frame(arg))
  payload.add(frame(description.cwd))
  payload.add(frame($description.env.len))
  for (name, value) in description.env:
    payload.add(frame(name))
    payload.add(frame(value))
  payload.add(frame($description.declaredInputs.len))
  for input in description.declaredInputs:
    payload.add(frame(input))
  payload.add(frame($description.staticFields.len))
  for field in description.staticFields:
    payload.add(frame(field))
  blake3.digest(payload).toHex()

proc portableWeakFingerprint*(roots: openArray[LogicalRoot];
                              argv: openArray[string]; cwd: string;
                              env: openArray[(string, string)];
                              declaredInputs: openArray[string];
                              staticFields: openArray[string] = [];
                              hostIdentity = HostSystemIdentity()): string =
  ## The action's static description (`portableKeyDescription`), digested.
  portableWeakFingerprint(portableKeyDescription(roots, argv, cwd, env,
    declaredInputs, staticFields, hostIdentity))

proc portableStrongFingerprint*(weakHex: string;
                                inputs: openArray[PortableInput]): string =
  ## Weak fingerprint plus every input's identity -- declared and observed,
  ## each framed with its role -- in a canonical order (role, kind, then
  ## logical path) so the monitor's observation order cannot change it.
  var sortedInputs = @inputs
  sortedInputs.sort(proc (a, b: PortableInput): int =
    result = cmp(ord(a.role), ord(b.role))
    if result == 0:
      result = cmp(ord(a.kind), ord(b.kind))
    if result == 0:
      result = cmp(a.path, b.path))
  var payload = frame(StrongDomain)
  payload.add(frame(weakHex))
  payload.add(frame($sortedInputs.len))
  for input in sortedInputs:
    payload.add(frame($input.role))
    payload.add(frame($ord(input.kind)))
    payload.add(frame(input.path))
    payload.add(frame(input.digest))
  blake3.digest(payload).toHex()

const MaxLinkHops = 40
  ## The number of symbolic links one resolution follows before it counts as
  ## a loop, as Linux's own path walk does (`MAXSYMLINKS`).

proc resolveThroughLinks*(path: string; crossed: var seq[string];
                          opaque: openArray[string] = []): string =
  ## Where the absolute `path` resolves, following every symbolic link in it
  ## (dangling ones included: a dangling link's target is where an access
  ## through it looked), and `..` after the links before it are resolved.
  ## Components that do not exist are kept as written. "" for a link loop, a
  ## link that cannot be read, or a relative `path`. `crossed` receives the
  ## location of every link followed, in order: each one decided where the
  ## access went, so each is evidence in its own right.
  ##
  ## A link at a location listed in `opaque` is not followed: it is kept as
  ## written, as if it were a directory, and the operating system resolves
  ## it when the components below it are examined. The portable recorder
  ## lists the links on the Nix store directory's own path there, so a store
  ## reached through a link keeps its canonical spelling. A `..` that would
  ## climb out of such a link gives "": the system climbs from where the
  ## link points, which its spelling does not say.
  ##
  ## This is the portable recorder's answer to "where did this access land,
  ## and through what", so a store path's binding covers only what lands
  ## inside that store path, through links that store paths hold.
  crossed.setLen(0)
  let spelled = path.replace('\\', '/')
  if not spelled.startsWith("/"):
    return ""
  var pending = spelled.split('/')
  var resolved = ""     # a link-free absolute prefix; "" is the root
  var hops = 0
  var i = 0
  while i < pending.len:
    let component = pending[i]
    inc i
    if component.len == 0 or component == ".":
      continue
    if component == "..":
      if resolved in opaque:
        # Climbing out of a link that was not followed: the system climbs
        # from where the link points, which the spelling does not say.
        return ""
      let slash = resolved.rfind('/')
      resolved = if slash <= 0: "" else: resolved[0 ..< slash]
      continue
    let candidate = resolved & "/" & component
    if candidate in opaque:
      resolved = candidate
      continue
    if symlinkExists(candidate):
      inc hops
      if hops > MaxLinkHops:
        return ""
      crossed.add(candidate)
      var target = ""
      try:
        target = expandSymlink(candidate).replace('\\', '/')
      except OSError:
        return ""
      if target.len == 0:
        return ""
      pending = target.split('/') & pending[i .. ^1]
      i = 0
      if target.startsWith("/"):
        resolved = ""
      continue
    resolved = candidate
  if resolved.len == 0: "/" else: resolved

proc nixStoreBasenameOf*(path: string;
                         nixStoreDir = DefaultNixStoreDir): Option[string] =
  ## The store-path basename `path` is spelled under, `some("")` for the
  ## store directory itself, `none` when it is not under the store. A
  ## pattern-scoped listing (`patternScopedEnumerationPath`) is one of its
  ## directory, so a scoped listing of the store is of the store itself.
  let storeKey = normalizeForCompare(nixStoreDir)
  let key = normalizeForCompare(path.patternScopedBase())
  if key == storeKey:
    return some("")
  if storeKey.len > 0 and key.startsWith(storeKey & "/"):
    let rest = key[storeKey.len + 1 .. ^1]
    let slash = rest.find('/')
    return some(if slash < 0: rest else: rest[0 ..< slash])
  none(string)

proc nixStoreBasenames*(paths: openArray[string];
                        nixStoreDir = DefaultNixStoreDir): seq[string] =
  ## The distinct store-path basenames `paths` are spelled under, in first
  ## appearance order: what a record of those accesses will ask the store
  ## resolver about first (a link may lead it to ask about more). The store
  ## directory itself and store-internal entries are not store paths.
  for path in paths:
    let base = nixStoreBasenameOf(path, nixStoreDir)
    if base.isSome and base.get().len > 0 and base.get()[0] != '.' and
        base.get() notin result:
      result.add(base.get())

type
  PhysicalIdentity* = proc (physical: string;
                            kind: PortableInputKind): Option[string] {.closure.}
    ## Supplies the identity of an observed access to a physical path in
    ## place of the one read from disk; `none` keeps the disk's. The engine
    ## uses it for directories above build-graph outputs, whose listing on
    ## disk depends on which OTHER actions have run here (the graph view the
    ## lookup side computes too).

proc computePortableFingerprint*(roots: openArray[LogicalRoot];
                                 argv: openArray[string]; cwd: string;
                                 env: openArray[(string, string)];
                                 declaredInputs: openArray[string];
                                 reads, probes, enumerations:
                                   openArray[string];
                                 staticFields: openArray[string] = [];
                                 observedEnv: openArray[ObservedEnv] = [];
                                 identify: PhysicalIdentity = nil;
                                 changesKnown = false;
                                 changed: openArray[string] = [];
                                 nixStore: NixStoreResolver = nil;
                                 nixStoreDir = DefaultNixStoreDir;
                                 hostIdentity = HostSystemIdentity();
                                 hostClassifier: HostSystemPathClassifier =
                                   nil;
                                 executedTool = ""):
    PortableFingerprint =
  ## Everything at once. Deduplicates each observation class by logical path
  ## (the monitor reports repeats), drops untracked accesses, and marks the
  ## action not portable at the first access under no known root.
  ## `identify`, when given, overrides the on-disk identity of a tracked
  ## access (see `PhysicalIdentity`).
  ##
  ## An attempted READ outside every root that found nothing is a PROBE of
  ## an absent path: an `open` that fails learns only that the path is not
  ## there, which is what a `stat` that fails learns, so it is named and
  ## identified as one (`ancestorProbeKey`, `ancestorProbeIdentity`) and the
  ## lookup checks the absence again. cargo opens `<dir>/.cargo/config` in
  ## every directory from its working directory up to `/`; each is absent
  ## (the record run refuses a configuration above the workspace), and
  ## before this rule each kept the plan edge's record off every other
  ## checkout. A content read outside the roots stays non-portable.
  ##
  ## Only when `changesKnown`: `changed` is then every path the action wrote,
  ## removed or renamed away, and none of them, nor anything beneath one, is
  ## taken for an absence (absent now, it may have held what the action read
  ## before it removed it). And only when the name is absent above the root
  ## at every level (`ancestorProbeIdentity` answers "absent"), so the
  ## probe's identity says what the read found. A caller that does not know
  ## the changes (a record derived from a stored access list) leaves every
  ## such read a read, which keeps that record on this host.
  ##
  ## An access of a path the action DECLARED as an input carries the role
  ## `irDeclared`; every other access is `irObserved` (Edge-Derived-
  ## Identities.md §3.1: declared inputs are kept apart from observed ones,
  ## each bound by content). The set of inputs is exactly the accesses given:
  ## the role labels them, it adds and removes none (the caller's filters --
  ## an action's own outputs, its transient writes -- apply to declared
  ## inputs as to every other access).
  ##
  ## With a `nixStore` resolver, an access under `nixStoreDir` is not under
  ## "no root": it is classified where it resolves (`resolveThroughLinks`).
  ## The store path it is spelled in is bound as one input,
  ## `nix-store:<basename>`, identified by the NAR hash the resolver states
  ## (`nixStoreRootIdentity`), and so is the store path it lands in and the
  ## store path of every link it crossed. An access that crosses a link
  ## outside the store, or lands outside the store (other than under an
  ## untracked root), makes the record non-portable: a store link's target
  ## is a physical string another host follows to its own copy of that
  ## path. A store path the resolver does not bind, the store directory
  ## itself and a store-internal entry (`.links`) make the record
  ## non-portable, naming why. Without a resolver every store path is
  ## outside every root, as before the binding existed. `nixStoreDir` is a
  ## parameter for tests only: a binding is made for `DefaultNixStoreDir`.
  ##
  ## With a `hostClassifier`, an access it says `hostIdentity` covers (a
  ## read, probe or listing on a sealed system volume, say) is judged before
  ## anything else. Under a COMPLETE identity it is left out of the record:
  ## the identity is in the weak fingerprint (`portableKeyDescription`), and
  ## it fixes those bytes. Under an identity that is not complete it makes
  ## the record non-portable, naming the path and `diagnostic(identity)`, so
  ## an unbound system read is never left out. Without a classifier nothing
  ## is covered, and such a path is classified like any other.
  result.portable = true
  result.weakHex = portableWeakFingerprint(roots, argv, cwd, env,
    declaredInputs, staticFields, hostIdentity)
  let hostComplete = hostIdentity.isComplete()
  var declaredKeys: seq[string] = @[]
  for input in declaredInputs:
    declaredKeys.add(normalizeForCompare(input))
  var seen: seq[string] = @[]
  var storeDirProbe = ""
    ## The first probe of the store directory itself, implied only when the
    ## record binds a store path (checked once every input is classified).
  var changedKeys: seq[string] = @[]
  for path in changed:
    var key = normalizeForCompare(path)
    while key.len > 1 and key.endsWith("/"):
      key.setLen(key.len - 1)
    changedKeys.add(key)
  proc underChanged(physical: string): bool =
    ## Whether `physical` is a path the action wrote, removed or renamed
    ## away, or lies beneath one, by whole components: a file inside a
    ## directory the action removed or moved is gone for the same reason.
    let key = normalizeForCompare(physical)
    for changedKey in changedKeys:
      if key == changedKey or (key.len > changedKey.len and
          key.startsWith(changedKey) and
          (changedKey.endsWith("/") or key[changedKey.len] == '/')):
        return true
    false
  var rootKeys: seq[string] = @[]
  for root in roots:
    rootKeys.add(normalizeForCompare(root.path))
  proc aboveARoot(physical: string): bool =
    ## A directory that CONTAINS a root. Probing it answers "present" on
    ## every host where the root exists at all — a shell resolving a path
    ## component by component does exactly that — so the probe says nothing
    ## about the build, only about where this host keeps it. A
    ## PATTERN-SCOPED listing (`patternScopedEnumerationPath`) is in its
    ## directory: Nim's compiler globs `*.nimble` in every directory above a
    ## module, and that scan of an ancestor says no more than a full one.
    let key = normalizeForCompare(physical.patternScopedBase())
    for rootKey in rootKeys:
      if rootKey.len > key.len and rootKey.startsWith(key) and
          (key.endsWith("/") or rootKey[key.len] == '/'):
        return true
    false
  # The links on the store directory's own path (macOS keeps temporary
  # directories under `/var`, a link to `/private/var`; a host may reach
  # `/nix` itself through a link) are where this host keeps the store, not
  # links inside any store path. They are not followed (`opaque`), so an
  # access keeps the canonical spelling `nixStoreDir`, and only that
  # spelling names the store: a store link aimed at where THIS host really
  # keeps the store names a path another host does not have, and an access
  # spelled there lies under no root.
  # Collected over the CANONICAL prefixes of `nixStoreDir`, as an access's
  # walk will spell them (the OS resolves the links above each one).
  var storeDirLinks: seq[string] = @[]
  if nixStore != nil:
    var prefix = ""
    for component in nixStoreDir.replace('\\', '/').split('/'):
      if component.len == 0 or component == ".":
        continue
      prefix.add("/" & component)
      if symlinkExists(prefix):
        storeDirLinks.add(prefix)
  proc storeBasenameOf(path: string): Option[string] =
    nixStoreBasenameOf(path, nixStoreDir)
  template markNonPortable(why: string) =
    if result.portable:
      result.portable = false
      result.reason = why
  template bindStorePath(spelled: string; inputKind: PortableInputKind) =
    block:
      let base = storeBasenameOf(spelled).get()
      if base.len == 0:
        # A probe of the store directory itself (an existence `stat`, a
        # `readlink`: every compiler that canonicalizes a store path walks
        # its components) is implied by any store path the record binds,
        # whose consumer has the directory too, so it names no input.
        # Edge-Derived-Identities.md §3.2, the Nix store root amendment,
        # item 5 refuses a READ or a LISTING of it, which is host state.
        if inputKind != pikProbe:
          markNonPortable("observed " & $inputKind &
            " of the Nix store directory itself: " & spelled)
        elif storeDirProbe.len == 0:
          storeDirProbe = spelled
      elif base.startsWith("."):
        markNonPortable("observed " & $inputKind &
          " of the store-internal entry " & base & ": " & spelled)
      elif ("nix|" & base) notin seen:
        seen.add("nix|" & base)
        let binding = nixStore(base)
        if binding.kind == nsbBound and binding.basename == base and
            binding.narHash.len > 0:
          result.inputs.add(PortableInput(kind: pikRead,
            path: NixStoreLabel & ":" & base,
            digest: nixStoreRootIdentity(binding.narHash), role: irObserved))
        else:
          markNonPortable("observed " & $inputKind &
            " under the Nix store path " & base &
            ", which the store resolver did not bind (" &
            (if binding.kind == nsbBound: "bound under another name"
             else: $binding.kind) &
            (if binding.detail.len > 0: ": " & binding.detail else: "") &
            "): " & spelled)
  template classify(physical: string; inputKind: PortableInputKind;
                    identity: untyped) =
    let logical = toLogicalPath(roots, physical)
    case logical.kind
    of lpkUntracked:
      discard
    of lpkOutside:
      # A directory ABOVE a root: probing it is implied by the root
      # existing, and LISTING it (gemini-cli's bundle step enumerates the
      # drive root) observes only how this host lays out everything else it
      # stores there. Neither is an input of the build. The residual — a
      # tool that lists a directory above the project and acts on what it
      # finds — is the one BuildXL leaves to mount configuration too.
      # A READ of such a directory is a handle opened while resolving a
      # real path (node's realpath opens every component); a directory has
      # no content to read, so it says no more than the probe.
      if aboveARoot(physical):
        continue
      let ancestorKey =
        if inputKind == pikProbe or (changesKnown and inputKind == pikRead):
          ancestorProbeKey(roots, physical)
        else: ""
      # A failed read is an absent probe only where nothing of its name is
      # above the root at all: its key's identity is then "absent" on this
      # host, and any other host where the name exists anywhere up the tree
      # misses. Were one present at another ancestor, the key would say
      # "present" while the read found nothing, and a host whose read finds
      # content at that place would hit on content no key holds.
      let asProbe = inputKind == pikProbe or
        (changesKnown and inputKind == pikRead and ancestorKey.len > 0 and
         entryKindAt(physical) == iekAbsent and
         not underChanged(physical) and
         ancestorProbeIdentity(roots, ancestorKey) == ProbeAbsent)
      if asProbe:
        if ancestorKey.len > 0:
          let key = $ord(pikProbe) & "|" & ancestorKey
          if key notin seen:
            seen.add(key)
            result.inputs.add(PortableInput(kind: pikProbe, path: ancestorKey,
              digest: ancestorProbeIdentity(roots, ancestorKey)))
          continue
      if result.portable:
        result.portable = false
        result.reason = "observed " & $inputKind & " outside every logical " &
          "root: " & physical
    of lpkTracked:
      let key = $ord(inputKind) & "|" & render(logical)
      if key notin seen:
        seen.add(key)
        let given =
          if identify != nil: identify(physical, inputKind)
          else: none(string)
        let role =
          if normalizeForCompare(physical) in declaredKeys: irDeclared
          else: irObserved
        result.inputs.add(PortableInput(kind: inputKind, path: render(logical),
          digest: (if given.isSome: given.get() else: identity), role: role))
  template consider(physical: string; inputKind: PortableInputKind;
                    identity: untyped) =
    if hostClassifier != nil and hostClassifier(hostIdentity, physical):
      # Covered by the host system identity: left out when the identity is
      # bound, refused when it is not. `identity` is never evaluated, so a
      # covered path is not even read.
      if not hostComplete:
        markNonPortable("observed " & $inputKind & " of " & physical &
          ", a host system path whose identity is not bound: " &
          hostIdentity.diagnostic())
    elif nixStore != nil and storeBasenameOf(physical).isSome:
      # Bind the store path the access is spelled in and the store path of
      # every link it crossed (a link outside the store is mutable evidence
      # no binding covers), then classify where it landed: inside a store
      # path, that one is bound; anywhere else, it is classified as that
      # path (reading through a link reads what it points to, so `identity`
      # is the landed path's).
      bindStorePath(physical, inputKind)
      var crossed: seq[string] = @[]
      let landed = resolveThroughLinks(physical, crossed, storeDirLinks)
      for link in crossed:
        if storeBasenameOf(link).isSome:
          bindStorePath(link, inputKind)
        else:
          markNonPortable("observed " & $inputKind &
            " through the symbolic link " & link &
            ", which is outside the Nix store: " & physical)
      if landed.len == 0:
        markNonPortable("observed " & $inputKind &
          " through a symbolic link loop or an unreadable link: " & physical)
      elif storeBasenameOf(landed).isSome:
        if storeBasenameOf(landed) != storeBasenameOf(physical):
          bindStorePath(landed, inputKind)
      elif toLogicalPath(roots, landed).kind != lpkUntracked:
        # The link's target is a string the NAR hash pins: a PHYSICAL path
        # on this host (or a `..` climb out of the store). Another host that
        # holds the same store path follows the same string to ITS copy of
        # that path, not to its own checkout, so the landing cannot be named
        # by a logical root, wherever it lies here.
        markNonPortable("observed " & $inputKind & " through " & physical &
          ", a store path whose link target is outside the Nix store: " &
          landed)
    else:
      classify(physical, inputKind, identity)
  for path in reads:
    consider(path, pikRead, readIdentity(roots, path))
  for path in probes:
    # A DECLARED input is bound by its content (Edge-Derived-Identities.md
    # §3.3, the `rbpm-v2` rider: "the declared/observed split, with declared
    # inputs bound by content"), whatever access the monitor reported for it.
    # Measured: the relocated GNU `ar` of the store-root toolchain is
    # reported as only PROBING the object it archives, so the archive edge's
    # record bound `lib.o` by its kind ("file") and two different objects
    # gave the archive one portable key --
    # a wrong hit as soon as a record's bytes can be restored. A file the
    # action declared is read as a declared input, so it is identified as a
    # read; a probe of anything else stays a probe.
    if normalizeForCompare(path) in declaredKeys and
        entryKindAt(path) == iekFile:
      consider(path, pikRead, readIdentity(roots, path))
    else:
      consider(path, pikProbe, probeIdentity(roots, path))
  for path in enumerations:
    consider(path, pikEnumeration, membershipHex(path))
  for variable in observedEnv:
    let key = envInputKey(variable.name)
    if ($ord(pikEnvironment) & "|" & key) notin seen:
      seen.add($ord(pikEnvironment) & "|" & key)
      result.inputs.add(PortableInput(kind: pikEnvironment, path: key,
        digest: envIdentity(roots, variable.present, variable.value)))
  # THE EXECUTED TOOL (Edge-Derived-Identities.md §3.1, `rbpm-v3` rider item
  # 3; ReproOS M17 deliverable 2): the image the action's own command runs,
  # as the engine's launcher resolves it (`executedToolImagePath`), stated as
  # an input of its own role, `irTool`, one read. Being an input, the strong
  # fingerprint binds it with its role and a consumer's ordinary walk
  # verifies it on its own files. Classified like any read:
  #   * under a tracked root: its logical path and the shared identity
  #     function's read identity (`identify` overrides it, as for any
  #     tracked access);
  #   * under the Nix store: the bound store path the image LANDS in,
  #     identified by its NAR hash (a store path the resolver does not bind
  #     makes the record non-portable);
  #   * under an untracked root (Windows' `%SystemRoot%`): not stated; such
  #     a path cannot be located on a consumer, and the host system identity
  #     in the weak fingerprint binds it;
  #   * anywhere else: the record is not portable, naming the tool.
  if executedTool.len > 0:
    if hostClassifier != nil and hostClassifier(hostIdentity, executedTool):
      # Covered by the host system identity (the macOS sealed system volume,
      # Windows' system directory): not stated, the identity binding it, as
      # for any read the classifier covers; refused when the identity is not
      # bound.
      if not hostComplete:
        markNonPortable("the executed tool " & executedTool &
          " is a host system path whose identity is not bound: " &
          hostIdentity.diagnostic())
    elif nixStore != nil and storeBasenameOf(executedTool).isSome:
      var crossed: seq[string] = @[]
      let landed = resolveThroughLinks(executedTool, crossed, storeDirLinks)
      let base =
        if landed.len > 0: storeBasenameOf(landed) else: none(string)
      if base.isNone or base.get().len == 0 or base.get().startsWith("."):
        markNonPortable("the executed tool " & executedTool &
          " does not resolve to a Nix store path")
      else:
        let binding = nixStore(base.get())
        if binding.kind == nsbBound and binding.basename == base.get() and
            binding.narHash.len > 0:
          result.inputs.add(PortableInput(kind: pikRead,
            path: NixStoreLabel & ":" & base.get(),
            digest: nixStoreRootIdentity(binding.narHash), role: irTool))
        else:
          markNonPortable("the executed tool " & executedTool &
            " is under the Nix store path " & base.get() &
            ", which the store resolver did not bind")
    else:
      let logical = toLogicalPath(roots, executedTool)
      case logical.kind
      of lpkTracked:
        let given =
          if identify != nil: identify(executedTool, pikRead)
          else: none(string)
        result.inputs.add(PortableInput(kind: pikRead, path: render(logical),
          digest: (if given.isSome: given.get()
                   else: readIdentity(roots, executedTool)),
          role: irTool))
      of lpkUntracked:
        discard
      of lpkOutside:
        markNonPortable("the executed tool " & executedTool &
          " is outside every logical root")
  # A probe of the store directory itself is implied only by a store path
  # the record binds: a consumer that verifies one has the directory. With
  # none, the probe may have been a tool asking whether this host has a Nix
  # store at all, which no input of the record answers.
  if storeDirProbe.len > 0:
    var bindsStorePath = false
    for input in result.inputs:
      if input.path.startsWith(NixStoreLabel & ":"):
        bindsStorePath = true
        break
    if not bindsStorePath:
      markNonPortable("observed pikProbe of the Nix store directory " &
        "itself, and the record binds no store path that implies it: " &
        storeDirProbe)
  if result.portable:
    result.strongHex = portableStrongFingerprint(result.weakHex,
      result.inputs)

const TreeDomain = "reprobuild.portable.tree.v2"
  ## v2 (`rbpm-v2`): a file entry's identity is its published content
  ## digest, and an executable file is tagged apart from a plain one.

proc treeEntries*(dir: string): seq[TreeEntry] =
  ## Every entry beneath `dir`: a file with its BLAKE3 content digest, a
  ## symlink with its target text, a directory by its presence (so an empty
  ## directory still counts). Symlinked directories are not descended into.
  ##
  ## Walked in the extended-length form: an entry whose full path passes
  ## MAX_PATH used to fail `getFileInfo` and be skipped SILENTLY, so a tree
  ## with deep names (gemini-cli's test snapshots) got a manifest missing
  ## files, and a digest no other walk of the same tree reproduced.
  let root = extendedPath(dir)
  for path in walkDirRec(root, yieldFilter = {pcFile, pcLinkToFile, pcDir,
      pcLinkToDir}, relative = true, followFilter = {pcDir}):
    let full = root / path
    let rel = path.replace('\\', '/')
    let info =
      try: getFileInfo(full, followSymlink = false)
      except CatchableError: continue
    case info.kind
    of pcLinkToFile, pcLinkToDir:
      let target =
        try: readSymlinkTarget(full).replace('\\', '/')
        except CatchableError: ""
      let toDir = info.kind == pcLinkToDir or dirExists(full)
      result.add(TreeEntry(rel: rel,
        kind: if toDir: tekLinkToDir else: tekLinkToFile, identity: target))
    of pcDir:
      result.add(TreeEntry(rel: rel, kind: tekDirectory))
    of pcFile:
      result.add(TreeEntry(rel: rel, kind: tekFile,
        identity: fileContentHex(full), executable: executableBit(full)))
  result.sort(proc (a, b: TreeEntry): int = cmp(a.rel, b.rel))

proc treeDigestOf*(entries: openArray[TreeEntry]): string =
  ## Content identity of a tree from its entries: the sorted (relative path,
  ## kind, identity) triples. Physical location plays no part: two copies of
  ## one tree at different absolute paths agree.
  var framed: seq[string] = @[]
  for entry in entries:
    let tag =
      case entry.kind
      of tekFile: (if entry.executable: "x" else: "f")
      of tekDirectory: "d"
      of tekLinkToFile: "l"
      of tekLinkToDir: "L"
    framed.add(frame(entry.rel) & frame(tag) & frame(entry.identity))
  framed.sort()
  blake3.digest(frame(TreeDomain) & framed.join("")).toHex()

func readIdentityOf*(entry: TreeEntry): string =
  ## The identity a READ of `entry` has (`readIdentity`), from a manifest.
  case entry.kind
  of tekFile: fileIdentity(entry.identity, entry.executable)
  of tekDirectory, tekLinkToDir: ReadOfDirectory
  of tekLinkToFile: ""   # what the link resolves to is not in the manifest

func readIdentityOf*(output: PortableOutput): string =
  ## The identity a READ of `output`'s path has (`readIdentity`), from its
  ## record.
  if output.directory: ReadOfDirectory
  else: fileIdentity(output.digest, output.executable)

proc treeContentHex*(dir: string): string =
  ## Content identity of a directory tree (see `treeDigestOf`).
  treeDigestOf(treeEntries(dir))

proc childNames*(entries: openArray[TreeEntry]; relDir: string): seq[string] =
  ## The membership names of `relDir` ("" for the tree root) according to a
  ## tree manifest, suffixed `/` for directories: what `membershipHex` would
  ## list on disk.
  let prefix = if relDir.len == 0: "" else: relDir & "/"
  for entry in entries:
    if not entry.rel.startsWith(prefix):
      continue
    let rest = entry.rel[prefix.len .. ^1]
    if rest.len == 0 or '/' in rest:
      continue
    result.add(rest &
      (if entry.kind in {tekDirectory, tekLinkToDir}: "/" else: ""))

proc portableOutputs*(roots: openArray[LogicalRoot];
                      outputs: openArray[string]): PortableOutputs =
  ## Name each output portably and identify its bytes. An output under no
  ## tracked root cannot be referenced by another host, so the action is not
  ## portable; a missing output is reported the same way, since a record
  ## promising bytes that do not exist must never be shared.
  result.portable = true
  for physical in outputs:
    let logical = toLogicalPath(roots, physical)
    if logical.kind != lpkTracked:
      result.portable = false
      result.reason = "output outside every tracked logical root: " &
        physical
      return
    if dirExists(extendedPath(physical)):
      let entries = treeEntries(physical)
      result.outputs.add(PortableOutput(path: render(logical),
        digest: treeDigestOf(entries), directory: true, entries: entries))
    elif fileExists(extendedPath(physical)):
      result.outputs.add(PortableOutput(path: render(logical),
        digest: fileContentHex(physical),
        executable: executableBit(physical)))
    else:
      result.portable = false
      result.reason = "declared output does not exist: " & physical
      return
  result.outputs.sort(proc (a, b: PortableOutput): int = cmp(a.path, b.path))
