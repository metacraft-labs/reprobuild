## Workspace bundles (reprobuild-pm Workspace-Bundles.md): create, publish
## and restore a bundle of a workspace selection's Nix dev-shell closure, its
## source checkouts and its native store, so a fresh machine can work on it
## with no evaluation, build or clone.
##
## Layout under `<out>/<bundle>/` (§5):
##   <system>/latest.json            every half's manifest
##   <system>/restore.sh             the bootstrap for a machine without repro
##   <system>/nix/<id>/              part-NNNN, registration, nix.json
##   <system>/native-store/<id>/     part-NNNN, native-store.json
##   sources/<id>/                   part-NNNN, sources.json

import std/[json, os, posix, strutils, tempfiles, times]
import repro_core/ambient_execution
import repro_local_store/store_bundle
import repro_bundle/[exec, select, nix_half, sources_half, bootstrap, github,
                    transfer, signing]

export exec.BundleError, select.BundleMember, select.resolveMembers,
  select.nativeSelection, nix_half.NixHalf, nix_half.NixHalfOptions,
  sources_half.SourcesHalf, transfer.curlQuote, transfer.downloadConfig,
  transfer.download, transfer.bundleToken, transfer.TokenVariable,
  bootstrap.renderSetupScript, signing.signerKeyLines, signing.SignatureSuffix

type
  CreateOptions* = object
    workspaceRoot*: string
    selector*: string
    outDir*: string
    name*: string
    nix*: bool
    sources*: bool
    native*: bool
    nixOptions*: NixHalfOptions
    nativeRoots*: BundleRoots
      ## Store and action-cache roots plus any extra workspace roots; the
      ## workspace root itself is always added.
    devEnvs*: seq[FrozenDevEnv]
    level*: int
    partSize*: int64
    signKey*: string
      ## An OpenSSH private key: when set, `latest.json` and `restore.sh`
      ## are signed with it (Workspace-Bundles.md §7.2).

  HalfReport* = object
    kind*: string
    id*: string
    dir*: string          ## relative to the bundle directory
    reused*: bool
    compressedBytes*: int64
    unpackedBytes*: int64

  CreateReport* = object
    bundleDir*: string
    system*: string
    latestPath*: string
    restoreScript*: string
    signatures*: seq[string]  ## the `.sig` files written, with `signKey`
    halves*: seq[HalfReport]
    members*: seq[BundleMember]
    unpackedBytes*: int64
    nativeProjectDirs*: seq[string]
      ## The project directories the native-store half's closure found
      ## (`BundleClosure.projectDirs`); empty without that half.

  RestoreOptions* = object
    source*: string        ## bundle directory or URL, or a latest.json
    workspaceDir*: string  ## default: the workspace path recorded at create
    nixRoot*: string       ## "/" in production; another root in tests
    staging*: string       ## default: /dev/shm when it fits, else /var/tmp
    parallel*: int
    activate*: bool
    activationFile*: string
      ## default: /etc/profile.d/zz-repro-bundle.sh as root, else
      ## ${XDG_CONFIG_HOME:-~/.config}/repro-bundle/activate.sh
    bashrcFile*: string    ## default: /etc/bash.bashrc as root, else ~/.bashrc
    profileFile*: string
      ## the login profile that sources a user's activation file (default,
      ## when `activationFile` is defaulted too: the first of
      ## ~/.bash_profile, ~/.bash_login, ~/.profile that exists, else
      ## ~/.profile); root's is /etc/profile.d itself
    token*: string
      ## A private source's bearer token (`bundleToken`), sent only to the
      ## source's own host (Workspace-Bundles.md §7.1).
    signerKeys*: string
      ## A file of the publisher's OpenSSH public keys: when set,
      ## `latest.json` must carry a signature by one of them (§7.2).
    afterBootstrap*: bool
    latestSha256*: string  ## when set, the only latest.json accepted
      ## (`restore.sh` passes the one it was generated beside)
    storeRoot*: string
    actionCacheRoot*: string
    importNative*: proc (partsDir: string; manifest: JsonNode;
                         bundleId: string): ImportReport
      ## Supplied by the CLI so the native half is imported with the roots
      ## and allow-file handling of `repro store import`. `manifest` is the
      ## half's transport manifest as inlined in the `latest.json` this
      ## restore read, and `bundleId` the `<id>` of the half's directory
      ## there. The importer must take the manifest from `manifest`, not from
      ## `partsDir` (`ImportOptions.manifest`), and refuse one naming another
      ## id (`ImportOptions.bundleId`), before anything is written.

  RestoreReport* = object
    restored*: seq[string]
    alreadyPresent*: seq[string]
    workspaceDir*: string
    primaryEnv*: string
    frozenDevEnv*: string
    activationFile*: string
    bashrcFile*: string
    profileFile*: string
    notes*: seq[string]
    native*: ImportReport
    phaseSeconds*: seq[tuple[phase: string, seconds: float]]

const
  LatestName* = "latest.json"
  RestoreScriptName* = "restore.sh"
  NativeHalfDir* = "native-store"
  NativeManifestName* = "native-store.json"
  BundleSchema* = "reprobuild.workspace-bundle.v1"
  SpaceMarginBytes = 1'i64 shl 30

proc hostSystem*(): string =
  ## The Nix system string, from uname: no evaluation on the restoring side.
  var u: Utsname
  discard uname(u)
  let machine = $cast[cstring](addr u.machine[0])
  let sys = ($cast[cstring](addr u.sysname[0])).toLowerAscii()
  let arch = (if machine == "arm64": "aarch64" else: machine)
  arch & "-" & (if sys == "darwin": "darwin" else: sys)

