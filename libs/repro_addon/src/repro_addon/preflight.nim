## The add-on's read-only preflight.
##
## Before bootstrap writes anything, the preflight inventories the host and
## decides whether the add-on may be installed on it. It follows the
## discipline of the ReproOS Anywhere preflight: it only reads (files,
## ``/proc``, ``statfs``, and ``systemctl --version``), its checks are a
## closed set with ``pass`` / ``fail`` verdicts, and its result is a
## canonical JSON plan identified by its SHA-256. The operator acknowledges
## that digest -- ``repro system addon bootstrap --plan <digest>`` -- not a
## boolean ``--confirm``, and bootstrap recomputes the plan on the host and
## refuses unless it is the same plan, byte for byte.
##
## The plan covers exactly what the decision depends on: the base (os-release
## identity, userspace architecture, PID 1, the systemd version), the host
## identity (so a plan cannot be replayed on another machine), the root
## filesystem type, every check's verdict, the bootstrap binary's digest, the
## trust anchors, and generation 0 (its object list and profile digest).
## Values that change on their own between two reads -- free space, whether
## the root happens to be mounted read-only at this moment -- appear only as
## verdicts, never as numbers, so the digest is stable between the preflight
## and the bootstrap that follows it.
##
## Zero-write is enforced by the gate, not merely claimed here:
## ``e2e_addon_preflight_is_zero_write`` runs this preflight in a guest whose
## disk is write-protected below the guest (QEMU ``readonly=on``) and
## compares the disk image byte for byte afterwards.

import std/[algorithm, json, nativesockets, net, os, posix, strutils, tables, uri]

import repro_core
import repro_infra/addon_diagnostics
from repro_infra/profile import parseSystemProfile, SystemProfile, AddOnSettings
import repro_peer_cache/auth as peerAuth
import repro_peer_cache/pki
import repro_peer_cache/types

import ./cross_prefix
import ./fingerprint
import ./generation0
import ./host_exec
export host_exec.systemdMajor
import ./linux_fs
import ./mutations
import ./store_root
import ./nft_tables
import ./omarchy
import ./omarchy_hook
import ./pacman_db
import ./seams

type
  Verdict* = enum
    vPass = "pass"
    vFail = "fail"

  PreflightCheck* = object
    id*: string
    verdict*: Verdict
    detail*: string

  PreflightInputs* = object
    deploySignersPath*: string     ## "" => empty anchor set
    cachePublishersPath*: string   ## "" => empty anchor set
    cacheUrl*: string              ## "" => no binary cache
    binaryPath*: string            ## "" => /proc/self/exe
    agentTarget*: string           ## "" => no deploy-agent units (A8)
    agentSources*: seq[string]     ## the manifest sources (HTTP(S) URLs)
    profileCompiler*: string       ## "" => source profiles are refused
    agentPollSec*: int             ## 0 => the default fetch timer (A11)
    evidenceSink*: string          ## "" => no Evidence sink (A11): local records only
    evidenceSinkCaPath*: string    ## the sink's host CA certificate (PEM)
    evidenceHeartbeatSec*: int     ## 0 => the default shipping heartbeat
    deferRecipientKey*: bool
      ## Bootstrap creates no recipient key: the host creates its own at its
      ## next boot (``lcLateKey``; spec §6.2 step 3, §6.5.2). An image's
      ## assembly boot sets it, so no image ever holds a recipient key.
    profilePath*: string
      ## The host's first profile, in the canonical text form ``repro infra
      ## apply`` reads (``--profile``); "" for none. The preflight reads its
      ## ``addOn`` stanza -- on an Omarchy base the ``omarchyAccount`` it
      ## must name (spec §6.1, §4.3.2) -- and binds its digest into the plan.
      ## Required on an Omarchy base.

  KeptFile* = object
    ## A file bootstrap keeps as found. A content-pinned input (the signers
    ## file, the tmpfiles fragment, the recipient key pair) is bound into
    ## the plan by its digest and ledgered with it; an agent record (the
    ## sequence floor, the tick files) is rewritten by the deploy agent at
    ## every tick, so it is kept by path with its content unpinned.
    path*: string
    sha256*: string           ## "" when the content is unpinned
    pinned*: bool

  PreBootstrapInputs* = object
    ## Reprobuild's own pre-bootstrap inputs the preflight found on the
    ## host and bootstrap takes over (spec §6.1): a host stood up with the
    ## deploy agent before the add-on bootstraps it already carries them,
    ## and they are not foreign occupants.
    roots*: seq[string]       ## existing directories, parents before children
    keptFiles*: seq[KeptFile] ## files bootstrap leaves as found
    signersFile*: string      ## PreBootstrapSignersPath when kept, else ""
    signersKeys*: seq[string] ## its keys, canonical (parseAnchorKeys)
    recipientKey*: string     ## RecipientKeyPath when kept, else ""
    recipientPublicKey*: string ## the kept key's public half (hex), else ""
    tmpfilesFragment*: string ## PreBootstrapTmpfilesPath when kept, else ""

  OccupancyReport* = object
    inputs*: PreBootstrapInputs
    refused*: seq[string]     ## ``<path>: <why>``, sorted; empty => pass

  PreflightReport* = object
    checks*: seq[PreflightCheck]
    compatible*: bool
    planJson*: string        ## canonical
    digest*: string          ## sha256 of planJson
    binarySha256*: string
    gen0*: seq[OwnObject]
    gen0Inputs*: Gen0Inputs
    rootFsType*: string
    preBootstrap*: PreBootstrapInputs
    archBase*: bool          ## an Arch-family base (spec §6.1)
    snapperConfigs*: seq[string]
      ## The snapper configurations whose ``SUBVOLUME`` is ``/`` (§5.1).
    networkManager*: string
      ## The active network manager (§4.5, §6.1): ``NetworkManager``,
      ## ``systemd-networkd``, ``both``, ``none``, or ``unknown`` when
      ## ``systemctl is-active`` does not answer with exactly one known
      ## state per service (``networkManagerFromIsActive``). Arch bases only.
    omarchy*: OmarchyFacts   ## Omarchy bases only
    omarchyPaths*: OmarchyPathSet
      ## Omarchy bases only: the base layer's ``/etc`` path set (spec
      ## §4.3.2), recorded in the plan with each path's scripts and owners.
    omarchyAccount*: string  ## the profile's, as checked
    omarchyHome*: string
      ## The account's home, once the ``omarchy-hook`` check passed: the
      ## post-update hook goes there (``generation0.Gen0Inputs``).

  OsRelease* = Table[string, string]

  SupportedBase* = object
    id*: string
    versionId*: string
    note*: string

