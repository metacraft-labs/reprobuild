## ``repro_lock_gen/metadata_objects`` — the retrieved metadata object, and
## the IN-PROCESS path that retrieves it.
##
## Named-Lock-Files NLF-M5 (design §5.6), against
## `Repository-And-Index-Format.md` §"Refresh Is Performed By Graph Edges" and
## `Sandbox-And-Monitoring.md` §"The Network Dimension" (both amended
## 2026-08-21).
##
## ## Why this module exists separately from the generation driver
##
## Two reasons, and the second is the load-bearing one.
##
## 1. The wire format of a metadata object and the *policy* under which it may
##    be reached are one concern; which objects a particular solve needs is
##    another.
## 2. **The bootstrap constraint has to be checkable.** §5.6: "the metadata
##    fetcher must ride the **in-process** path … A metadata fetch MUST NOT
##    shell out to a solved `curl`." That is not a style preference — a fetch
##    that needs a solved tool cannot run before the solve that produces it,
##    which is the third of the three circularities §5.6 dissolves. Confining
##    every byte of retrieval to this module makes the constraint a
##    one-directory grep rather than a promise: this file imports
##    `repro_binary_cache_client/http_pool` and NOTHING from `std/osproc`, and
##    a future edit that reached for a subprocess would have to add the import
##    here in plain sight.
##
## ## The object format
##
## A **version-metadata record**: the list of published versions of one
## package, one per line, `#`-comments and blank lines ignored. Deliberately
## the smallest object in `Repository-And-Index-Format.md`'s list that the
## solve actually consults — the encoder's candidate universe comes from
## `PackageDecl.versions`, and `repro_solver/version_encoder`'s own header
## records the gap this closes: "The candidate list comes directly from the
## ``PackageDecl.versions`` field — M2c does not (yet) fetch a remote
## catalog."
##
## NLF-M6 adds the remaining kinds `Repository-And-Index-Format.md`
## §"Data Model Overview" enumerates — the repository root manifest, an index
## shard, an acquisition record and a curator snapshot index. They are the same
## edge shape (one `netFetch` edge per retrieved object, content-addressed by
## what it retrieved) and differ in exactly two things: their URL, and the
## `MetadataObjectKind` tag they carry into the recorded path set.
##
## **The tag is the load-bearing part**, and NLF-M6's folded criterion says why:
## without it, materiality cannot discriminate between kinds, so a change to a
## curator snapshot index and a change to a package's version list would be the
## same observation. They are not: one is an enumeration a strategy filters to
## an interval, the other is a document read whole.
##
## ## Content addressing, and what "after the fact" means
##
## §5.6: "a Nix fixed-output derivation declares its expected hash *in
## advance*, whereas a metadata fetch cannot — discovering what is new is the
## purpose. So the fetch edge is content-addressed **after the fact**." So
## `fetchMetadataObject` returns the digest of what it actually retrieved, and
## that digest is the edge's evidence. Nothing here compares it against an
## expectation, because there is none to compare against.

import std/[strutils]

import repro_binary_cache_client/http_pool
import repro_build_engine/net_destinations
import repro_multihash