# ---------------------------------------------------------------------------
# create
# ---------------------------------------------------------------------------

proc createBundle*(opts: CreateOptions): CreateReport =
  let ws = normalizedPath(absolutePath(opts.workspaceRoot))
  let members = resolveMembers(ws, opts.selector)
  result.members = members
  let name = (if opts.name.len > 0: opts.name else: opts.selector)
  let bundleDir = normalizedPath(absolutePath(opts.outDir)) / name
  result.bundleDir = bundleDir
  result.system = hostSystem()
  let systemDir = bundleDir / result.system
  createDir(systemDir)
  var memberPaths = newJArray()
  for m in members:
    if m.checkedOut: memberPaths.add(%m.relPath)
  var latest = newJObject()
  latest["schema"] = %BundleSchema
  latest["name"] = %name
  latest["selector"] = %opts.selector
  latest["system"] = %result.system
  latest["workspace_dir"] = %ws
  latest["members"] = memberPaths
  latest["created"] = %now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")
  let producer = localProducer()
  latest["repro"] = %*{"version": producer.version,
    "revision": producer.revision}
  # What the restoring machine must provide at these absolute paths
  # (docs/workspace-bundles.md, "Reading a bundle before restoring it");
  # filled in as the halves are made.
  var provision = %*{"workspaceDir": ws}
  var halves = newJObject()
  var nixHalf: NixHalf
  var hasNix = false
  if opts.nix:
    var no = opts.nixOptions
    if no.level == 0: no.level = opts.level
    if no.partSize == 0: no.partSize = opts.partSize
    let (h, reused) = createNixHalf(members, systemDir, no)
    nixHalf = h
    hasNix = true
    provision["nixStore"] = %"/nix/store"
    result.halves.add(HalfReport(kind: "nix", id: h.id,
      dir: result.system / NixHalfDir / h.id, reused: reused,
      compressedBytes: h.compressedBytes, unpackedBytes: h.unpackedBytes))
    var node = h.toJson
    node["dir"] = %(result.system / NixHalfDir / h.id)
    halves["nix"] = node
  if opts.sources:
    let (h, reused) = createSourcesHalf(ws, members, bundleDir, opts.level,
      opts.partSize)
    result.halves.add(HalfReport(kind: "sources", id: h.id,
      dir: SourcesHalfDir / h.id, reused: reused,
      compressedBytes: h.compressedBytes, unpackedBytes: h.unpackedBytes))
    var node = h.toJson
    node["dir"] = %(SourcesHalfDir / h.id)
    halves["sources"] = node
  if opts.native:
    var roots = opts.nativeRoots
    if ws notin roots.workspaceRoots:
      roots.workspaceRoots.insert(ws, 0)
    # The selection, not the whole workspace root (docs/workspace-bundles.md,
    # "What a bundle of a selection carries"):
    # every checkout under it that the selector did not name is excluded.
    # The store and the action cache are walked by their own rules.
    let selection = nativeSelection(ws, members,
      [normalizedPath(absolutePath(roots.storeRoot)),
       normalizedPath(absolutePath(roots.actionCacheRoot))])
    let closure = computeClosure(roots, opts.devEnvs, selection)
    result.nativeProjectDirs = closure.projectDirs
    provision["storeRoot"] = %closure.roots.storeRoot
    provision["actionCacheRoot"] = %closure.roots.actionCacheRoot
    provision["workspaceRoots"] = %closure.roots.workspaceRoots
    let id = bundleIdOf(closure)
    let rel = result.system / NativeHalfDir / id
    let dir = bundleDir / rel
    var reused = fileExists(dir / NativeManifestName)
    if not reused:
      let partial = dir & ".partial"
      removeDir(partial)
      var eo = defaultExportOptions(partial)
      if opts.level > 0: eo.zstdLevel = opts.level
      if opts.partSize > 0: eo.partSize = opts.partSize
      discard exportBundle(closure, eo)
      removeDir(dir)
      moveDir(partial, dir)
    var node = parseJson(readFile(dir / NativeManifestName))
    result.halves.add(HalfReport(kind: "native-store", id: id, dir: rel,
      reused: reused, compressedBytes: node{"compressedBytes"}.getBiggestInt(),
      unpackedBytes: node{"unpackedBytes"}.getBiggestInt()))
    node["dir"] = %rel
    halves["native_store"] = node
  if halves.len == 0:
    bundleFail("nothing to bundle: every half was turned off")
  latest["provision"] = provision
  latest["halves"] = halves
  for h in result.halves: result.unpackedBytes += h.unpackedBytes
  latest["unpacked_bytes"] = %result.unpackedBytes
  # The bootstrap is written last: it is what a session fetches first, and
  # it names only halves that are complete.
  result.latestPath = systemDir / LatestName
  # A signature from an earlier create would no longer match.
  removeFile(systemDir / LatestName & SignatureSuffix)
  removeFile(systemDir / RestoreScriptName & SignatureSuffix)
  let latestText = pretty(latest) & "\n"
  writeFile(result.latestPath & ".partial", latestText)
  moveFile(result.latestPath & ".partial", result.latestPath)
  result.restoreScript = systemDir / RestoreScriptName
  # restore.sh carries this latest.json's hash, and its handoff refuses any
  # other (§7, §9).
  writeFile(result.restoreScript & ".partial",
    renderRestoreScript(latest, hasNix, nixHalf, sha256Hex(latestText)))
  setFilePermissions(result.restoreScript & ".partial",
    {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpGroupExec,
     fpOthersRead, fpOthersExec})
  moveFile(result.restoreScript & ".partial", result.restoreScript)
  if opts.signKey.len > 0:
    for f in [result.latestPath, result.restoreScript]:
      signFile(opts.signKey, f)
      result.signatures.add(f & SignatureSuffix)