const
  PlanSchema* = "reprobuild.addon.plan.v1"

  SupportedBases* = [
    # The A0 base matrix (decided 2026-10-30): Debian 13 including Raspberry
    # Pi OS 13, and Ubuntu 24.04. Debian 12 is accepted as the source side of
    # the 12 -> 13 release-upgrade gate.
    SupportedBase(id: "debian", versionId: "13", note: "supported"),
    SupportedBase(id: "raspbian", versionId: "13", note: "supported"),
    SupportedBase(id: "ubuntu", versionId: "24.04", note: "supported"),
    # Ubuntu 26.04 joins the matrix with the 24.04 -> 26.04 release-upgrade
    # gate that covers it (spec §6.1, milestone A10).
    SupportedBase(id: "ubuntu", versionId: "26.04", note: "supported"),
    SupportedBase(id: "debian", versionId: "12",
                  note: "release-upgrade source"),
  ]

  SupportedBaseList* = "debian 13, raspbian 13, ubuntu 24.04, ubuntu 26.04; " &
                       "debian 12 as release-upgrade source"
    ## The matrix as one phrase, for refusals.

  SupportedArchitectures* = ["amd64", "arm64", "armhf"]

  ArchFamilyId* = "arch"
    ## The ``os-release`` ``ID`` / ``ID_LIKE`` word of the Arch family:
    ## Arch Linux is ``ID=arch``, Omarchy ``ID=omarchy`` with
    ## ``ID_LIKE=arch`` (spec §6.1).
  ArchMinSystemdMajor* = 258
    ## Arch is a rolling release with no meaningful ``VERSION_ID``; its
    ## matrix row is the systemd and pacman major versions instead (spec
    ## §6.1: initially systemd 258 or later and pacman 7).
  ArchPacmanMajors* = [7]
  ArchBaseRule* = "an Arch-family base (ID=arch, or arch in ID_LIKE) with " &
                  "systemd 258 or later and pacman 7"
    ## The Arch row as one phrase, for refusals.

  MinimumFreeBytes* = 512'u64 * 1024 * 1024

  AddonOwnedRoots* = [ReproRoot, "/etc/repro", "/var/lib/repro", "/run/repro"]

  AgentDir* = "/var/lib/repro/agent"
  ImageAssemblyDir* = "/var/lib/addon-image-assembly"
    ## Present only during the assembly boot of ``repro infra image``
    ## (``image_assemble.AssemblyPayloadDir``): a host that finds it is an
    ## image being built, and creates no recipient key.
  RecipientKeyPath* = AgentDir & "/recipient.key"
  RecipientPubPath* = AgentDir & "/recipient.pub"
  AgentStateDir* = AgentDir & "/state"
    ## The deploy agent's ``--state-dir`` on an add-on host; its sequence
    ## floor lives in ``deploy-agent/`` below it.
  AgentStateRecordsDir* = AgentStateDir & "/deploy-agent"
  AgentStateRecordSuffixes* = [".seq", ".last-tick.json", ".tick-history.jsonl"]
    ## The per-target files the deploy agent keeps there: the monotonic
    ## sequence floor (``agent.nim``), the last tick and the tick history.
  PreBootstrapSignersPath* = "/etc/repro/deploy-manifest-allowed-signers"
    ## The allowed-signers file a pre-bootstrap deploy agent reads.
  PreBootstrapTmpfilesPath* = "/etc/tmpfiles.d/repro-addon-bootstrap.conf"
    ## The tmpfiles fragment a pre-bootstrap stand-up installs so that
    ## ``/run/repro/secrets`` (a tmpfs, §5.3) exists at every boot.
  SecretsRunDir* = "/run/repro/secrets"
  PreBootstrapTmpfilesRules* = [
    @["d", "/run/repro", "0755", "root", "root"],
    @["d", "/run/repro/secrets", "0700", "root", "root"],
  ]
    ## The only rules the kept fragment may hold, in this order (an age
    ## field of ``-`` may follow each). Anything else -- another type, a
    ## wider mode, another owner, another path -- is a refusal: tmpfiles.d
    ## rules run as root at every boot, so a fragment is accepted by its
    ## exact content, never by the paths it names.
  RootOwner* = (uid: 0, gid: 0)

  UnitSearchDirs* = ["/etc/systemd/system", "/run/systemd/system",
                     "/run/systemd/transient", "/run/systemd/generator",
                     "/usr/local/lib/systemd/system", "/usr/lib/systemd/system",
                     "/lib/systemd/system"]

  ReadOnlyRootTypes* = ["squashfs", "iso9660", "erofs"]

# ---------------------------------------------------------------------------
# Canonical JSON: object keys sorted, no insignificant whitespace.
# ---------------------------------------------------------------------------

proc canonical*(n: JsonNode): string =
  case n.kind
  of JObject:
    var keys: seq[string]
    for k in n.keys: keys.add(k)
    keys.sort()
    result = "{"
    for i, k in keys:
      if i > 0: result.add(',')
      result.add(escapeJson(k))
      result.add(':')
      result.add(canonical(n[k]))
    result.add('}')
  of JArray:
    result = "["
    for i, e in n.elems:
      if i > 0: result.add(',')
      result.add(canonical(e))
    result.add(']')
  else:
    result = $n

# ---------------------------------------------------------------------------
# Facts. Each reader is pure over file contents where it can be, so it is
# unit-testable against captured files.
# ---------------------------------------------------------------------------

proc parseOsRelease*(text: string): OsRelease =
  ## os-release(5): ``KEY=value`` lines, values optionally quoted.
  result = initTable[string, string]()
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0 or line[0] == '#': continue
    let eq = line.find('=')
    if eq <= 0: continue
    var v = line[eq + 1 .. ^1]
    if v.len >= 2 and v[0] in {'"', '\''} and v[^1] == v[0]:
      v = v[1 ..< v.len - 1]
    result[line[0 ..< eq]] = v

proc readOsRelease*(): OsRelease =
  for p in ["/etc/os-release", "/usr/lib/os-release"]:
    if fileExists(p):
      return parseOsRelease(readFile(p))
  initTable[string, string]()

proc elfArchitecture*(header: string): string =
  ## The Debian architecture name of an ELF image from its first 52 bytes:
  ## class, ``e_machine`` and, for 32-bit ARM, the hard-float ABI flag.
  ## "" when the header is not one of the base matrix's.
  if header.len < 40 or header[0 .. 3] != "\x7fELF":
    return ""
  let cls = ord(header[4])
  let machine = ord(header[18]) or (ord(header[19]) shl 8)
  case machine
  of 62: (if cls == 2: "amd64" else: "")
  of 183: (if cls == 2: "arm64" else: "")
  of 40:
    if cls != 1: return ""
    let flags = ord(header[36]) or (ord(header[37]) shl 8) or
                (ord(header[38]) shl 16) or (ord(header[39]) shl 24)
    if (flags and 0x400) != 0: "armhf" else: "armel"
  else: ""

proc readHeader(path: string): string =
  var f: File
  if not open(f, path, fmRead):
    return ""
  defer: f.close()
  result = newString(52)
  let n = f.readBuffer(addr result[0], 52)
  result.setLen(max(n, 0))

proc userspaceArchitecture*(): string =
  ## Read from PID 1's image: the kernel's ``uname -m`` reports ``aarch64``
  ## for a 32-bit armhf userspace on a 64-bit Raspberry Pi kernel, and the
  ## add-on's binary must match the userspace, not the kernel.
  result = elfArchitecture(readHeader("/proc/1/exe"))
  if result.len == 0:
    result = elfArchitecture(readHeader("/proc/self/exe"))

proc firstLine(path: string): string =
  try:
    result = readFile(path).splitLines()[0].strip()
  except IOError, OSError, IndexDefect:
    result = ""

proc fstabRootOptions*(text: string): string =
  ## The options field of the fstab entry for ``/``, "" if none.
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0 or line[0] == '#': continue
    let f = line.splitWhitespace()
    if f.len >= 4 and f[1] == "/":
      return f[3]
  ""

proc pathPresent(path: string): bool =
  var st: Stat
  lstat(path.cstring, st) == 0

proc alpmHookNameProblem*(root = "/"): string =
  ## "" when generation 0's ALPM hook can take its name on this base (spec
  ## §7.8; threat model T46, G43): no package ships a hook of that name in
  ## pacman's ``HookDir``s, and nothing is in ``/usr/share/libalpm/hooks``
  ## under it -- a file of the add-on's name in ``/etc/pacman.d/hooks``
  ## would silently disable it (alpm-hooks(5): the first ``HookDir`` that
  ## has a name wins). The add-on's own path must be absent as well
  ## (``generation-0-paths``).
  var owners: Table[string, seq[string]]
  try:
    owners = pacmanOwnersOf(AlpmHookPackagedPaths, root)
  except CatchableError as e:
    return "the pacman database cannot be read to check the ALPM hook's " &
      "name: " & e.msg
  var why: seq[string]
  for p in AlpmHookPackagedPaths:
    if p in owners:
      why.add(p & " is shipped by " & owners[p].join(", "))
    elif p != AlpmHookPath and pathPresent(root.strip(leading = false,
                                                      chars = {'/'}) & p):
      why.add(p & " exists")
  if why.len == 0: return ""
  why.join("; ") & ": the add-on's report-only hook " & AlpmHookPath &
    " would replace a hook of the same name (spec §7.8); remove or rename " &
    "it first"

proc unitDefinedAnywhere(name: string): string =
  for d in UnitSearchDirs:
    if pathPresent(d / name):
      return d / name
  ""

proc anchorText(path: string): string =
  if path.len == 0: "" else: readFile(path)

# ---------------------------------------------------------------------------
# Pre-bootstrap inputs versus foreign occupants (spec §6.1).
# ---------------------------------------------------------------------------