type
  MetadataObjectKind* = enum
    ## The metadata object types `Repository-And-Index-Format.md`
    ## §"Data Model Overview" enumerates, restricted to those a SOLVE consults.
    ##
    ## Five of that document's eight. The three absent ones are absent for a
    ## stated reason rather than by omission:
    ##
    ##   * **Package metadata envelope** — its solve-relevant content (the
    ##     version list, the dependency constraint summary) is what
    ##     `mokVersionList` carries; a second object holding the same facts
    ##     would be two sources for one answer.
    ##   * **Artifact manifest** and **mirror closure index** — consumed when
    ##     REALIZING a solved graph, not when solving one. A fetch edge for
    ##     them belongs to the second wave, and putting them here would put a
    ##     `netFetch` edge upstream of a solve that never reads it.
    ##
    ## The order is the enumeration order of the source document, not
    ## alphabetical, so the two lists can be diffed by eye.
    mokRootManifest = "root-manifest"
      ## §1. Repository identity, index format version, shard list, pointers.
      ## Read WHOLE: it is a document, not an enumeration, so no interval
      ## filter applies to it and its observation is always raw.
    mokIndexShard = "index-shard"
      ## §2 + §"Sharding Strategy". The package-name index, partitioned. One
      ## object per first-letter partition, which is the scheme that document
      ## lists first ("first-letter or prefix partition").
    mokVersionList = "version-list"
      ## §4. The list of published versions of one package. The ONLY kind that
      ## is an ENUMERATION, and therefore the only one a §5.7 interval filter
      ## can narrow. NLF-M5 shipped this kind alone.
    mokAcquisitionRecord = "acquisition-record"
      ## §5. How to obtain one package version's payload. Per (package,
      ## version), read whole.
    mokCuratorSnapshotIndex = "curator-snapshot-index"
      ## §7. Named composed distributions a curator advertises. Read whole.
    mokUpstreamArchive = "upstream-archive"
      ## An acquisition record (§5) for a store-sourced package whose bytes
      ## come from its UPSTREAM rather than from a reprobuild repository: the
      ## release archive URL for the lock's platform and its SHA-256, as
      ## upstream publishes it (``upstream_archives``). Per (package,
      ## version), read whole. Planned for every store-sourced package that
      ## has an upstream route, whatever ``objectKinds`` asks for and whether
      ## or not a repository is configured: it is what makes the lock entry
      ## realizable, not an optional richer view of a registry.

  MetadataFetchError* = object of CatchableError
    ## The object could not be retrieved. Raised rather than returning an
    ## empty version list: an empty list is a legitimate answer ("this package
    ## has no published versions") and a failure that rendered as one would
    ## make the solve report UNSAT for a network problem.

  RetrievedMetadata* = object
    ## What one `bakMetadataFetch` edge retrieved.
    url*: string
      ## The destination actually reached. Half the evidence
      ## `Sandbox-And-Monitoring.md` §"The Network Dimension" specifies for a
      ## `netFetch` edge ("the content digest of what it retrieved plus the
      ## recorded destination set").
    body*: string
    integrity*: string
      ## The other half: a self-describing `blake3:<hex>` digest over the
      ## retrieved bytes, computed AFTER retrieval.

var metadataFetchAttemptCount {.threadvar.}: int
  ## How many times this thread has ATTEMPTED to reach a metadata destination.
  ##
  ## Attempts, not successes, and the distinction is the whole value of the
  ## counter. Corpus case NLF-GEN-7 requires a pinned build to attempt no
  ## metadata fetch; a counter incremented on success would read zero for a
  ## build that tried and failed, which is the exact outcome the case must
  ## distinguish from "never tried". It is incremented before the socket is
  ## touched, so a connection refused still counts.

proc metadataFetchAttempts*(): int =
  ## The running attempt count for this thread. Read by NLF-GEN-7.
  metadataFetchAttemptCount

proc resetMetadataFetchAttempts*() =
  metadataFetchAttemptCount = 0

proc indexShardOf*(packageName: string): string =
  ## The shard a package name falls in, under the first-letter partition.
  ##
  ## Lowercased, and a name that does not start with an ASCII letter lands in
  ## `_`. A partition function that could answer "no shard" would leave a
  ## package whose metadata is reachable but whose index entry is not.
  if packageName.len == 0: return "_"
  let c = packageName[0]
  if c in {'a'..'z'}: $c
  elif c in {'A'..'Z'}: $char(int(c) + 32)
  else: "_"