# ---------------------------------------------------------------------------
# inspect (docs/store-bundles.md §7)
# ---------------------------------------------------------------------------

const InspectSchema* = "reprobuild.bundle-inspect.v1"

proc isUrl(s: string): bool =
  ## A source fetched with curl. Plain `http://` is not one: `refuseHttp`
  ## turns it away first.
  s.startsWith("https://") or s.startsWith("file://")

proc refuseHttp(source: string) =
  ## Nothing in a bundle is signed: the parts are checked against hashes
  ## from the same place they come from. A plain `http://` source would let
  ## anyone on the path choose them, so it is refused outright (curl itself
  ## is told the same, `CurlProtocols`, for redirects).
  if source.toLowerAscii().startsWith("http://"):
    bundleFail("refusing the plain http:// source " & source &
      ": a bundle is fetched over https:// (or from a directory, a file:// " &
      "URL or a github: source)")

proc inspectJsonOf(v: VerifiedContents): JsonNode =
  let c = v.closure
  result = %*{
    "schema": InspectSchema,
    "kind": "native-store",
    "producer": {"version": c.producer.version,
      "revision": c.producer.revision},
    "provision": {"storeRoot": c.roots.storeRoot,
      "actionCacheRoot": c.roots.actionCacheRoot,
      "workspaceRoots": %c.roots.workspaceRoots},
    "selection": {"exclude": %c.selection.excluded,
      "include": %c.selection.included},
    "bundleId": v.bundleId,
    "halves": {"native_store": v.bundleId}}

proc inspectBundle*(source: string): JsonNode =
  ## What a machine must provide to restore the bundle at `source` (a local
  ## directory or `file://` URL): the roots to provision, the producing
  ## `repro` and the selection, read from the native half's verified
  ## `contents`. Writes nothing anywhere.
  var path = source
  if path.startsWith("file://"):
    path = path["file://".len .. ^1]
  if isUrl(path) or isGithubSource(path):
    bundleFail("inspect reads a local bundle directory; fetch " & source &
      " first, or read its latest.json")
  path = normalizedPath(absolutePath(path))
  if fileExists(path / NativeManifestName):
    return inspectJsonOf(readVerifiedContents(path, NativeManifestName))
  var systemDir = ""
  if fileExists(path / LatestName):
    systemDir = path
  elif fileExists(path / hostSystem() / LatestName):
    systemDir = path / hostSystem()
  elif dirExists(path):
    for kind, d in walkDir(path):
      if kind == pcDir and fileExists(d / LatestName):
        if systemDir.len > 0:
          bundleFail(path & " holds bundles for several systems; name one " &
            "of them, e.g. " & d)
        systemDir = d
  if systemDir.len == 0:
    bundleFail("no bundle at " & path & " (neither " & NativeManifestName &
      " nor <system>/" & LatestName & ")")
  let latest =
    try: parseJson(readFile(systemDir / LatestName))
    except JsonParsingError as e:
      bundleFail("malformed " & systemDir / LatestName & ": " & e.msg)
  if latest{"schema"}.getStr() != BundleSchema:
    bundleFail("unsupported bundle schema " & latest{"schema"}.getStr())
  let bundleDir = systemDir.parentDir
  let halves = latest{"halves"}
  if halves.isNil or halves.kind != JObject:
    bundleFail(systemDir / LatestName & " lists no halves")
  var members = newJArray()
  for m in latest{"members"}.getElems(): members.add(m)
  result = %*{
    "schema": InspectSchema,
    "kind": "workspace",
    "name": latest{"name"}.getStr(),
    "selector": latest{"selector"}.getStr(),
    "system": latest{"system"}.getStr(),
    "members": members,
    "producer": (if latest.hasKey("repro"): latest["repro"] else: newJNull()),
    "provision": {"workspaceDir": latest{"workspace_dir"}.getStr()},
    "selection": {"exclude": newJArray(), "include": newJArray()},
    "halves": newJObject()}
  for kind, node in halves:
    result["halves"][kind] = %node{"id"}.getStr(
      node{"bundleId"}.getStr())
  if halves.hasKey("nix"):
    result["provision"]["nixStore"] = %"/nix/store"
  if halves.hasKey("native_store"):
    let node = halves["native_store"]
    let rel = node{"dir"}.getStr()
    if rel.len == 0 or rel.isAbsolute or ".." in rel.split('/'):
      bundleFail("latest.json names an unusable native half directory: " &
        rel.escape)
    let v = readVerifiedContents(bundleDir / rel, NativeManifestName)
    if v.bundleId != rel.extractFilename:
      bundleFail("the native half in " & rel & " has contents of bundle " &
        v.bundleId)
    let native = inspectJsonOf(v)
    # The verified values win over the unverified JSON.
    result["producer"] = native["producer"]
    for key in ["storeRoot", "actionCacheRoot", "workspaceRoots"]:
      result["provision"][key] = native["provision"][key]
    result["selection"] = native["selection"]
    result["bundleId"] = %v.bundleId
    result["halves"]["native_store"] = %v.bundleId

# ---------------------------------------------------------------------------
# restore
# ---------------------------------------------------------------------------


proc freeBytes*(path: string): int64 =
  ## Free space on the filesystem holding `path` (or its nearest existing
  ## ancestor).
  var p = normalizedPath(absolutePath(path))
  while p.len > 1 and not dirExists(p): p = p.parentDir
  var st: Statvfs
  if statvfs(p.cstring, st) != 0:
    return high(int64)
  int64(st.f_bavail) * int64(st.f_frsize)