proc inodeKind(path: string): string =
  ## ``dir``, ``file``, ``symlink``, ``other`` or "" when absent. ``lstat``:
  ## a link is reported as one, never followed.
  var st: Stat
  if lstat(path.cstring, st) != 0:
    return ""
  if S_ISLNK(st.st_mode): "symlink"
  elif S_ISDIR(st.st_mode): "dir"
  elif S_ISREG(st.st_mode): "file"
  else: "other"

proc sortedEntries(dir: string): seq[string] =
  for kind, p in walkDir(dir, relative = true, checkDir = false):
    result.add(p)
  result.sort()

proc tmpfilesRules*(text: string): seq[seq[string]] =
  ## Every rule of a tmpfiles.d(5) fragment as its whitespace-separated
  ## fields, comments and blank lines skipped, a trailing ``-`` age field
  ## dropped (it is the default).
  for raw in text.splitLines():
    let line = raw.strip()
    if line.len == 0 or line[0] == '#': continue
    var f = line.splitWhitespace()
    if f.len == 6 and f[5] == "-": f.setLen(5)
    result.add(f)

proc tmpfilesFragmentRefusal*(text: string): string =
  ## "" when ``text`` is exactly the stand-up fragment of spec §6.1
  ## (``PreBootstrapTmpfilesRules``), else why it is refused.
  let rules = tmpfilesRules(text)
  if rules.len != PreBootstrapTmpfilesRules.len:
    return "holds " & $rules.len & " rule(s); the stand-up fragment is " &
           "exactly `d /run/repro 0755 root root -` and `d " &
           SecretsRunDir & " 0700 root root -`"
  for i, r in rules:
    if r != PreBootstrapTmpfilesRules[i]:
      return "rule `" & r.join(" ") & "` is not `" &
             PreBootstrapTmpfilesRules[i].join(" ") & "`"
  ""

proc inspectOccupancy*(hostRoot: string; deploySigners: seq[string];
                       deploySignersGiven: bool;
                       owner = RootOwner): OccupancyReport =
  ## Classify what exists at the add-on's own roots into the pre-bootstrap
  ## inputs bootstrap takes over and the foreign occupants it refuses,
  ## by the closed list of spec §6.1. Reads only; ``hostRoot`` ("" or "/"
  ## for the live host) is prepended to every path so the classification
  ## can be exercised against a fixture tree, and ``owner`` is who every
  ## accepted path must belong to (root on the live host; the test's own
  ## uid on a fixture).
  ##
  ## Shape is not enough: an input is accepted only with the ownership and
  ## mode that make it safe to take over -- every directory ``owner``'s and
  ## not group- or other-writable, every file ``owner``'s and not group- or
  ## other-writable, the recipient key exactly ``0400`` (a key that was
  ## ever wider is refused as compromised, never narrowed) and parseable,
  ## its ``.pub`` its own public half. Bootstrap re-runs this before it
  ## writes, so a refusal here is a refusal before any write.
  ##
  ## ``deploySigners`` are the ``--deploy-signers`` anchors when
  ## ``deploySignersGiven``; a kept signers file must then hold the same
  ## key set, so generation 0's anchors are a re-rendering of it.
  var inputs: PreBootstrapInputs
  var refused: seq[string]
  let prefix = if hostRoot.len == 0 or hostRoot == "/": "" else: hostRoot
  proc hp(p: string): string = prefix & p
  proc refuse(p, why: string) = refused.add(p & ": " & why)

  proc modeOf(p: string): int =
    var st: Stat
    if lstat(hp(p).cstring, st) != 0: -1 else: int(st.st_mode) and 0o7777

  # Ownership and the write bits, the same for every accepted path.
  proc ownedAndUnshared(p: string): bool =
    var st: Stat
    if lstat(hp(p).cstring, st) != 0:
      return false
    if int(st.st_uid) != owner.uid or int(st.st_gid) != owner.gid:
      refuse(p, "owned by " & $st.st_uid & ":" & $st.st_gid & ", not " &
             $owner.uid & ":" & $owner.gid)
      return false
    if (int(st.st_mode) and 0o022) != 0:
      refuse(p, "writable by group or others (mode " &
             toOct(int(st.st_mode) and 0o7777, 4) & ")")
      return false
    true

  # A directory on the list: accepted when it is a real directory, owned
  # and unshared, whose entries are all on its own allowed list
  # (``anyEntry``: the caller judges the entries itself). Returns true
  # when the caller may look inside it.
  proc acceptDir(p: string; allowed: openArray[string];
                 anyEntry = false): bool =
    case inodeKind(hp(p))
    of "": false
    of "dir":
      if not ownedAndUnshared(p):
        return false
      inputs.roots.add(p)
      if not anyEntry:
        for name in sortedEntries(hp(p)):
          if name notin allowed:
            refuse(p & "/" & name, "not a pre-bootstrap input (only " &
                   allowed.join(", ") & " may exist under " & p & ")")
      true
    of "symlink":
      refuse(p, "a symbolic link")
      false
    else:
      refuse(p, "not a directory")
      false

  # A directory on the list that must hold nothing: ``what`` says what an
  # entry in it would be.
  proc acceptEmptyDir(p, what: string) =
    if acceptDir(p, [], anyEntry = true):
      let es = sortedEntries(hp(p))
      if es.len > 0:
        refuse(p, "not empty (" & what & "): " & es.join(", "))

  proc acceptFile(p: string): bool =
    case inodeKind(hp(p))
    of "": false
    of "file": ownedAndUnshared(p)
    of "symlink":
      refuse(p, "a symbolic link")
      false
    else:
      refuse(p, "not a regular file")
      false

  proc keep(p: string; pinned: bool) =
    inputs.keptFiles.add(KeptFile(path: p, pinned: pinned,
      sha256: (if pinned: sha256OfFile(hp(p)) else: "")))

  # /repro: only the empty store root.
  if acceptDir(ReproRoot, ["store"]):
    acceptEmptyDir(StoreRoot, "a store in use")

  # /etc/repro: only the pre-bootstrap signers file.
  if acceptDir("/etc/repro", ["deploy-manifest-allowed-signers"]) and
      acceptFile(PreBootstrapSignersPath):
    var keys: seq[string]
    var err = ""
    try:
      keys = parseAnchorKeys(readFile(hp(PreBootstrapSignersPath)),
                             PreBootstrapSignersPath)
    except CatchableError as e:
      err = e.msg
    if err.len > 0:
      refuse(PreBootstrapSignersPath, "not a deploy-signer anchor file (" &
             err & ")")
    elif deploySignersGiven and keys != deploySigners:
      refuse(PreBootstrapSignersPath, "its " & $keys.len & " signer key(s) " &
             "are not the --deploy-signers anchors (" & $deploySigners.len &
             " key(s)); generation 0 can only re-render the same set")
    else:
      inputs.signersFile = PreBootstrapSignersPath
      inputs.signersKeys = keys
      keep(PreBootstrapSignersPath, pinned = true)

  # /var/lib/repro: an empty system state directory (no generation of an
  # earlier install) and the deploy agent's directory with its key and
  # sequence floor.
  if acceptDir("/var/lib/repro", ["system", "agent"]):
    acceptEmptyDir("/var/lib/repro/system",
                   "generations or state of an earlier install")
    if acceptDir(AgentDir, ["recipient.key", "recipient.pub", "state"]):
      # The key: exactly 0400 and usable. ``acceptFile`` already refused a
      # link, another owner and the write bits; a key readable by group or
      # others may have been read by them, so it is refused as compromised,
      # not narrowed to 0400 (that is why the check is here and not only
      # in the keygen, which bootstrap reaches after it has written).
      if acceptFile(RecipientKeyPath):
        let mode = modeOf(RecipientKeyPath)
        if mode != 0o400:
          refuse(RecipientKeyPath, "mode " & toOct(mode, 4) & ", not 0400: " &
                 "a recipient key readable by group or others is refused " &
                 "as compromised, never narrowed")
        else:
          var pubHex = ""
          var err = ""
          try:
            pubHex = peerAuth.publicKeyHex(peerAuth.derivePublicKey(
              peerAuth.loadPrivateKeyFile(hp(RecipientKeyPath))))
          except CatchableError as e:
            err = e.msg
          if err.len > 0:
            refuse(RecipientKeyPath, "not a usable recipient key (" & err & ")")
          else:
            inputs.recipientKey = RecipientKeyPath
            inputs.recipientPublicKey = pubHex
            keep(RecipientKeyPath, pinned = true)
      if acceptFile(RecipientPubPath):
        if inputs.recipientPublicKey.len == 0:
          refuse(RecipientPubPath, "present without a usable " &
                 RecipientKeyPath & " beside it")
        elif readFile(hp(RecipientPubPath)).strip() != inputs.recipientPublicKey:
          refuse(RecipientPubPath, "is not the public half of " &
                 RecipientKeyPath)
        else:
          keep(RecipientPubPath, pinned = true)
      if acceptDir(AgentStateDir, ["deploy-agent"]) and
          acceptDir(AgentStateRecordsDir, [], anyEntry = true):
        for name in sortedEntries(hp(AgentStateRecordsDir)):
          let p = AgentStateRecordsDir & "/" & name
          var known = false
          for suf in AgentStateRecordSuffixes:
            if name.endsWith(suf): known = true
          if not known:
            refuse(p, "not a deploy-agent record (" &
                   AgentStateRecordSuffixes.join(", ") & ")")
          elif acceptFile(p):
            keep(p, pinned = false)   # rewritten by the agent at every tick

  # /run/repro: only the empty materialised-secrets directory.
  if acceptDir("/run/repro", ["secrets"]):
    acceptEmptyDir(SecretsRunDir, "materialised secrets")

  # The tmpfiles fragment that recreates /run/repro/secrets at boot:
  # accepted only as exactly the stand-up's two rules.
  if acceptFile(PreBootstrapTmpfilesPath):
    let why = tmpfilesFragmentRefusal(readFile(hp(PreBootstrapTmpfilesPath)))
    if why.len > 0:
      refuse(PreBootstrapTmpfilesPath, why)
    else:
      inputs.tmpfilesFragment = PreBootstrapTmpfilesPath
      keep(PreBootstrapTmpfilesPath, pinned = true)

  # Any repro-* unit anywhere in the load path -- as a unit file, a
  # drop-in directory, or a link in a ``.wants`` / ``.requires``
  # directory: an earlier install's or a pre-bootstrap stand-up's agent
  # units, which bootstrap neither adopts nor overwrites.
  for d in UnitSearchDirs:
    if inodeKind(hp(d)) != "dir": continue
    for name in sortedEntries(hp(d)):
      if name.startsWith("repro-"):
        refuse(d & "/" & name, "a repro-* unit; the add-on's units must be " &
               "absent before bootstrap")
      elif (name.endsWith(".wants") or name.endsWith(".requires")) and
          inodeKind(hp(d & "/" & name)) == "dir":
        for link in sortedEntries(hp(d & "/" & name)):
          if link.startsWith("repro-"):
            refuse(d & "/" & name & "/" & link, "a repro-* unit link; the " &
                   "add-on's units must be absent before bootstrap")

  refused.sort()
  result = OccupancyReport(inputs: inputs, refused: refused)