proc metadataObjectUrl*(endpoint: string; kind: MetadataObjectKind;
                        subject: string): string =
  ## The URL of one metadata object under `endpoint`.
  ##
  ## One naming rule, used by both the planner and the executor, so a plan
  ## cannot name an object the executor would look for somewhere else. The
  ## `subject` is the object's key within its kind: a package name for
  ## `mokVersionList`, a shard letter for `mokIndexShard`, `<package>@<version>`
  ## for `mokAcquisitionRecord`, and empty for the two repository-wide kinds.
  let base = endpoint.strip(leading = false, chars = {'/'})
  case kind
  of mokRootManifest: base & "/repository.manifest"
  of mokIndexShard: base & "/index/" & subject & ".shard"
  of mokVersionList: base & "/" & subject & ".versions"
  of mokAcquisitionRecord: base & "/acquisition/" & subject & ".acquisition"
  of mokCuratorSnapshotIndex: base & "/snapshots.index"
  of mokUpstreamArchive: base & "/" & subject & ".sha256"

proc metadataObjectUrl*(endpoint, packageName: string): string =
  ## Back-compatible spelling for the one kind NLF-M5 shipped.
  ##
  ## Kept so a caller that only ever wanted a version list does not have to
  ## name the kind, and so the NLF-M5 URL shape is provably unchanged: this
  ## delegates rather than re-deriving, which is the difference between "the
  ## shape is the same" and "the shape looks the same".
  metadataObjectUrl(endpoint, mokVersionList, packageName)

proc metadataObjectFileName*(kind: MetadataObjectKind;
                             subject: string): string =
  ## Where wave 1 lands one retrieved object, relative to the metadata
  ## directory. Mirrors the URL's kind separation so two kinds that happen to
  ## share a subject cannot collide on disk.
  case kind
  of mokRootManifest: "repository.manifest"
  of mokIndexShard: "index-" & subject & ".shard"
  of mokVersionList: subject & ".versions"
  of mokAcquisitionRecord:
    "acquisition-" & subject.replace('/', '_').replace('@', '_') &
      ".acquisition"
  of mokCuratorSnapshotIndex: "snapshots.index"
  of mokUpstreamArchive:
    "upstream-" & subject.replace('/', '_').replace('@', '_') & ".archive"

proc isEnumerationKind*(kind: MetadataObjectKind): bool =
  ## Whether a §5.7 interval filter can apply to this kind at all.
  ##
  ## Only the version list is an enumeration. The other four are documents, and
  ## a document has no members to filter, so its observation is a whole-content
  ## read. Stating this as a predicate rather than as a `case` inside the path
  ## set keeps "which kinds are enumerable" in one place — the question
  ## materiality must not answer twice.
  kind == mokVersionList

proc metadataDestinationOf*(endpoint: string): string =
  ## The tracked fetch destination a fetch against `endpoint` declares —
  ## scheme, host, port and path prefix, per the amendment's "A destination is
  ## named by scheme, host, optional port, and optional path prefix … so that
  ## 'this edge may reach the package index at `https://index.example/`' is
  ## expressible without granting the host generally."
  endpoint.strip(leading = false, chars = {'/'}) & "/"

proc renderVersionList*(versions: openArray[string]): string =
  ## The canonical on-the-wire body for a version-metadata record.
  result = ""
  for v in versions:
    result.add(v & "\n")

proc parseVersionList*(body: string): seq[string] =
  ## Read a version-metadata record. Blank lines and `#` comments are ignored;
  ## order is preserved as published.
  result = @[]
  for raw in body.splitLines():
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    result.add(line)

proc fetchMetadataObject*(url: string): RetrievedMetadata =
  ## Retrieve one metadata object over the IN-PROCESS fetch path.
  ##
  ## `Binary-Caches.md` (cited by §5.6) notes that "the main `repro` binary
  ## links TLS specifically so its embedded `substituteInProcess` →
  ## `http_pool` path can reach an `https://` cache while realizing a solved
  ## graph". This is the second consumer of that path and the reason it must
  ## be the same one: a metadata fetch has no solved tool available to it.
  ##
  ## The attempt is counted BEFORE the socket is opened, so a build that tried
  ## and failed is distinguishable from one that never tried.
  inc metadataFetchAttemptCount
  let pool = newHttpPool(maxConnections = 4)
  try:
    let resp =
      try:
        pool.getEntireBody(url)
      except CatchableError as err:
        raise newException(MetadataFetchError,
          "metadata fetch failed for " & url & ": " & err.msg)
    if resp.statusCode != 200:
      raise newException(MetadataFetchError,
        "metadata fetch for " & url & " returned HTTP " & $resp.statusCode)
    var body = newString(resp.body.len)
    for i, b in resp.body:
      body[i] = char(b)
    RetrievedMetadata(url: url, body: body,
      integrity: narStyleTreeMultihash(@[(path: "body", content: body)]))
  finally:
    pool.close()