type
  SourceKind = enum skDir, skUrl, skGithub
  Source = object
    kind: SourceKind
    base: string          ## directory or URL of the bundle (skDir, skUrl)
    gh: GithubSource      ## skGithub
    token: string         ## a private source's bearer token (§7.1)
    name: string          ## the source as given, for messages

proc isHalfId(s: string): bool =
  s.len == 32 and s.allCharsInSet({'0' .. '9', 'a' .. 'f'})

proc checkHalfDir*(node: JsonNode; key, system: string): string =
  ## The half's `dir` from the unsigned latest.json, refused unless it is
  ## exactly the directory §5 lays that half out in: `<system>/nix/<id>`,
  ## `sources/<id>` or `<system>/native-store/<id>`, with `<system>` the
  ## system the bundle was read for and `<id>` 32 lowercase hex digits. It
  ## is joined onto the bundle's base, a staging directory and curl's
  ## config, so anything else (`..`, `/`, a quote, a newline) could reach
  ## outside the bundle (Workspace-Bundles.md §7 step 2, §9).
  let rel = node{"dir"}.getStr()
  let prefix = (case key
    of "nix": system & "/" & NixHalfDir & "/"
    of "sources": SourcesHalfDir & "/"
    of "native_store": system & "/" & NativeHalfDir & "/"
    else: "")
  if prefix.len == 0 or not rel.startsWith(prefix) or
      not isHalfId(rel[prefix.len .. ^1]):
    bundleFail("refusing the " & key & " half's directory " & rel.escape &
      ": expected " & prefix & "<32 lowercase hex digits>")
  rel

proc fetchHalf(src: Source; staging: string; node: JsonNode;
               manifestName: string; parts: seq[BundlePart];
               extra: seq[string]; fetchManifest: bool; parallel: int): string =
  ## A directory holding the half's files: the half itself for a local
  ## bundle, otherwise a staging directory they were downloaded into. The
  ## half's `dir` was checked by `checkHalfDir` before anything was written.
  let rel = node["dir"].getStr()
  if src.kind == skDir:
    return src.base / rel
  result = staging / extractFilename(rel)
  createDir(result)
  var wanted: seq[string]
  for p in parts: wanted.add(p.file)
  wanted.add(extra)
  if fetchManifest: wanted.add(manifestName)
  case src.kind
  of skUrl:
    var urls: seq[tuple[url, dest: string]]
    for f in wanted:
      urls.add((src.base & "/" & rel & "/" & f, result / f))
    download(urls, parallel, src.token, source = src.name)
  of skGithub:
    let files = halfFiles(manifestName, parts, extra)
    var jobs: seq[tuple[path, gitRef, dest: string]]
    for f in wanted:
      jobs.add((f, githubRefOf(src.gh.bundle, rel, files, f), result / f))
    githubDownload(src.gh.repo, jobs, parallel, src.token)
  of skDir: discard

proc readLatest(source, system: string; staging: string;
                expectedSha256 = ""; token = ""; signerKeys = ""):
    tuple[src: Source; latest: JsonNode] =
  ## The bundle's latest.json, read once. With `expectedSha256` (restore.sh's
  ## `--latest-sha256`), any other latest.json is refused before a field of
  ## it is used: the caller holds the parsed copy and never reads the source's
  ## latest.json again (Workspace-Bundles.md §7, §9). With `signerKeys`, so
  ## is one that does not carry a signature by one of those keys (§7.2).
  ## `token` is sent to the source's own host only (§7.1).
  var text = ""
  var signature = ""
  var keys: seq[string]
  if signerKeys.len > 0:
    let keysText =
      try: readFile(signerKeys)
      except IOError as e:
        bundleFail("cannot read the signer keys " & signerKeys & ": " & e.msg)
    keys = signerKeyLines(keysText)
  if keys.len > 0: discard requireExe("ssh-keygen")
  let expected = expectedSha256.toLowerAscii()
  if expected.len > 0 and (expected.len != 64 or
      not expected.allCharsInSet({'0' .. '9', 'a' .. 'f'})):
    bundleFail("--latest-sha256 must be 64 hex digits, got " &
      expectedSha256.escape)
  refuseHttp(source)
  if isGithubSource(source):
    let gh = parseGithubSource(source, token)
    result.src = Source(kind: skGithub, gh: gh, token: token, name: source)
    let dest = staging / LatestName
    githubDownload(gh.repo, @[(gh.bundle & "/" & system & "/" & LatestName,
      gh.gitRef, dest)], 1, token)
    text = readFile(dest)
    if keys.len > 0:
      # A signature that cannot be read is no signature, refused below.
      try:
        githubDownload(gh.repo, @[(gh.bundle & "/" & system & "/" &
          LatestName & SignatureSuffix, gh.gitRef, dest & SignatureSuffix)],
          1, token)
        signature = readFile(dest & SignatureSuffix)
      except BundleError, IOError: discard
  else:
    var base = source.strip(chars = {'/'}, leading = false)
    var latestRef = base / system / LatestName
    if base.endsWith(".json"):
      latestRef = base
      base = base.parentDir.parentDir
    if base.startsWith("file://"):
      base = base["file://".len .. ^1]
      latestRef = latestRef["file://".len .. ^1]
    if isUrl(base):
      result.src = Source(kind: skUrl, base: base, token: token, name: source)
      let dest = staging / LatestName
      download(@[(base & "/" & system & "/" & LatestName, dest)], 1, token,
        source = source)
      text = readFile(dest)
      if keys.len > 0:
        # A signature that cannot be read is no signature, refused below.
        try:
          download(@[(base & "/" & system & "/" & LatestName &
            SignatureSuffix, dest & SignatureSuffix)], 1, token,
            source = source)
          signature = readFile(dest & SignatureSuffix)
        except BundleError, IOError: discard
    else:
      result.src = Source(kind: skDir, base: base, name: source)
      if not fileExists(latestRef):
        bundleFail("no bundle at " & latestRef)
      text = readFile(latestRef)
      if keys.len > 0 and fileExists(latestRef & SignatureSuffix):
        signature = readFile(latestRef & SignatureSuffix)
  if keys.len > 0:
    let scratch = privateScratchDir("repro-bundle-verify-")
    defer: removeScratchDir(scratch)
    verifySignature(text, signature, keys, scratch,
      LatestName & " from " & source)
  if expected.len > 0 and sha256Hex(text) != expected:
    bundleFail("refusing " & LatestName & " from " & source & ": its SHA-256 " &
      "is " & sha256Hex(text) & ", not the " & expected & " of the " &
      LatestName & " restore.sh was made from. It changed after restore.sh " &
      "was fetched: a publish landed in between (run restore.sh again), or " &
      "something else wrote to the bundle's source")
  result.latest = parseJson(text)
  if result.latest{"schema"}.getStr() != BundleSchema:
    bundleFail("unsupported bundle schema " & result.latest{"schema"}.getStr())