proc renderPreBootstrap*(inputs: PreBootstrapInputs): string =
  ## One line naming what bootstrap will take over, for the check detail.
  var parts: seq[string]
  if inputs.roots.len > 0:
    parts.add($inputs.roots.len & " existing director" &
              (if inputs.roots.len == 1: "y" else: "ies") & " (" &
              inputs.roots.join(", ") & ")")
  if inputs.keptFiles.len > 0:
    var names: seq[string]
    for k in inputs.keptFiles:
      names.add(k.path & (if k.pinned: "" else: " (content unpinned)"))
    parts.add($inputs.keptFiles.len & " kept file(s) (" & names.join(", ") & ")")
  if parts.len == 0: "" else: parts.join("; ")

# ---------------------------------------------------------------------------
# The preflight.
# ---------------------------------------------------------------------------

proc baseMatrixNote*(id, versionId: string): string =
  ## The matrix entry's note for an ``os-release`` ``ID`` / ``VERSION_ID``
  ## pair ("supported", "release-upgrade source"), or "" when the pair is
  ## not in the matrix. Raspberry Pi OS reports ``ID=raspbian`` (with
  ## ``ID_LIKE=debian``) and is its own row.
  for b in SupportedBases:
    if b.id == id and b.versionId == versionId:
      return b.note
  ""

proc rootBtrfsMount*(mountinfo: string): tuple[source, subvol: string] =
  ## The device ``/`` is mounted from and the subvolume path that mount
  ## names, from ``/proc/self/mountinfo`` (proc_pid_mountinfo(5): field 4
  ## is the root of the mount within its filesystem, the field after ``-``
  ## the type, then the source); ("", "") unless ``/`` is a btrfs mount.
  for l in mountinfo.splitLines():
    let f = l.splitWhitespace()
    if f.len < 10 or f[4] != "/": continue
    let sep = f.find("-")
    if sep < 0 or sep + 2 >= f.len: continue
    if f[sep + 1] != "btrfs": return ("", "")
    result = (f[sep + 2], f[3])

proc deviceUuidLink*(source: string; byUuid = "/dev/disk/by-uuid"): string =
  ## ``/dev/disk/by-uuid/<uuid>`` for the block device ``source`` (the link
  ## udev makes for the filesystem on it), or "" when there is none.
  if not source.isAbsolute or not dirExists(byUuid): return ""
  let dev = try: expandFilename(source) except OSError: source
  for kind, p in walkDir(byUuid):
    if kind notin {pcLinkToFile, pcFile, pcLinkToDir}: continue
    let target = try: expandFilename(p) except OSError: continue
    if target == dev: return p
  ""

proc reproSubvolumeMountFor*(mountinfo: string;
                             byUuid = "/dev/disk/by-uuid"): ReproSubvolumeMount =
  ## Where ``/repro``'s subvolume will be on a btrfs root (spec §5.1, AR4):
  ## below the subvolume ``/`` is mounted from, named by the filesystem's
  ## UUID. Empty when ``/`` is not btrfs or its device has no UUID link.
  let m = rootBtrfsMount(mountinfo)
  if m.source.len == 0: return
  let what = deviceUuidLink(m.source, byUuid)
  if what.len == 0: return
  let parent = if m.subvol.len == 0 or m.subvol == "/": "" else: m.subvol
  ReproSubvolumeMount(what: what, subvol: parent & ReproRoot)

proc snapperConfigSubvolume*(configText: string): string =
  ## ``SUBVOLUME`` of a snapper configuration file
  ## (``/etc/snapper/configs/<name>``, shell-style ``KEY="value"``; see
  ## snapper-configs(5)), "" when it names none.
  for raw in configText.splitLines():
    let line = raw.strip()
    if line.startsWith("SUBVOLUME="):
      return line["SUBVOLUME=".len .. ^1].strip(chars = {'"', '\'', ' '})
  ""

proc snapperRootConfigs*(root = "/"): seq[string] =
  ## The names of the snapper configurations for ``/`` (spec §5.1: the
  ## preflight records whether a snapshot tool is configured for the root).
  ## Read from the configuration files; snapper itself is not run.
  let dir = root / "etc/snapper/configs"
  if not dirExists(dir): return
  for kind, p in walkDir(dir):
    if kind notin {pcFile, pcLinkToFile}: continue
    try:
      if snapperConfigSubvolume(readFile(p)) == "/":
        result.add(extractFilename(p))
    except IOError, OSError:
      discard
  result.sort(system.cmp)

proc networkManagerFromIsActive*(output: string): string =
  ## ``systemctl is-active NetworkManager.service systemd-networkd.service``
  ## prints one state per unit, in order (spec §4.5: the manager is the one
  ## whose service is active; configuration files are not evidence).
  ## Anything but one known state per unit reads as ``unknown``: a
  ## systemctl that could not answer is not evidence that neither runs.
  const Known = ["active", "inactive", "failed", "activating",
                 "deactivating", "reloading", "maintenance", "refreshing"]
  var states: seq[string]
  for l in output.splitLines():
    if l.strip().len > 0: states.add(l.strip())
  if states.len != 2 or states[0] notin Known or states[1] notin Known:
    return "unknown"
  let nm = states[0] == "active"
  let nd = states[1] == "active"
  if nm and nd: "both"
  elif nm: "NetworkManager"
  elif nd: "systemd-networkd"
  else: "none"