const
  MaxMetadataRedirects* = 3
    ## How many redirects ``fetchMetadataObjectIfPublished`` follows. A
    ## download page that hands over to a forge's release, which hands over to
    ## its content host, takes two.
  MaxRedirectedBodyBytes = 64 * 1024
    ## A digest file is one line. Nothing larger is read from a host that a
    ## redirect chose.
  RedirectStatuses = [301, 302, 303, 307, 308]
    ## https://www.rfc-editor.org/rfc/rfc9110#section-15.4

proc shownText*(text: string): string =
  ## ``text`` that a server chose, for a message: every character that is not
  ## printable ASCII replaced, and cut to a length it cannot choose.
  const Longest = 300
  result = text
  for ch in result.mitems:
    if ch notin {' '..'~'}: ch = '?'
  if result.len > Longest:
    result = result[0 ..< Longest] & "..."

proc shownUrl(url: string): string =
  ## ``url`` for a message: ``shownText`` without its query and fragment (a
  ## content host's signature is in the query) and user information.
  result = url
  let cut = result.find({'?', '#'})
  if cut >= 0: result.setLen(cut)
  let scheme = result.find("://")
  if scheme >= 0:
    let authority = scheme + 3
    var stop = result.find('/', authority)
    if stop < 0: stop = result.len
    let at = result.rfind('@', authority, stop - 1)
    if at >= authority:
      result = result[0 ..< authority] & result[at + 1 .. ^1]
  result = shownText(result)

proc redirectTarget(current, location: string): string =
  ## The absolute URL that ``location`` names in a redirect of ``current``, a
  ## URL ``asRequested`` spelled
  ## (https://www.rfc-editor.org/rfc/rfc9110#section-10.2.2). The text is
  ## joined and nothing else: ``std/uri``'s ``combine`` drops user information
  ## and resolves dot segments its own way, so what is checked would not be
  ## what the server named. ``asRequested`` does the normalizing.
  var scheme = 0
  while scheme < location.len and
      location[scheme] in {'a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.'}:
    inc scheme
  if scheme > 0 and scheme < location.len and location[scheme] == ':':
    return location
  if location.startsWith("//"):
    return current[0 .. current.find(':')] & location
  let path = current.find('/', current.find("://") + 3)
  if location.startsWith("/"):
    return current[0 ..< path] & location
  let query = current.find('?')
  let resource = if query >= 0: current[0 ..< query] else: current
  if location.startsWith("?"):
    return resource & location
  resource[0 .. resource.rfind('/')] & location

proc asRequested(url: string): string =
  ## ``url`` spelled from the parts ``destinationGrants`` compared: the
  ## normalized origin and path, then the query. What is requested is then
  ## what was checked, however another parser would read ``url``. "" when it
  ## cannot be requested.
  let target = requestTarget(url)
  let origin = normalizedUrl(url)
  if target.len == 0 or origin.len == 0: return ""
  let query = target.find('?')
  origin & (if query >= 0: target[query .. ^1] else: "")

proc resourcePath(url: string): string =
  let query = url.find('?')
  if query >= 0: url[0 ..< query] else: url

proc hidesSeparator(url: string): bool =
  ## Whether the path of ``url`` has a character that a server may decode into
  ## a separator after the path was compared with a declared prefix. Asked of
  ## the whole path, so a target that has one inside the prefix is refused too.
  let path = url.resourcePath
  for hidden in ["%2F", "%5C", "%25", ";"]:
    if hidden in path: return true