proc chooseStaging(explicit: string; compressed: int64): string =
  if explicit.len > 0:
    createDir(explicit)
    return explicit
  if dirExists("/dev/shm") and compressed * 2 < freeBytes("/dev/shm"):
    return createTempDir("repro-bundle-", "", "/dev/shm")
  createTempDir("repro-bundle-", "", (if dirExists("/var/tmp"): "/var/tmp"
                                      else: getTempDir()))

proc ensureZstdOnPath(h: NixHalf) =
  ## The base image has no zstd; the Nix half carries one.
  if uncontrolledFindExe("zstd").len == 0 and
      fileExists(h.zstd / "bin" / "zstd"):
    putEnv("PATH", h.zstd / "bin" & ":" & getEnv("PATH"))

proc restoringUser(): string =
  let name = getEnv("USER", getEnv("LOGNAME"))
  (if name.len > 0: name & " (uid " & $geteuid() & ")"
   else: "uid " & $geteuid())

proc nixWriteProblem*(nixRoot: string): string =
  ## "" when this user can write the Nix store and Nix's state directory a
  ## Nix half is restored into (`nixRoot`, "/" in production), or create
  ## them; otherwise what cannot be written, by whom (Workspace-Bundles.md
  ## §7.3). Checked before anything is downloaded.
  let rooted = nixRoot.len > 0 and nixRoot != "/"
  let store = (if rooted: nixRoot / "nix" / "store" else: "/nix/store")
  let state = (if rooted: nixRoot / "nix" / "var" / "nix"
               else: getEnv("NIX_STATE_DIR", "/nix/var/nix"))
  var dirs = @[store, state]
  if dirExists(state / "db"): dirs.add(state / "db")
  for dir in dirs:
    var p = dir
    while p.len > 1 and not dirExists(p): p = p.parentDir
    if access(p.cstring, W_OK) != 0:
      return (if p == dir: dir & " is not writable"
              else: dir & " does not exist and cannot be created (" & p &
                " is not writable)") & " by " & restoringUser() &
        ": a Nix half is restored into a store its restorer can write, " &
        "so restore as root, or as the owner of a single-user Nix " &
        "installation; a multi-user (daemon) store takes root"
  ""

proc loginProfileOf(home: string): string =
  ## The login profile bash reads for a user: the first of these that
  ## exists, else a new ~/.profile.
  for name in [".bash_profile", ".bash_login", ".profile"]:
    if fileExists(home / name): return home / name
  home / ".profile"

proc sourceOnce(startup, file: string) =
  ## One marked line in `startup` that sources `file`; none added when it
  ## is there already.
  let marker = "# repro bundle activation: " & file
  let current = (if fileExists(startup): readFile(startup) else: "")
  if marker in current: return
  createDir(startup.parentDir)
  var f = open(startup, fmAppend)
  defer: f.close()
  f.write((if current.len > 0 and not current.endsWith("\n"): "\n" else: "") &
    marker & "\n[ -f " & quoteShell(file) & " ] && . " & quoteShell(file) &
    "\n")