proc activeNetworkManager*(): string =
  ## The host's active network manager, asked of PID 1 (read-only):
  ## ``NetworkManager``, ``systemd-networkd``, ``both``, ``none``, or
  ## ``unknown`` when systemctl cannot answer (spec §6.1). The preflight
  ## records it; deciding on it is the ``network`` class's, which refuses
  ## anything but ``NetworkManager``.
  try:
    # `is-active` exits non-zero when a unit is not active; its output is
    # still one state per unit.
    let r = runSystemctl(["is-active", "--", "NetworkManager.service",
                          "systemd-networkd.service"])
    networkManagerFromIsActive(r.output)
  except CatchableError:
    "unknown"

proc isArchFamily*(id, idLike: string): bool =
  ## ``ID=arch``, or ``arch`` among the words of ``ID_LIKE`` (spec §6.1).
  id.toLowerAscii() == ArchFamilyId or
    ArchFamilyId in idLike.toLowerAscii().splitWhitespace()

const TestArchMatrixSeam* = "arch-systemd-max-major"
  ## Seam builds only (``seams.nim``): ``/var/lib/repro/system/addon/
  ## test-arch-systemd-max-major`` holding a number makes the Arch row admit
  ## no systemd major above it -- the test matrix of AR6's
  ## ``e2e_arch_addon_unsupported_major_refuses``, which admits only the
  ## major the archive window starts with. The product build has no such
  ## file and no such row.

proc testArchSystemdMaxMajor*(): int =
  ## The test matrix's highest systemd major, 0 when none (always 0 in the
  ## product build).
  let t = seamText("/var/lib/repro/system", TestArchMatrixSeam).strip()
  if t.len == 0: return 0
  try: parseInt(t) except ValueError: 0

proc archMatrixRefusal*(systemdMajor: int; pacmanVersion: string): string =
  ## "" when an Arch-family base's systemd and pacman are in the matrix,
  ## else why not. Arch has no ``VERSION_ID`` row: the two majors are it.
  if systemdMajor < ArchMinSystemdMajor:
    return "systemd " & (if systemdMajor > 0: $systemdMajor else: "(unknown)") &
      " is below the Arch matrix's " & $ArchMinSystemdMajor
  let testMax = testArchSystemdMaxMajor()
  if testMax > 0 and systemdMajor > testMax:
    return "systemd " & $systemdMajor & " is above the test matrix's " &
      $testMax & " (test seam " & TestArchMatrixSeam & ")"
  let pm = pacmanMajor(pacmanVersion)
  if pm notin ArchPacmanMajors:
    return "pacman " & (if pacmanVersion.len > 0: pacmanVersion
                        else: "(not installed)") &
      " is not pacman " & ArchPacmanMajors.join(" or ")
  ""

proc baseMatrixVerdict*(id, versionId, idLike: string; systemdMajor: int;
                        pacmanVersion: string): tuple[ok: bool; detail: string] =
  ## The ``distribution`` check (spec §6.1): a Debian-family row by ``ID`` /
  ## ``VERSION_ID``, or the Arch row by the systemd and pacman majors.
  if isArchFamily(id, idLike):
    let why = archMatrixRefusal(systemdMajor, pacmanVersion)
    if why.len == 0:
      return (true, id & " (Arch family, rolling; systemd " & $systemdMajor &
        ", pacman " & pacmanVersion & ")")
    return (false, "EAddOnUnsupportedBase: ID=" & id & " ID_LIKE=" & idLike &
      ": " & why &
      " (the matrix accepts " & SupportedBaseList & "; and " & ArchBaseRule & ")")
  let note = baseMatrixNote(id, versionId)
  if note.len > 0:
    return (true, id & " " & versionId & " (" & note & ")")
  (false, "EAddOnUnsupportedBase: ID=" & id & " VERSION_ID=" & versionId &
    " is not in the add-on base matrix (" & SupportedBaseList & ")")

proc add(r: var PreflightReport; id: string; ok: bool; detail: string) =
  r.checks.add(PreflightCheck(id: id, verdict: (if ok: vPass else: vFail),
                              detail: detail))

proc urlHostPort(url: string): tuple[host: string; port: int] =
  ## The host and port of an ``http(s)://`` URL; raises on anything else.
  let u = parseUri(url)
  if u.scheme notin ["http", "https"] or u.hostname.len == 0:
    raise newException(ValueError, "not an http(s) URL with a host: " & url)
  result.host = u.hostname
  result.port = if u.port.len > 0: parseInt(u.port)
                elif u.scheme == "https": 443 else: 80

proc isAddressLiteral(host: string): bool =
  var a: IpAddress
  try:
    a = parseIpAddress(host)
    true
  except ValueError:
    false

proc profileCompilerProblem*(compiler: string; timeoutSec = 120;
                             searchPath = ""): string =
  ## Why ``compiler`` (the configured profile compiler) could not compile a
  ## profile on this host, or "": it is asked which Nim and which C
  ## compiler it would use (``deploy-agent compile-profile
  ## --probe-c-compiler``), with the ``PATH`` every profile compile on the
  ## host runs with (``searchPath``; ``ProfileCompilePath`` unless a test
  ## names another) -- so a C compiler the operator installed under
  ## ``/usr/local/bin`` is found here exactly when the compile will find it
  ## (§13 decision 31: the C compiler is the base's, or the one the engine
  ## carries). A compiler that is not there yet is not judged: a test bed
  ## installs its stand-in after the bootstrap, and an operator may install
  ## the engine afterwards.
  if not fileExists(compiler):
    return ""
  # §7.9 (the glibc exception): an engine cross-built for this host runs
  # only on a glibc at least its sysroot's. Judged first and by name: on an
  # older glibc the probe below would only report the loader's refusal.
  let glibc = crossPrefixGlibcProblem(compiler, hostGlibcVersion())
  if glibc.len > 0:
    return glibc
  let path = if searchPath.len > 0: searchPath else: ProfileCompilePath
  try:
    let r = runHostTool([compiler, "deploy-agent", "compile-profile",
                         "--probe-c-compiler"], timeoutSec = timeoutSec,
                        path = path)
    if r.exitCode != 0:
      # The remedy first, the compiler's own words after it on lines of
      # their own, unchanged and last: callers (and tests) read its final
      # line as what it reported.
      return "a host that compiles profiles needs a C compiler (install " &
        "one from the distribution, such as gcc); the profile compiler " &
        "reported:\n" & r.output.strip()
  except CatchableError as e:
    return e.msg
  ""

proc resolveAgentInputs*(target: string; sources: seq[string];
                         cacheUrl, profileCompiler: string): AgentUnitsInputs =
  ## The deploy agent's part of generation 0. Every origin -- each manifest
  ## source and the cache -- becomes addresses for ``IPAddressAllow=``; a
  ## host name is resolved here and pinned in the fetch unit's hosts file.
  if target.len == 0 or sources.len == 0:
    raise newException(ValueError, "the deploy agent needs both --target " &
      "and at least one --manifest source")
  for c in target:
    if c notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.', '_', '-'}:
      raise newException(ValueError, "invalid --target: " & target)
  if profileCompiler.len > 0 and (not profileCompiler.startsWith("/") or
      profileCompiler.find({' ', '"', '#', '\n'}) >= 0):
    raise newException(ValueError, "--profile-compiler must be an absolute " &
      "path without spaces: " & profileCompiler)
  result.target = target
  result.profileCompiler = profileCompiler
  if profileCompiler.len > 0:
    # §13 decision 31: a host that compiles profiles needs a Nim and a C
    # compiler the fetch unit's compile can find.
    let problem = profileCompilerProblem(profileCompiler)
    if problem.len > 0:
      raise newException(ValueError, "--profile-compiler " &
        profileCompiler & " cannot compile a profile on this host: " &
        problem)
  var origins = sources
  if cacheUrl.len > 0: origins.add(cacheUrl)
  for src in sources:
    if src.find({' ', '"', '#', '{', '}', '\\', '\n'}) >= 0:
      raise newException(ValueError, "invalid manifest source: " & src)
    result.sources.add(src)
  for o in origins:
    let (host, _) = urlHostPort(o)
    if isAddressLiteral(host):
      if host notin result.allowedAddresses: result.allowedAddresses.add(host)
      continue
    var found = false
    for ai in [Domain.AF_INET, Domain.AF_INET6]:
      var res: ptr AddrInfo
      try:
        res = getAddrInfo(host, Port(0), ai, SOCK_STREAM, IPPROTO_TCP)
      except OSError:
        continue
      var p = res
      while p != nil:
        let ip = getAddrString(p.ai_addr)
        if ip notin result.allowedAddresses: result.allowedAddresses.add(ip)
        if (ip, host) notin result.hosts: result.hosts.add((ip, host))
        found = true
        p = p.ai_next
      freeAddrInfo(res)
    if not found:
      raise newException(ValueError, "cannot resolve the origin " & host &
        " of " & o & " (the fetch unit's allow-list needs its addresses)")
  result.allowedAddresses.sort()
  result.hosts.sort()