proc fileNameOf(url: string): string =
  let path = url.resourcePath
  path[path.rfind('/') + 1 .. ^1]

proc fetchMetadataObjectIfPublished*(url: string;
                                     tracked: openArray[string]):
    tuple[published: bool; retrieved: RetrievedMetadata] =
  ## ``fetchMetadataObject``, with two differences.
  ##
  ## An object the server says does not exist (HTTP 404 or 410) is answered
  ## ``published = false`` instead of raising. For a caller probing which of
  ## several objects upstream publishes; every other failure still raises,
  ## because "the network failed" must not read as "upstream has no such
  ## object". The answer may come after a redirect: an upstream that moved its
  ## downloads redirects for every name, published or not. It counts only from
  ## an address that still names the file; a content host whose addresses name
  ## something else has lost an object that is published. ``retrieved.url`` is
  ## then the address that gave the answer.
  ##
  ## And a redirect is followed under a policy, because what is fetched here
  ## becomes a pin, so whoever serves it is trusted: at most
  ## ``MaxMetadataRedirects``, to ``https`` only, and only to a URL that
  ## ``tracked`` grants (``destinationGrants``, the rule of the fetch edge's
  ## declared destinations). Any other target is refused before anything is
  ## sent to it, by a message that names it.
  var current = asRequested(url)
  if current.len == 0 or not destinationGrants(tracked, current):
    raise newException(MetadataFetchError,
      "metadata fetch for " & shownUrl(url) &
      " refused: it is not under a destination this fetch declares (" &
      tracked.join(", ") & ")")
  var requested: seq[string]
  let pool = newHttpPool(maxConnections = 4)
  try:
    while true:
      requested.add(current)
      inc metadataFetchAttemptCount
      var body = ""
      var buffer = newSeq[byte](32768)
      let resp =
        try:
          pool.streamGet(current,
            proc(chunk: openArray[byte]) =
              for b in chunk: body.add(char(b)),
            buffer, maxBodyBytes = MaxRedirectedBodyBytes)
        except CatchableError as err:
          # The pool's message may spell the whole URL; this one is ours.
          raise newException(MetadataFetchError,
            "metadata fetch failed for " & shownUrl(current) & ": " &
            shownText(err.msg.replace(current, shownUrl(current))))
      if resp.statusCode in RedirectStatuses:
        let refused = "metadata fetch for " & shownUrl(url) & " refused: " &
          shownUrl(current) & " redirects "
        if resp.location.len == 0:
          raise newException(MetadataFetchError, refused & "without a target")
        let target = redirectTarget(current, resp.location)
        let next = asRequested(target)
        if not next.startsWith("https://") or next.hidesSeparator:
          raise newException(MetadataFetchError, refused & "to " &
            shownUrl(target) & ", which is not a usable https URL")
        if not destinationGrants(tracked, next):
          raise newException(MetadataFetchError, refused & "to " &
            shownUrl(next) & ", which is not under a destination this fetch " &
            "declares (" & tracked.join(", ") & ")")
        if next in requested:
          raise newException(MetadataFetchError, refused & "back to " &
            shownUrl(next) & ", which was already requested")
        if requested.len > MaxMetadataRedirects:
          raise newException(MetadataFetchError, refused & "to " &
            shownUrl(next) & ", the redirect after the " &
            $MaxMetadataRedirects & " that are followed")
        current = next
        continue
      if resp.statusCode in [404, 410] and
          current.fileNameOf == requested[0].fileNameOf:
        return (published: false,
          retrieved: RetrievedMetadata(url: shownUrl(current)))
      if resp.statusCode != 200:
        raise newException(MetadataFetchError,
          "metadata fetch for " & shownUrl(url) & " returned HTTP " &
          $resp.statusCode & (if requested.len == 1: "" else: " from " &
          shownUrl(current)))
      return (published: true, retrieved: RetrievedMetadata(url: url,
        body: body,
        integrity: narStyleTreeMultihash(@[(path: "body", content: body)])))
  finally:
    pool.close()