proc restoreBundle*(opts: RestoreOptions): RestoreReport =
  var phaseStart = epochTime()
  template phase(name: string) =
    let now = epochTime()
    result.phaseSeconds.add((name, now - phaseStart))
    phaseStart = now
  let system = hostSystem()
  let probeDir = createTempDir("repro-bundle-latest-", "")
  defer: removeDir(probeDir)
  let (src, latest) = readLatest(opts.source, system, probeDir,
    opts.latestSha256, opts.token, opts.signerKeys)
  let halves = latest["halves"]
  # §7 step 2: every half's directory is checked before anything is fetched
  # or written, the halves already present included. A half this restorer
  # does not know is never read, so it is not checked either.
  for key in ["nix", "sources", "native_store"]:
    if halves.hasKey(key):
      discard checkHalfDir(halves[key], key, system)
  let ws = (if opts.workspaceDir.len > 0:
              normalizedPath(absolutePath(opts.workspaceDir))
            else: latest["workspace_dir"].getStr())
  result.workspaceDir = ws
  if halves.hasKey("native_store") and ws != latest["workspace_dir"].getStr():
    bundleFail("this bundle has a native-store half, which only restores at " &
      "the workspace path it was made at (" & latest["workspace_dir"].getStr() &
      "), not " & ws)
  let nixRoot = (if opts.nixRoot.len > 0: opts.nixRoot else: "/")
  # What is still to do, and its size.
  var nixHalf: NixHalf
  var needNix, needSources = false
  var sourcesHalf: SourcesHalf
  if halves.hasKey("nix"):
    nixHalf = parseNixHalf(halves["nix"])
    needNix = not opts.afterBootstrap and not nixHalf.nixHalfPresent(nixRoot)
    if not needNix: result.alreadyPresent.add("nix")
  if halves.hasKey("sources"):
    sourcesHalf = parseSourcesHalf(halves["sources"])
    needSources = not sourcesHalf.sourcesPresent(ws)
    if not needSources: result.alreadyPresent.add("sources")
  let needNative = halves.hasKey("native_store")
  # Its part names are checked here, with the other halves', before any
  # half is fetched (§7 step 2).
  let nativeParts = (if needNative:
                       parsePartsJson(halves["native_store"]["parts"])
                     else: @[])
  var nixBytes, wsBytes, compressed = 0'i64
  if needNix:
    nixBytes += nixHalf.unpackedBytes
    compressed += nixHalf.compressedBytes
  if needSources:
    wsBytes += sourcesHalf.unpackedBytes
    compressed += sourcesHalf.compressedBytes
  if needNative:
    wsBytes += halves["native_store"]{"unpackedBytes"}.getBiggestInt()
    compressed += halves["native_store"]{"compressedBytes"}.getBiggestInt()
  # §7 step 1, before anything is written.
  let nixTarget = (if nixRoot == "/": "/nix" else: nixRoot)
  if needNix and freeBytes(nixTarget) < nixBytes + SpaceMarginBytes:
    bundleFail("not enough disk for the Nix half: it unpacks to " &
      $(nixBytes shr 20) & " MiB and " & nixTarget & " has " &
      $(freeBytes(nixTarget) shr 20) & " MiB free (1 GiB margin required)")
  if wsBytes > 0 and freeBytes(ws.parentDir) < wsBytes + SpaceMarginBytes:
    bundleFail("not enough disk for the workspace halves: they unpack to " &
      $(wsBytes shr 20) & " MiB and " & ws.parentDir & " has " &
      $(freeBytes(ws.parentDir) shr 20) & " MiB free (1 GiB margin required)")
  # §7.3: a store this user cannot write is reported now, not after a
  # download of the whole half.
  if needNix:
    let problem = nixWriteProblem(nixRoot)
    if problem.len > 0:
      bundleFail("cannot restore the Nix half, nothing was downloaded: " &
        problem)
  phase("plan")
  let remote = src.kind != skDir
  let staging = (if remote: chooseStaging(opts.staging, compressed) else: "")
  defer:
    if staging.len > 0 and opts.staging.len == 0: removeDir(staging)
  let parallel = (if opts.parallel > 0: opts.parallel else: 16)
  if halves.hasKey("nix"):
    ensureZstdOnPath(nixHalf)
  if needNix:
    let dir = fetchHalf(src, staging, halves["nix"], NixManifestName,
      nixHalf.parts, @[nixHalf.registration.file], false, parallel)
    phase("download nix")
    restoreNixHalf(nixHalf, dir, nixRoot)
    if remote: removeDir(dir)
    result.restored.add("nix")
    phase("restore nix")
  if needSources:
    let dir = fetchHalf(src, staging, halves["sources"], SourcesManifestName,
      sourcesHalf.parts, @[], false, parallel)
    phase("download sources")
    let membersOnly = restoreSourcesHalf(sourcesHalf, dir, ws)
    if membersOnly: result.notes.add("workspace root already checked out; " &
      "restored the member checkouts only")
    if remote: removeDir(dir)
    result.restored.add("sources")
    phase("restore sources")
  if needNative:
    if opts.importNative == nil:
      bundleFail("this bundle has a native-store half and no importer")
    let node = halves["native_store"]
    # The half's manifest is the copy inlined in the `latest.json` read
    # above, never its `native-store.json` in the source, which is neither
    # downloaded nor read: the parts are held to the hashes `latest.json`
    # lists, and the manifest's id to the id naming the half's directory,
    # which pins its `contents` (Workspace-Bundles.md §7 step 5,
    # Store-Bundles.md §5 step 2).
    let dir = fetchHalf(src, staging, node, NativeManifestName,
      nativeParts, @[], false, parallel)
    phase("download native-store")
    let nativeId = extractFilename(node["dir"].getStr())
    result.native = opts.importNative(dir, node, nativeId)
    if result.native.bundleId != nativeId:
      bundleFail("the native-store half imported bundle " &
        result.native.bundleId & ", not " & nativeId &
        ", the one latest.json names")
    if remote: removeDir(dir)
    if result.native.skippedExtraction: result.alreadyPresent.add("native-store")
    else: result.restored.add("native-store")
    phase("restore native-store")
  # §7 step 6.
  if halves.hasKey("nix"):
    for s in nixHalf.shells:
      if s.name == nixHalf.primary: result.primaryEnv = s.env
  for env in result.native.devEnvs:
    if result.frozenDevEnv.len == 0: result.frozenDevEnv = env.scriptPath
  if opts.activate:
    # §7 step 6, §7.3: root activates every user's shells through /etc; any
    # other user activates their own, through files in their home.
    let asRoot = geteuid() == 0
    let home = getEnv("HOME")
    if not asRoot and home.len == 0 and (opts.activationFile.len == 0 or
        opts.bashrcFile.len == 0):
      bundleFail("cannot activate the bundle for " & restoringUser() &
        ": HOME is not set, and only root activates through /etc")
    let configHome = getEnv("XDG_CONFIG_HOME", home / ".config")
    let file = (if opts.activationFile.len > 0: opts.activationFile
                elif asRoot: "/etc/profile.d/zz-repro-bundle.sh"
                else: configHome / "repro-bundle" / "activate.sh")
    # A login shell may read both the profile file and bash.bashrc; the guard
    # applies it once.
    var text = "# Written by `repro bundle restore --activate`.\n" &
      "[ -n \"${__REPRO_BUNDLE_ACTIVE:-}\" ] && return 0 2>/dev/null\n" &
      "export __REPRO_BUNDLE_ACTIVE=1\n"
    if result.primaryEnv.len > 0:
      text.add(". " & quoteShell(result.primaryEnv) & "\n")
      # The dev shell's own hook, as `nix develop` runs it: the captured
      # environment assigns `shellHook` but never runs it (the capture drops
      # its `eval` line), and a flake may export variables there, such as
      # tool paths a test suite needs. Its output is discarded, and its
      # failure does not end the shell.
      text.add("if [ -n \"${shellHook:-}\" ]; then eval \"$shellHook\" " &
        ">/dev/null 2>&1 || true; fi\n")
    if result.frozenDevEnv.len > 0:
      text.add("[ -f " & quoteShell(result.frozenDevEnv) & " ] && . " &
        quoteShell(result.frozenDevEnv) & "\n")
    createDir(file.parentDir)
    writeFile(file, text)
    result.activationFile = file
    # Claude Code's tool shells are not login shells: they never read
    # /etc/profile.d, but they read /etc/bash.bashrc. One marked line there.
    # A user's activation file is read by nothing on its own: one marked
    # line in ~/.bashrc and one in their login profile.
    let bashrc = (if opts.bashrcFile.len > 0: opts.bashrcFile
                  elif asRoot: "/etc/bash.bashrc"
                  else: home / ".bashrc")
    sourceOnce(bashrc, file)
    result.bashrcFile = bashrc
    # An activation file named by the caller is sourced from a login
    # profile only when one is named too.
    let profile = (if opts.profileFile.len > 0: opts.profileFile
                   elif asRoot or opts.activationFile.len > 0: ""
                   else: loginProfileOf(home))
    if profile.len > 0:
      sourceOnce(profile, file)
      result.profileFile = profile