proc resolveEvidenceInputs*(sink, caPath: string;
                            heartbeatSec: int): EvidenceUnitsInputs =
  ## The Evidence sink's part of generation 0 (spec §10.4): ``sink`` is
  ## ``<address>:<port>`` (``[<v6>]:<port>``) -- an address, because the
  ## shipping unit's egress allow-list takes addresses and it has no DNS --
  ## and ``caPath`` the sink's host CA, which is pinned: its host id is the
  ## only sink the shipping unit will talk to.
  let colon = sink.rfind(':')
  if colon <= 0:
    raise newException(ValueError, "--evidence-sink must be <address>:<port>: " &
      sink)
  var host = sink[0 ..< colon]
  if host.startsWith("[") and host.endsWith("]"): host = host[1 .. ^2]
  if not isAddressLiteral(host):
    raise newException(ValueError, "--evidence-sink must name an IP address " &
      "(the shipping unit resolves no names): " & sink)
  try: result.sinkPort = parseInt(sink[colon + 1 .. ^1])
  except ValueError:
    raise newException(ValueError, "--evidence-sink has no valid port: " & sink)
  if result.sinkPort <= 0 or result.sinkPort > 65535:
    raise newException(ValueError, "--evidence-sink port out of range: " & sink)
  result.sinkAddress = host
  if caPath.len == 0:
    raise newException(ValueError, "--evidence-sink needs --evidence-sink-ca " &
      "(the sink's host CA certificate, pinned)")
  let pem = try: readFile(caPath)
            except IOError, OSError:
              raise newException(ValueError, "cannot read " & caPath)
  let der = try: certPemToDer(pem)
            except CatchableError as e:
              raise newException(ValueError, caPath & ": not a PEM " &
                "certificate: " & e.msg)
  if not findIsCa(der):
    raise newException(ValueError, caPath & " is not a CA certificate (the " &
      "sink's host-ca.crt)")
  result.sinkCaPem = pem
  result.sinkHostId = $derivePeerIdFromPublicKey(certPublicKey(der))
  if heartbeatSec < 0:
    raise newException(ValueError, "--heartbeat-interval must be positive")
  result.heartbeatSec = heartbeatSec

proc binaryStaticCheck*(binary: string): tuple[ok: bool; detail: string] =
  ## The preflight's ``addon-binary-static`` check: ``binary`` is the static
  ## add-on image (``isStaticElf``: no program interpreter).
  let isStatic = when mutated("bootstrap-accepts-dynamic"): true
                 else: isStaticElf(binary)
  (isStatic,
   if isStatic: "the add-on binary is statically linked"
   else: "the add-on binary is dynamically linked (it has a program " &
     "interpreter); bootstrap with the static add-on image")