# ---------------------------------------------------------------------------
# publish (§6)
# ---------------------------------------------------------------------------

type PublishOptions* = object
  bundleDir*: string     ## `<out>/<bundle>`
  target*: string        ## `s3://bucket/prefix`
  endpoint*: string      ## e.g. https://<account>.r2.cloudflarestorage.com
  region*: string
  parallel*: int

type PublishReport* = object
  uploaded*: seq[string]
  skipped*: seq[string]
  baseUrl*: string

proc s3Base(opts: PublishOptions): tuple[url, bucket, prefix: string] =
  if not opts.target.startsWith("s3://"):
    bundleFail("--to must be s3://BUCKET[/PREFIX], got " & opts.target)
  let rest = opts.target["s3://".len .. ^1].strip(chars = {'/'})
  let slash = rest.find('/')
  let bucket = (if slash < 0: rest else: rest[0 ..< slash])
  let prefix = (if slash < 0: "" else: rest[slash + 1 .. ^1])
  let region = (if opts.region.len > 0: opts.region else: "us-east-1")
  let endpoint = (if opts.endpoint.len > 0: opts.endpoint.strip(chars = {'/'})
                  else: "https://s3." & region & ".amazonaws.com")
  (endpoint & "/" & bucket & (if prefix.len > 0: "/" & prefix else: ""),
   bucket, prefix)

proc authConfig(opts: PublishOptions): string =
  ## curl's per-transfer signing options. `next` in a curl config resets
  ## them, so every transfer block carries its own copy. The credentials go
  ## into curl's config on stdin: never on a command line, never on disk.
  let ak = getEnv("AWS_ACCESS_KEY_ID")
  let sk = getEnv("AWS_SECRET_ACCESS_KEY")
  if ak.len == 0 or sk.len == 0:
    bundleFail("publishing needs AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY " &
      "in the environment")
  let region = (if opts.region.len > 0: opts.region else: "us-east-1")
  result = "user = " & curlQuote(ak & ":" & sk) & "\n" &
    "aws-sigv4 = " & curlQuote("aws:amz:" & region & ":s3") & "\n"
  let token = getEnv("AWS_SESSION_TOKEN")
  if token.len > 0:
    result.add("header = " & curlQuote("x-amz-security-token: " & token) &
      "\n")

proc curlS3(opts: PublishOptions; blocks: seq[string];
            extraArgs: seq[string] = @[]): seq[tuple[code: int, url: string]] =
  ## Run one transfer per block (in parallel when there are several) and
  ## return each transfer's HTTP status, so a failed transfer cannot hide
  ## behind another's success.
  let auth = authConfig(opts)
  var cfg = ""
  for i, b in blocks:
    if i > 0: cfg.add("next\n")
    cfg.add(auth & b & "write-out = \"%{http_code} %{url}\\n\"\n")
  let r = runTool(requireExe("curl"), @["-sS", "--retry", "3"] & extraArgs &
    @["-K", "-"], stdinData = cfg)
  for line in r.output.splitLines():
    let sp = line.find(' ')
    if sp > 0:
      try: result.add((parseInt(line[0 ..< sp]), line[sp + 1 .. ^1]))
      except ValueError: discard
  if result.len != blocks.len:
    bundleFail("curl reported " & $result.len & " of " & $blocks.len &
      " transfers (exit " & $r.code & "): " & r.errors.strip())

proc remoteExists(opts: PublishOptions; url: string): bool =
  let r = curlS3(opts, @["url = " & curlQuote(url) &
    "\nhead\noutput = \"/dev/null\"\n"])
  r[0].code in 200 .. 299

proc uploadFiles(opts: PublishOptions; files: seq[tuple[path, url: string]];
                 cacheControl, contentType: string) =
  if files.len == 0: return
  var blocks: seq[string]
  for (path, url) in files:
    blocks.add("upload-file = " & curlQuote(path) & "\nurl = " &
      curlQuote(url) & "\n" &
      "header = " & curlQuote("Cache-Control: " & cacheControl) & "\n" &
      "header = " & curlQuote("Content-Type: " & contentType) & "\n" &
      "output = \"/dev/null\"\n")
  let results = curlS3(opts, blocks, @["--parallel", "--parallel-max",
    $(if opts.parallel > 0: opts.parallel else: 16)])
  # A transfer that failed (a dropped connection reports HTTP 0) is retried
  # once, alone; one that fails again stops the publish, before any manifest
  # naming it is written.
  var retry: seq[string]
  for i, (code, url) in results:
    if code notin 200 .. 299:
      retry.add(blocks[i])
  for b in retry:
    let (code, url) = curlS3(opts, @[b])[0]
    if code notin 200 .. 299:
      bundleFail("upload of " & url & " failed: HTTP " & $code)

proc publishBundle*(opts: PublishOptions): PublishReport =
  ## Halves first, each manifest last within its half and skipped when the
  ## remote already has it; then each system's latest.json, then its
  ## restore.sh. A reader never sees a manifest naming missing parts.
  let dir = normalizedPath(absolutePath(opts.bundleDir))
  if not dirExists(dir):
    bundleFail("no bundle directory " & dir)
  if opts.target.startsWith("github:"):
    # §6.1: orphan branches of a GitHub repository, pushed with the caller's
    # own git credentials.
    let repo = opts.target["github:".len .. ^1].strip(chars = {'/'})
    if repo.count('/') != 1:
      bundleFail("--to must be github:OWNER/REPO, got " & opts.target)
    let bundle = extractFilename(dir)
    var halves: seq[tuple[rel, manifest: string]]
    var latestFiles: seq[tuple[path, rel: string]]
    for kind, sysDir in walkDir(dir):
      if kind != pcDir: continue
      let sysName = extractFilename(sysDir)
      if sysName == SourcesHalfDir:
        for k, d in walkDir(sysDir):
          if k == pcDir and fileExists(d / SourcesManifestName):
            halves.add((sysName / extractFilename(d), SourcesManifestName))
        continue
      for (sub, manifest) in [(NixHalfDir, NixManifestName),
                              (NativeHalfDir, NativeManifestName)]:
        if dirExists(sysDir / sub):
          for k, d in walkDir(sysDir / sub):
            if k == pcDir and fileExists(d / manifest):
              halves.add((sysName / sub / extractFilename(d), manifest))
      for f in [LatestName, LatestName & SignatureSuffix, RestoreScriptName,
                RestoreScriptName & SignatureSuffix]:
        if fileExists(sysDir / f):
          latestFiles.add((sysDir / f, bundle / sysName / f))
    let r = publishGithub(dir, bundle, repo, halves, latestFiles)
    result.uploaded = r.pushed
    result.skipped = r.skipped
    result.baseUrl = "github:" & repo & "/" & bundle
    return
  let (base, _, _) = s3Base(opts)
  let bundleUrl = base & "/" & extractFilename(dir)
  result.baseUrl = bundleUrl
  var halfDirs: seq[tuple[rel, manifest: string]]
  for kind, sysDir in walkDir(dir):
    if kind != pcDir: continue
    let sysName = extractFilename(sysDir)
    if sysName == SourcesHalfDir:
      for k, d in walkDir(sysDir):
        if k == pcDir and fileExists(d / SourcesManifestName):
          halfDirs.add((sysName / extractFilename(d), SourcesManifestName))
      continue
    for (sub, manifest) in [(NixHalfDir, NixManifestName),
                            (NativeHalfDir, NativeManifestName)]:
      if dirExists(sysDir / sub):
        for k, d in walkDir(sysDir / sub):
          if k == pcDir and fileExists(d / manifest):
            halfDirs.add((sysName / sub / extractFilename(d), manifest))
  for (rel, manifest) in halfDirs:
    let remote = bundleUrl & "/" & rel
    if remoteExists(opts, remote & "/" & manifest):
      result.skipped.add(rel)
      continue
    var files: seq[tuple[path, url: string]]
    for k, f in walkDir(dir / rel):
      let n = extractFilename(f)
      if k == pcFile and n != manifest and not n.startsWith("."):
        files.add((f, remote & "/" & n))
    let immutable = "public, max-age=31536000, immutable"
    uploadFiles(opts, files, immutable, "application/octet-stream")
    uploadFiles(opts, @[(dir / rel / manifest, remote & "/" & manifest)],
      immutable, "application/json")
    result.uploaded.add(rel)
  for kind, sysDir in walkDir(dir):
    if kind != pcDir or not fileExists(sysDir / LatestName): continue
    let sysRel = extractFilename(sysDir)
    uploadFiles(opts, @[(sysDir / LatestName,
      bundleUrl & "/" & sysRel & "/" & LatestName)], "no-cache",
      "application/json")
    # Each signature right after its file (§6, §7.2): a reader whose reads
    # straddle this publish is refused and reads again.
    for f in [LatestName & SignatureSuffix, RestoreScriptName,
              RestoreScriptName & SignatureSuffix]:
      if fileExists(sysDir / f):
        uploadFiles(opts, @[(sysDir / f, bundleUrl & "/" & sysRel & "/" & f)],
          "no-cache", (if f == RestoreScriptName: "text/x-shellscript"
                       else: "text/plain"))