proc runPreflight*(inp: PreflightInputs): PreflightReport =
  ## Inventory the host and compute the plan. Writes nothing.
  when mutated("preflight-writes"):
    # FALSIFYING MUTATION (see mutations.nim): a preflight that writes, and
    # swallows the error when it cannot -- so only observing the write, not
    # the preflight's exit status, can catch it.
    try:
      writeFile("/var/lib/repro-addon-preflight-was-here", "x")
    except IOError, OSError:
      discard
  let binary = if inp.binaryPath.len > 0: inp.binaryPath else: "/proc/self/exe"
  result.binarySha256 = sha256OfFile(binary)
  # Only the static add-on image is installed (§13 decision 174, enforced
  # at bootstrap by A9 review round 19): the units generation 0 renders run
  # the binary that bootstraps, and the dynamic engine needs the host's
  # loader and libc, which a release upgrade replaces. An agent-only host
  # never re-points (its ticks skip it), so a dynamic engine installed here
  # would stay.
  let sc = binaryStaticCheck(binary)
  result.add("addon-binary-static", sc.ok, sc.detail)

  # Root: the add-on is installed by root, and only root can read the
  # facts below (PID 1's image, /var/lib).
  let isRoot = geteuid() == 0
  result.add("root-privilege", isRoot,
    if isRoot: "running as root" else: "the preflight must run as root")

  # Base distribution.
  let osr = readOsRelease()
  let id = osr.getOrDefault("ID")
  let versionId = osr.getOrDefault("VERSION_ID")
  let idLike = osr.getOrDefault("ID_LIKE")
  let archFamily = isArchFamily(id, idLike)
  var systemd = 0
  try:
    let v = runSystemctl(["--version"])
    if v.exitCode == 0: systemd = systemdMajor(v.output)
  except HostToolMissing:
    systemd = 0
  # On Arch the matrix row is the systemd and pacman majors (spec §6.1);
  # pacman's version is read from its local database, never by running it.
  let pacmanVersion =
    if archFamily: pacmanInstalledVersion("pacman") else: ""
  let baseVerdict = baseMatrixVerdict(id, versionId, idLike, systemd,
                                      pacmanVersion)
  result.add("distribution", baseVerdict.ok, baseVerdict.detail)

  # Architecture of the userspace.
  let arch = userspaceArchitecture()
  result.add("architecture", arch in SupportedArchitectures,
    if arch.len > 0: arch else: "unrecognised userspace architecture")

  # PID 1 must be systemd.
  let pid1 = firstLine("/proc/1/comm")
  let booted = dirExists("/run/systemd/system")
  let isSystemd = pid1 == "systemd" and booted and systemd > 0
  result.add("init-system", isSystemd,
    if isSystemd: "systemd " & $systemd & " is PID 1"
    else: "PID 1 is '" & pid1 & "'" &
          (if booted: "" else: ", /run/systemd/system is absent") &
          "; the add-on needs systemd as PID 1")

  # Trust anchors: the deploy-manifest signers, and the binary cache with
  # the only publisher keys trusted for it. Parsed before the occupancy
  # pass, which compares a kept signers file against them.
  var signers, publishers: seq[string]
  var anchorsError = ""
  try:
    signers = parseAnchorKeys(anchorText(inp.deploySignersPath),
                              "--deploy-signers")
    publishers = parseAnchorKeys(anchorText(inp.cachePublishersPath),
                                 "--cache-publishers")
    discard renderCachesConf(inp.cacheUrl, publishers)
  except CatchableError as e:
    anchorsError = e.msg

  # What already exists at the add-on's own roots: pre-bootstrap inputs
  # bootstrap takes over, or foreign occupants (spec §6.1).
  let occupancy = inspectOccupancy("", signers, inp.deploySignersPath.len > 0)
  result.preBootstrap = occupancy.inputs
  var signersSource = ""
  if inp.deploySignersPath.len == 0 and anchorsError.len == 0 and
      occupancy.inputs.signersFile.len > 0:
    # No --deploy-signers: the host's own signers file is the anchor set,
    # re-rendered into generation 0's anchors.
    signers = occupancy.inputs.signersKeys
    signersSource = " (from " & occupancy.inputs.signersFile & ")"

  # The root filesystem and /repro.
  var fsType = ""
  var free = 0'u64
  try:
    let fs = statFs("/")
    fsType = fsTypeName(fs.magic)
    free = fs.availableBytes
  except OSError:
    fsType = "unknown"
  result.rootFsType = fsType
  let fstabRo = "ro" in fstabRootOptions(
    if fileExists("/etc/fstab"): readFile("/etc/fstab") else: "").split(',')
  let rootWritable = fsType notin ReadOnlyRootTypes and not fstabRo
  let reproExists = ReproRoot in occupancy.inputs.roots
  result.add("repro-root", rootWritable,
    if rootWritable and reproExists:
      "the existing " & ReproRoot & " (a pre-bootstrap input) is taken over " &
      "on the " & fsType & " root"
    elif rootWritable: "/repro can be created on the " & fsType & " root" &
                     (if fsType == "btrfs": " (as a subvolume)" else: "")
    else: "the root filesystem is read-only by design (" & fsType &
          (if fstabRo: ", fstab mounts / ro" else: "") &
          "); /repro cannot be created and there is no fallback")
  # Arch (spec §5.1, §4.5): whether snapper is configured for `/`, and the
  # active network manager, recorded in the plan. Debian plans keep their
  # bytes: these are read and recorded on an Arch-family base only.
  result.archBase = archFamily
  if archFamily:
    result.snapperConfigs = snapperRootConfigs()
    result.networkManager = activeNetworkManager()

  # The host's first profile (spec §6.1): its `addOn` stanza, and on an
  # Omarchy base the account Omarchy runs as (§4.3.2, §8.5; §13 decision
  # 94). The text is bound into the plan by its digest.
  var profileSha = ""
  var profileError = ""
  if inp.profilePath.len > 0:
    try:
      let text = readFile(inp.profilePath)
      profileSha = sha256Hex(text)
      result.omarchyAccount = parseSystemProfile(text).addOn.omarchyAccount
    except CatchableError as e:
      profileError = inp.profilePath & ": " & e.msg
    result.add("profile", profileError.len == 0,
      if profileError.len > 0: "the profile cannot be read: " & profileError
      else: inp.profilePath & " (sha256 " & profileSha[0 ..< 16] & "...)")
  let omarchyBase = isOmarchyBase(id)
  if omarchyBase:
    result.omarchy = omarchyFacts(osr)
    # The base layer's path set (spec §4.3.2): recorded here and checked
    # by every plan. A set that cannot be read fails the preflight, since
    # an empty one would let every path through.
    result.omarchyPaths = readOmarchyPathSet()
    let verdict = omarchyPathSetCheck(result.omarchyPaths)
    result.add("omarchy-path-set", verdict.ok, verdict.detail)
  if omarchyBase or result.omarchyAccount.len > 0:
    let why =
      if omarchyBase and inp.profilePath.len == 0:
        diagnosticMessage(adBaseLayerOwned, "the base is Omarchy, and the " &
          "preflight needs the host's first profile (--profile <file>) to " &
          "check the `omarchyAccount` it must name (spec §4.3.2, §6.1)")
      elif profileError.len > 0: "the profile cannot be read"
      else: omarchyAccountRefusal(id, result.omarchyAccount)
    result.add("omarchy-account", why.len == 0,
      if why.len > 0: why
      else: "Omarchy runs as " & result.omarchyAccount & "; its hook " &
            "directory is " & omarchyHooksDir(accountHome(
              result.omarchyAccount).home))
    if omarchyBase and why.len == 0:
      # Generation 0's post-update hook (spec §4.3.2; AR6): bootstrap's
      # writer must be able to put it in place -- every directory below the
      # home a real one owned by the account or root and writable by no one
      # else, nothing at the hook's path. The writer checks it all again.
      var problem = ""
      try:
        let t = omarchyHookTarget(result.omarchyAccount)
        result.omarchyHome = t.home
        problem = omarchyHookPathProblem(t)
        if problem.len > 0: result.omarchyHome = ""
      except CatchableError as e:
        problem = e.msg
      result.add("omarchy-hook", problem.len == 0,
        if problem.len > 0: diagnosticMessage(adBaseLayerOwned, problem)
        else: "generation 0 writes the post-update hook " &
              omarchyHookPath(result.omarchyHome))

  result.add("free-space", free >= MinimumFreeBytes,
    if free >= MinimumFreeBytes: "at least 512 MiB free on /"
    else: "less than 512 MiB free on /")

  # Foreign occupants of the add-on's own roots, as distinct from the
  # pre-bootstrap inputs bootstrap takes over.
  let takenOver = renderPreBootstrap(occupancy.inputs)
  result.add("foreign-occupants", occupancy.refused.len == 0,
    if occupancy.refused.len > 0:
      "refused: " & occupancy.refused.join("; ") &
      " (the add-on is installed, or something else owns these paths)"
    elif takenOver.len == 0: "none of " & AddonOwnedRoots.join(", ") & " exists"
    else: "pre-bootstrap inputs taken over: " & takenOver)

  result.add("trust-anchors", anchorsError.len == 0,
    if anchorsError.len > 0: anchorsError
    else: $signers.len & " deploy signer(s)" & signersSource &
          (if signers.len > 0: ": " & signers.join(", ") else: "") & "; " &
          (if inp.cacheUrl.len == 0: "no binary cache"
           else: "cache " & inp.cacheUrl & " trusting " & $publishers.len &
                 " publisher key(s): " & publishers.join(", ")))
  if anchorsError.len > 0:
    publishers = @[]

  # The deploy agent (A8, spec §9.1): its origins pinned to addresses now,
  # since the fetch unit's egress allow-list takes addresses and the unit
  # has no DNS.
  var agentInputs: AgentUnitsInputs
  var agentError = ""
  if inp.agentTarget.len > 0 or inp.agentSources.len > 0:
    try:
      agentInputs = resolveAgentInputs(inp.agentTarget, inp.agentSources,
        (if anchorsError.len > 0: "" else: inp.cacheUrl), inp.profileCompiler)
    except CatchableError as e:
      agentError = e.msg
    result.add("deploy-agent", agentError.len == 0,
      if agentError.len > 0: agentError
      else: "target " & agentInputs.target & ", " &
            $agentInputs.sources.len & " manifest source(s); the fetch " &
            "unit may reach " & agentInputs.allowedAddresses.join(", "))
  if inp.agentPollSec < 0:
    agentError = "--poll-interval must be positive"
    result.add("deploy-agent", false, agentError)
  agentInputs.pollIntervalSec = inp.agentPollSec

  # The Evidence sink (A11, spec §10.4). Without one the host keeps its
  # records locally only, and the plan says so: DET-6 does not hold there.
  var evidenceInputs: EvidenceUnitsInputs
  var evidenceError = ""
  if inp.evidenceSink.len > 0 or inp.evidenceSinkCaPath.len > 0:
    try:
      evidenceInputs = resolveEvidenceInputs(inp.evidenceSink,
        inp.evidenceSinkCaPath, inp.evidenceHeartbeatSec)
    except CatchableError as e:
      evidenceError = e.msg
    result.add("evidence-sink", evidenceError.len == 0,
      if evidenceError.len > 0: evidenceError
      else: "records ship to " & sinkEndpoint(evidenceInputs) & " (sink " &
            evidenceInputs.sinkHostId[0 ..< 16] & "...), heartbeat every " &
            $evidenceHeartbeatSec(evidenceInputs) & " s")
  # The egress observer (owner decision 2026-11-04, DET-AO-3): a host with
  # both the deploy agent and a sink carries it, and one whose base cannot
  # (no nft, no socket cgroupv2 match) is refused here -- never bootstrapped
  # without it.
  var egressInputs: EgressObserverInputs
  if evidenceInputs.sinkAddress.len > 0 and agentInputs.target.len > 0 and
      agentError.len == 0:
    let nft = nftBinary()
    let problem = egressObserverProblem(nft)
    result.add("egress-observer", problem.len == 0,
      if problem.len > 0: problem
      else: "the deploy agent's refused connects are counted in the " &
            "add-on's own nftables table (" & nft & ")")
    if problem.len == 0:
      egressInputs = EgressObserverInputs(nft: nft,
        allowedAddresses: agentInputs.allowedAddresses)
  for p in [EvidenceStateDir, AttestationKeyPath, AttestationPubPath]:
    if evidenceInputs.sinkAddress.len > 0 and pathPresent(p):
      result.add("evidence-sink", false, p & " already exists; bootstrap " &
        "creates it and never adopts one")

  if inp.deferRecipientKey:
    # A deferred key is created by the host itself after generation 0; a
    # key that is already there would be one an image carried.
    let present = pathPresent(RecipientKeyPath) or pathPresent(RecipientPubPath)
    result.add("recipient-key", not present,
      if present: RecipientKeyPath & " already exists; a deferred key is " &
                  "created by the host itself at its next boot"
      else: "deferred: the host creates its own recipient key at its next boot")

  # Generation 0 must find every one of its paths absent.
  let reproExe = reproExeFor(result.binarySha256)
  # On a btrfs root bootstrap creates /repro as a subvolume; generation 0
  # mounts it by its path so a booted root snapshot finds the store (spec
  # §5.1, AR4). Not for a /repro taken over as it is.
  var reproSubvolume = ReproSubvolumeMount()
  when not mutated("repro-root-plain-dir-on-btrfs"):
    if fsType == "btrfs" and ReproRoot notin occupancy.inputs.roots:
      reproSubvolume = reproSubvolumeMountFor(
        try: readFile("/proc/self/mountinfo") except IOError, OSError: "")
      # Without the filesystem's UUID link generation 0 cannot name the
      # subvolume's device, so a booted root snapshot would find no store:
      # bootstrap refuses rather than create a /repro no snapshot boot
      # can reach.
      result.add("repro-subvolume-mount", reproSubvolume.what.len > 0,
        if reproSubvolume.what.len > 0:
          "/repro will be the subvolume " & reproSubvolume.subvol & " of " &
            reproSubvolume.what & ", mounted by repro.mount"
        else:
          "/ is btrfs but its device has no /dev/disk/by-uuid link: " &
            "generation 0 could not mount /repro by path in a booted root " &
            "snapshot")
  result.gen0Inputs = Gen0Inputs(reproExe: reproExe,
    reproSubvolume: reproSubvolume,
    packageManagerHook: (if archFamily: pmhAlpm else: pmhApt),
    omarchyHome: result.omarchyHome,
    deploySigners: signers,
    cacheUrl: (if anchorsError.len > 0: "" else: inp.cacheUrl),
    cachePublishers: publishers,
    agent: (if agentError.len > 0: AgentUnitsInputs() else: agentInputs),
    egress: egressInputs,
    evidence: (if evidenceError.len > 0: EvidenceUnitsInputs()
               else: evidenceInputs))
  result.gen0 = generation0Objects(result.gen0Inputs)
  var taken: seq[string]
  for o in result.gen0:
    if pathPresent(o.path):
      taken.add(o.path)
    if o.kind == ookUnit:
      let other = unitDefinedAnywhere(o.unit)
      if other.len > 0 and other notin taken:
        taken.add(other)
  result.add("generation-0-paths", taken.len == 0,
    if taken.len == 0: "every path generation 0 writes is absent"
    else: "already present: " & taken.join(", "))
  if archFamily:
    let why = alpmHookNameProblem()
    result.add("alpm-hook-name", why.len == 0,
      if why.len > 0: why
      else: "no package ships a hook named " & extractFilename(AlpmHookPath))

  result.compatible = true
  for c in result.checks:
    if c.verdict == vFail: result.compatible = false

  # The plan.
  var names: seq[string]
  for o in result.gen0:
    if o.kind == ookEtcFile: names.add(contentFileName(o))
  let filesDir = filesPrefixPath(names)
  let gen0Text = renderOwnProfile(result.gen0, filesDir)
  var checksJson = newJArray()
  for c in result.checks:
    checksJson.add(%*{"id": c.id, "verdict": $c.verdict, "detail": c.detail})
  var objects = newJArray()
  for p in ownObjectPaths(result.gen0): objects.add(%p)
  if result.omarchyHome.len > 0:
    # Not an own-profile object (``omarchy_hook.nim`` writes it), but one
    # of generation 0's paths the plan binds.
    objects.add(%omarchyHookPath(result.omarchyHome))
  # The kept files by path AND, for the content-pinned ones, by digest, so
  # a swap between the preflight and the bootstrap changes the digest the
  # operator acknowledged. An agent record is bound by path only: the
  # agent rewrites it at every tick.
  var keptJson = newJArray()
  for k in result.preBootstrap.keptFiles:
    keptJson.add(%*{"path": k.path, "sha256": k.sha256, "pinned": k.pinned})
  let plan = %*{
    "schema": PlanSchema,
    "compatible": result.compatible,
    "host": {
      "machineId": firstLine("/etc/machine-id"),
      "hostname": firstLine("/proc/sys/kernel/hostname"),
    },
    "base": {
      "id": id, "versionId": versionId, "idLike": idLike,
      "architecture": arch, "pid1": pid1, "systemd": systemd,
      "container": firstLine("/run/systemd/container"),
    },
    "rootFilesystem": {
      "type": fsType,
      "storeRoot": (if fsType == "btrfs": "btrfs-subvolume" else: "dir"),
    },
    "checks": checksJson,
    "bootstrap": {
      "version": ReprobuildVersion,
      "binarySha256": result.binarySha256,
      "reproExe": reproExe,
    },
    "anchors": {
      "deploySigners": %signers,
      "cacheUrl": inp.cacheUrl,
      "cachePublishers": %publishers,
    },
    "agent": {
      "target": agentInputs.target,
      "sources": %agentInputs.sources,
      "allowedAddresses": %agentInputs.allowedAddresses,
      "profileCompiler": agentInputs.profileCompiler,
    },
    "generation0": {
      "objects": objects,
      "profileSha256": sha256Hex(gen0Text),
    },
    "preBootstrap": {
      "roots": %result.preBootstrap.roots,
      "keptFiles": keptJson,
      "recipientPublicKey": result.preBootstrap.recipientPublicKey,
    },
  }
  if evidenceInputs.sinkAddress.len > 0:
    # Only on a host bootstrapped with a sink, so every other plan keeps
    # its bytes.
    plan["evidence"] = %*{
      "sink": sinkEndpoint(evidenceInputs),
      "sinkHost": evidenceInputs.sinkHostId,
      "heartbeatSec": evidenceHeartbeatSec(evidenceInputs),
      "egressObserver": egressInputs.nft,
    }
  if agentInputs.pollIntervalSec > 0:
    plan["agent"]["pollSec"] = %agentInputs.pollIntervalSec
  if inp.deferRecipientKey:
    # Only when deferred, so every other plan keeps its bytes.
    plan["recipientKey"] = %"deferred"
  if archFamily:
    # Only on an Arch-family base, so every Debian plan keeps its bytes
    # (spec §6.1, §5.1, §4.5).
    plan["base"]["pacman"] = %pacmanVersion
    plan["base"]["networkManager"] = %result.networkManager
    plan["rootFilesystem"]["snapper"] = %result.snapperConfigs
  if omarchyBase:
    plan["omarchy"] = %*{
      "versionId": result.omarchy.versionId,
      "buildId": result.omarchy.buildId,
      "package": result.omarchy.packageVersion,
      "account": result.omarchyAccount,
    }
    var paths = newJArray()
    for e in result.omarchyPaths.paths:
      paths.add(%*{"path": e.path, "scripts": e.scripts, "owners": e.owners})
    plan["omarchy"]["paths"] = paths
  if inp.profilePath.len > 0:
    # Only when given, so a plan without a profile keeps its bytes.
    plan["profile"] = %*{"sha256": profileSha,
                         "omarchyAccount": result.omarchyAccount}
  result.planJson = canonical(plan)
  result.digest = sha256Hex(result.planJson)

proc renderPreflightHuman*(r: PreflightReport): string =
  for c in r.checks:
    result.add(alignLeft($c.verdict, 5) & alignLeft(c.id, 20) & c.detail & "\n")
  if r.omarchyPaths.paths.len > 0:
    # Every path with both of its owners (spec §4.3.2): the scripts that
    # name it, and the packages that also list it ("-" for none).
    result.add("\nOmarchy path set (path, package owners, scripts):\n")
    for e in r.omarchyPaths.paths:
      result.add("  " & e.path & "\t" &
        (if e.owners.len > 0: e.owners.join(",") else: "-") & "\t" &
        e.scripts.join(",") & "\n")
  result.add("\ncompatible: " & $r.compatible & "\n")
  result.add("plan digest: " & r.digest & "\n")
