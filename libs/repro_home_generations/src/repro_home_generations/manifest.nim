## Activation manifest writer/reader (M62 —
## Home-Profile-Generations-And-State.md "Activation Manifest").
##
## The activation manifest is the per-generation "what we did" record
## that drives rollback and the next transition's plan. It is binary,
## content-addressed in the local CAS, and referenced from the pointer
## envelope by `activationManifestDigest`.
##
## Two generations whose intent produces a byte-identical plan share
## one CAS blob (gate 2 pins this).
##
## Binary on-disk shape (little-endian throughout):
##
##   offset 0   :  magic                       4 bytes ASCII "RBAM"
##                 ("Reprobuild Activation Manifest")
##   offset 4   :  schemaVersion               u16 LE
##   offset 6   :  bodyLength                  u32 LE
##   offset 10  :  body                        bodyLength bytes
##   trailing   :  trailingChecksum            32 bytes BLAKE3-256
##
## Body field order (per spec, audited record types):
##
##   1. realizedPackages    u32 LE count + count*RealizedPackage records
##   2. exportedCommands    u32 LE count + count*ExportedCommand records
##   3. generatedFiles      u32 LE count + count*GeneratedFile records
##   4. managedBlocks       u32 LE count + count*ManagedBlock records
##   5. resourceBindings    u32 LE count + count*ResourceBinding records
##   6. ownedConcerns       (schema 3 only) u32 LE count + count*string --
##                          the concerns the generation applied
##                          (Gradual-Nix-To-Reprobuild-Migration.md
##                          §Concern-scoped apply). A schema-2 manifest
##                          owns every concern.
##
## Schema 4 replaces 6 with:
##
##   6. concernsDeclared    u8 (0/1), then, when 1, the ownedConcerns list
##                          as in schema 3
##   7. exportedCompletions u32 LE count + count*ExportedCompletion records:
##                          the generation's shell-completion tree
##                          (the home profile's "Shell
##                          Completion Of Profile Packages" §2, "Manifest")
##
## Each record is a sequence of length-prefixed strings and fixed-size
## fields documented inline below. The "ResourceBinding" record is
## defined here at M62 but expected to be empty until M68 wires up the
## resource lifecycle layer — the on-disk count is just `0` in M62
## fixtures.

import blake3
import repro_core

import ./errors
import ./pointer

const
  ManifestMagic* = "RBAM"
  ManifestSchemaVersionV1*: uint16 = 1
    ## M62-M67 writer. ResourceBinding records carry only the
    ## reserved-for-M68 fields (resourceAddress, providerIdentity,
    ## realWorldIdentity, recordedAttributes, lifecyclePolicy).
  ManifestSchemaVersionV2*: uint16 = 2
    ## M68 writer. Adds resourceKind, pre/post-write digests, the
    ## typed payloadKind, and payloadBytes (bounded to 64KB per
    ## resource).
  ManifestSchemaVersionV3*: uint16 = 3
    ## GM7 writer, used only for a generation whose host declares the
    ## concerns Reprobuild applies (`hosts.<host>.applies`): V2 plus the
    ## trailing `ownedConcerns` section. A generation without a declaration
    ## is still written as V2, so its bytes (and the CAS dedup of gate 2)
    ## are unchanged.
  ManifestSchemaVersionV4*: uint16 = 4
    ## Writer for a generation whose apply staged the shell-completion tree
    ## (`completionsRecorded`): V2 plus the concern declaration (as a flag,
    ## so an undeclared generation can be V4 too) and `exportedCompletions`.
    ## Every apply on a platform that builds the tree writes it, so a
    ## current generation of an older schema is never taken as a no-op
    ## there, and gains its tree at the next apply.
  ManifestSchemaVersion*: uint16 = ManifestSchemaVersionV2
    ## Current writer version. The decoder accepts both V1 (treats
    ## resourceBindings as the reserved tuple) and V2 (full M68
    ## record). Encoder always writes V2 because the additional
    ## fields are zero-cost when no resources are present.
  ManifestResourcePayloadMaxBytes* = 65536
    ## Per-resource payloadBytes cap. Beyond this, the writer
    ## raises `EManifestCorrupt` rather than silently writing a
    ## blob that would balloon the manifest.
  ManifestHeaderSize = 4 + 2 + 4
  ManifestTrailerSize = 32

type
  RealizedPackage* = object
    ## See "Activation Manifest -> RealizedPackage" in the spec. Cited
    ## consumers: rollback re-realization, `repro home why <pkg>`.
    packageId*: string
    realizedPrefixId*: Digest256
    adapter*: string
    provenance*: seq[byte]
      ## Adapter-specific bytes needed to re-acquire on rollback.

  ExportedCommand* = object
    ## See "Activation Manifest -> ExportedCommand" in the spec.
    commandName*: string
    launchPlanDigest*: Digest256
      ## CAS digest of the launch plan, per Launch-Plans-And-Platform-
      ## Launchers.md "Materialization Into Home Profile Bin Dirs".
    binDirRelativePath*: string
    binDirArtifactKind*: string
      ## "symlink" | "launcher-script" | "windows-launcher"

  ExportedCompletion* = object
    ## One entry of the generation's shell-completion tree: the link
    ## `generations/<id>/share/<shareRelativePath>` to `targetPath`, a file
    ## in the realized prefix `realizedPrefixId` of `packageId`. Consumers:
    ## no-op detection (the entry must exist) and `repro home adopt`, which
    ## re-creates the entries of the packages it does not touch.
    packageId*: string
    shell*: string
      ## "bash" | "zsh" | "fish" | "powershell"
    shareRelativePath*: string
    targetPath*: string
    realizedPrefixId*: Digest256

  GeneratedFileOwnership* = enum
    ## Spec-mandated set. Stow modes are documented in
    ## Home-Profile-Intent-Layer.md "Stow-Style Dotfile Support".
    gfoOwned = "owned"
    gfoMerged = "merged"
    gfoExistingPreserved = "existing-preserved"
    gfoStowSymlink = "stow-symlink"
    gfoStowJunction = "stow-junction"
    gfoStowCopy = "stow-copy"

  GeneratedFile* = object
    absoluteOutputPath*: string
    storeContentHash*: Digest256
    ownershipPolicy*: GeneratedFileOwnership
    preWriteDigest*: Digest256
    hasPreWriteDigest*: bool
    postWriteDigest*: Digest256
    stowSource*: string
      ## "" if not a stow file.

  ManagedBlock* = object
    hostFilePath*: string
    blockId*: string
    preWriteFileDigest*: Digest256
    postWriteBlockBytes*: seq[byte]
    postWriteFileDigest*: Digest256

  ResourceBinding* = object
    ## M68 extension of the M62-reserved record. M62 fixtures
    ## always serialized empty values; M68 populates the typed
    ## fields below for every applied resource so rollback can
    ## reconstruct the pre/post-write state.
    ##
    ## Per Home-Profile-Resource-Lifecycle.md "Binding Records",
    ## the record carries enough information to detect drift on
    ## next apply, destroy the resource on rollback, and adopt the
    ## resource into a new home generation. It does NOT carry the
    ## resource's full desired content; that lives in the
    ## configurable graph and is re-evaluated each apply.
    resourceAddress*: string
      ## Stable call-site identifier per the spec's "Resource
      ## Addresses" rule (e.g.
      ## `profile("zahary").env.userVariable["PATH"]`).
    providerIdentity*: string
      ## Reserved for the M70 third-party-driver opening.
    realWorldIdentity*: string
      ## The real-world handle (registry path, file path,
      ## gsettings schema:key, etc.) used to refresh observation
      ## without re-evaluating the intent graph.
    recordedAttributes*: seq[byte]
      ## Free-form attribute blob. M68 uses it for the typed
      ## payload bytes; the per-kind layout is documented in
      ## `repro_home_resources/manifest_record.nim`.
    lifecyclePolicy*: string
      ## "default" | "preventDestroy" | "preventRecreate".
    resourceKind*: string
      ## M68: the variant tag (e.g. "windows.registryValue"). The
      ## decoder consults this to interpret `payloadBytes`.
    preWriteDigest*: Digest256
      ## BLAKE3-256 over the pre-apply observed bytes. All-zeros
      ## when the resource was absent before this apply (`create`).
    hasPreWriteDigest*: bool
    postWriteDigest*: Digest256
      ## BLAKE3-256 over the post-apply observed bytes — the value
      ## drift detection compares against on next apply.
    payloadKind*: string
      ## The typed sub-kind (e.g. "dword" / "expandString"). Empty
      ## for resources without a sub-kind (managed blocks).
    payloadBytes*: seq[byte]
      ## Raw bytes the driver wrote. Bounded to 64KB per resource
      ## (the decoder rejects larger blobs); larger state belongs
      ## in CAS, not the manifest.

  ActivationManifest* = object
    schemaVersion*: uint16
    realizedPackages*: seq[RealizedPackage]
    exportedCommands*: seq[ExportedCommand]
    generatedFiles*: seq[GeneratedFile]
    managedBlocks*: seq[ManagedBlock]
    resourceBindings*: seq[ResourceBinding]
    concernsDeclared*: bool
      ## The generation applied only the concerns in `ownedConcerns` (its
      ## host declared `applies:`). False: it applied every concern. The
      ## encoder writes schema 3 exactly when this is true.
    ownedConcerns*: seq[string]
      ## The concern names the generation applied, in canonical order
      ## (`repro_profile/concerns`). Meaningful only when
      ## `concernsDeclared`; may be empty (a host where Reprobuild applies
      ## nothing).
    completionsRecorded*: bool
      ## The apply staged the generation's shell-completion tree, and
      ## `exportedCompletions` lists it (possibly empty). The encoder writes
      ## schema 4 exactly when this is true.
    exportedCompletions*: seq[ExportedCompletion]

# ---------------------------------------------------------------------------
# Encoder helpers
# ---------------------------------------------------------------------------

proc writeBytes(outp: var seq[byte]; data: openArray[byte]) =
  for b in data: outp.add(b)

proc writeBlob(outp: var seq[byte]; data: openArray[byte]) =
  outp.writeU32Le(uint32(data.len))
  for b in data: outp.add(b)

proc writeDigest(outp: var seq[byte]; digest: Digest256) =
  for b in digest: outp.add(b)

proc writeRealizedPackage(outp: var seq[byte]; rec: RealizedPackage) =
  outp.writeString(rec.packageId)
  outp.writeDigest(rec.realizedPrefixId)
  outp.writeString(rec.adapter)
  outp.writeBlob(rec.provenance)

proc writeExportedCommand(outp: var seq[byte]; rec: ExportedCommand) =
  outp.writeString(rec.commandName)
  outp.writeDigest(rec.launchPlanDigest)
  outp.writeString(rec.binDirRelativePath)
  outp.writeString(rec.binDirArtifactKind)

proc writeGeneratedFile(outp: var seq[byte]; rec: GeneratedFile) =
  outp.writeString(rec.absoluteOutputPath)
  outp.writeDigest(rec.storeContentHash)
  outp.writeString($rec.ownershipPolicy)
  outp.add(if rec.hasPreWriteDigest: 1'u8 else: 0'u8)
  if rec.hasPreWriteDigest:
    outp.writeDigest(rec.preWriteDigest)
  outp.writeDigest(rec.postWriteDigest)
  outp.writeString(rec.stowSource)

proc writeManagedBlock(outp: var seq[byte]; rec: ManagedBlock) =
  outp.writeString(rec.hostFilePath)
  outp.writeString(rec.blockId)
  outp.writeDigest(rec.preWriteFileDigest)
  outp.writeBlob(rec.postWriteBlockBytes)
  outp.writeDigest(rec.postWriteFileDigest)

proc writeResourceBinding(outp: var seq[byte]; rec: ResourceBinding) =
  ## V2 layout (M68): the original five M62 fields followed by the
  ## new typed fields. V1 (M62) callers only set the first five;
  ## the M68 additions serialize as empty bytes / zero digests when
  ## absent, keeping byte-for-byte equality for the
  ## CAS-dedup invariant (gate 2 of M62).
  outp.writeString(rec.resourceAddress)
  outp.writeString(rec.providerIdentity)
  outp.writeString(rec.realWorldIdentity)
  outp.writeBlob(rec.recordedAttributes)
  outp.writeString(rec.lifecyclePolicy)
  outp.writeString(rec.resourceKind)
  outp.add(if rec.hasPreWriteDigest: 1'u8 else: 0'u8)
  if rec.hasPreWriteDigest:
    outp.writeDigest(rec.preWriteDigest)
  outp.writeDigest(rec.postWriteDigest)
  outp.writeString(rec.payloadKind)
  if rec.payloadBytes.len > ManifestResourcePayloadMaxBytes:
    raiseManifestCorrupt("<encode>", "resourceBindings.payloadBytes",
      "payload size " & $rec.payloadBytes.len & " exceeds " &
      $ManifestResourcePayloadMaxBytes & "-byte cap")
  outp.writeBlob(rec.payloadBytes)

proc writeExportedCompletion(outp: var seq[byte]; rec: ExportedCompletion) =
  outp.writeString(rec.packageId)
  outp.writeString(rec.shell)
  outp.writeString(rec.shareRelativePath)
  outp.writeString(rec.targetPath)
  outp.writeDigest(rec.realizedPrefixId)

proc encodeBody(manifest: ActivationManifest): seq[byte] =
  result.writeU32Le(uint32(manifest.realizedPackages.len))
  for rec in manifest.realizedPackages:
    result.writeRealizedPackage(rec)
  result.writeU32Le(uint32(manifest.exportedCommands.len))
  for rec in manifest.exportedCommands:
    result.writeExportedCommand(rec)
  result.writeU32Le(uint32(manifest.generatedFiles.len))
  for rec in manifest.generatedFiles:
    result.writeGeneratedFile(rec)
  result.writeU32Le(uint32(manifest.managedBlocks.len))
  for rec in manifest.managedBlocks:
    result.writeManagedBlock(rec)
  result.writeU32Le(uint32(manifest.resourceBindings.len))
  for rec in manifest.resourceBindings:
    result.writeResourceBinding(rec)
  if manifest.completionsRecorded:
    result.add(if manifest.concernsDeclared: 1'u8 else: 0'u8)
  if manifest.concernsDeclared:
    result.writeU32Le(uint32(manifest.ownedConcerns.len))
    for c in manifest.ownedConcerns:
      result.writeString(c)
  if manifest.completionsRecorded:
    result.writeU32Le(uint32(manifest.exportedCompletions.len))
    for rec in manifest.exportedCompletions:
      result.writeExportedCompletion(rec)

proc encodeManifest*(manifest: ActivationManifest): seq[byte] =
  ## Serialize the manifest to bytes with the envelope shape documented
  ## above. The bytes are deterministic: two identical inputs always
  ## produce identical bytes, so the CAS-dedup invariant (gate 2)
  ## holds.
  let body = encodeBody(manifest)
  let bodyLen = uint32(body.len)
  result = newSeqOfCap[byte](
    ManifestHeaderSize + body.len + ManifestTrailerSize)
  for ch in ManifestMagic:
    result.add(byte(ord(ch)))
  result.writeU16Le(
    if manifest.completionsRecorded: ManifestSchemaVersionV4
    elif manifest.concernsDeclared: ManifestSchemaVersionV3
    else: ManifestSchemaVersion)
  result.writeU32Le(bodyLen)
  result.writeBytes(body)
  let checksum = blake3.digest(result)
  result.writeBytes(checksum)

proc manifestDigest*(manifest: ActivationManifest): Digest256 =
  ## BLAKE3-256 over the canonical encoded bytes — equals the CAS key
  ## used to store the blob.
  blake3.digest(encodeManifest(manifest))

# ---------------------------------------------------------------------------
# Decoder helpers
# ---------------------------------------------------------------------------

proc readDigest(buf: openArray[byte]; pos: var int;
                filePath, field: string): Digest256 =
  if pos + 32 > buf.len:
    raiseManifestCorrupt(filePath, field, "truncated digest")
  for i in 0 ..< 32:
    result[i] = buf[pos + i]
  pos += 32

proc readBlob(buf: openArray[byte]; pos: var int;
              filePath, field: string): seq[byte] =
  let n = int(readU32Le(buf, pos))
  if pos + n > buf.len:
    raiseManifestCorrupt(filePath, field, "truncated blob")
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = buf[pos + i]
  pos += n

proc parseOwnership(text: string; filePath, field: string): GeneratedFileOwnership =
  case text
  of $gfoOwned: gfoOwned
  of $gfoMerged: gfoMerged
  of $gfoExistingPreserved: gfoExistingPreserved
  of $gfoStowSymlink: gfoStowSymlink
  of $gfoStowJunction: gfoStowJunction
  of $gfoStowCopy: gfoStowCopy
  else:
    raiseManifestCorrupt(filePath, field,
      "unknown ownership policy: " & text)

proc decodeManifestBytes*(bytes: openArray[byte];
                         filePath = "<memory>"): ActivationManifest =
  ## Strict decoder: validates magic, schema version, body-length
  ## bounds, trailing checksum. Raises `EManifestCorrupt` on any
  ## structural inconsistency.
  if bytes.len < ManifestHeaderSize + ManifestTrailerSize:
    raiseManifestCorrupt(filePath, "envelope",
      "file is too short to be an activation manifest")
  for i in 0 ..< 4:
    if bytes[i] != byte(ord(ManifestMagic[i])):
      raiseManifestCorrupt(filePath, "magic",
        "expected '" & ManifestMagic & "' magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version != ManifestSchemaVersionV1 and
     version != ManifestSchemaVersionV2 and
     version != ManifestSchemaVersionV3 and
     version != ManifestSchemaVersionV4:
    raiseManifestCorrupt(filePath, "schemaVersion",
      "unsupported manifest schema version " & $version)
  let bodyLen = int(readU32Le(bytes, pos))
  if pos + bodyLen + ManifestTrailerSize != bytes.len:
    raiseManifestCorrupt(filePath, "bodyLength",
      "declared body length disagrees with file size")
  let bodyEnd = pos + bodyLen
  var prefix = newSeqOfCap[byte](bodyEnd)
  for i in 0 ..< bodyEnd:
    prefix.add(bytes[i])
  let expected = blake3.digest(prefix)
  for i in 0 ..< 32:
    if bytes[bodyEnd + i] != expected[i]:
      raiseManifestCorrupt(filePath, "trailingChecksum",
        "BLAKE3-256 trailing checksum mismatch")
  result.schemaVersion = version
  let rpCountRaw = readU32Le(bytes, pos)
  if not elementCountFits(rpCountRaw, bodyEnd - pos, 44):
    raiseManifestCorrupt(filePath, "rpCount", "element count exceeds remaining body")
  let rpCount = int(rpCountRaw)
  result.realizedPackages = newSeq[RealizedPackage](rpCount)
  for i in 0 ..< rpCount:
    var rec: RealizedPackage
    rec.packageId = readString(bytes, pos)
    rec.realizedPrefixId = readDigest(bytes, pos, filePath,
      "realizedPackages[" & $i & "].realizedPrefixId")
    rec.adapter = readString(bytes, pos)
    rec.provenance = readBlob(bytes, pos, filePath,
      "realizedPackages[" & $i & "].provenance")
    result.realizedPackages[i] = rec
  let ecCountRaw = readU32Le(bytes, pos)
  if not elementCountFits(ecCountRaw, bodyEnd - pos, 44):
    raiseManifestCorrupt(filePath, "ecCount", "element count exceeds remaining body")
  let ecCount = int(ecCountRaw)
  result.exportedCommands = newSeq[ExportedCommand](ecCount)
  for i in 0 ..< ecCount:
    var rec: ExportedCommand
    rec.commandName = readString(bytes, pos)
    rec.launchPlanDigest = readDigest(bytes, pos, filePath,
      "exportedCommands[" & $i & "].launchPlanDigest")
    rec.binDirRelativePath = readString(bytes, pos)
    rec.binDirArtifactKind = readString(bytes, pos)
    result.exportedCommands[i] = rec
  let gfCountRaw = readU32Le(bytes, pos)
  if not elementCountFits(gfCountRaw, bodyEnd - pos, 77):
    raiseManifestCorrupt(filePath, "gfCount", "element count exceeds remaining body")
  let gfCount = int(gfCountRaw)
  result.generatedFiles = newSeq[GeneratedFile](gfCount)
  for i in 0 ..< gfCount:
    var rec: GeneratedFile
    rec.absoluteOutputPath = readString(bytes, pos)
    rec.storeContentHash = readDigest(bytes, pos, filePath,
      "generatedFiles[" & $i & "].storeContentHash")
    let policyStr = readString(bytes, pos)
    rec.ownershipPolicy = parseOwnership(policyStr, filePath,
      "generatedFiles[" & $i & "].ownershipPolicy")
    if pos >= bytes.len:
      raiseManifestCorrupt(filePath,
        "generatedFiles[" & $i & "].hasPreWriteDigest", "truncated bool")
    let hasPre = bytes[pos]; inc pos
    rec.hasPreWriteDigest = hasPre == 1
    if rec.hasPreWriteDigest:
      rec.preWriteDigest = readDigest(bytes, pos, filePath,
        "generatedFiles[" & $i & "].preWriteDigest")
    rec.postWriteDigest = readDigest(bytes, pos, filePath,
      "generatedFiles[" & $i & "].postWriteDigest")
    rec.stowSource = readString(bytes, pos)
    result.generatedFiles[i] = rec
  let mbCountRaw = readU32Le(bytes, pos)
  if not elementCountFits(mbCountRaw, bodyEnd - pos, 76):
    raiseManifestCorrupt(filePath, "mbCount", "element count exceeds remaining body")
  let mbCount = int(mbCountRaw)
  result.managedBlocks = newSeq[ManagedBlock](mbCount)
  for i in 0 ..< mbCount:
    var rec: ManagedBlock
    rec.hostFilePath = readString(bytes, pos)
    rec.blockId = readString(bytes, pos)
    rec.preWriteFileDigest = readDigest(bytes, pos, filePath,
      "managedBlocks[" & $i & "].preWriteFileDigest")
    rec.postWriteBlockBytes = readBlob(bytes, pos, filePath,
      "managedBlocks[" & $i & "].postWriteBlockBytes")
    rec.postWriteFileDigest = readDigest(bytes, pos, filePath,
      "managedBlocks[" & $i & "].postWriteFileDigest")
    result.managedBlocks[i] = rec
  let rbCountRaw = readU32Le(bytes, pos)
  if not elementCountFits(rbCountRaw, bodyEnd - pos, 20):
    raiseManifestCorrupt(filePath, "rbCount", "element count exceeds remaining body")
  let rbCount = int(rbCountRaw)
  result.resourceBindings = newSeq[ResourceBinding](rbCount)
  for i in 0 ..< rbCount:
    var rec: ResourceBinding
    rec.resourceAddress = readString(bytes, pos)
    rec.providerIdentity = readString(bytes, pos)
    rec.realWorldIdentity = readString(bytes, pos)
    rec.recordedAttributes = readBlob(bytes, pos, filePath,
      "resourceBindings[" & $i & "].recordedAttributes")
    rec.lifecyclePolicy = readString(bytes, pos)
    if version >= ManifestSchemaVersionV2:
      rec.resourceKind = readString(bytes, pos)
      if pos >= bytes.len:
        raiseManifestCorrupt(filePath,
          "resourceBindings[" & $i & "].hasPreWriteDigest",
          "truncated bool")
      let hasPre = bytes[pos]; inc pos
      rec.hasPreWriteDigest = hasPre == 1
      if rec.hasPreWriteDigest:
        rec.preWriteDigest = readDigest(bytes, pos, filePath,
          "resourceBindings[" & $i & "].preWriteDigest")
      rec.postWriteDigest = readDigest(bytes, pos, filePath,
        "resourceBindings[" & $i & "].postWriteDigest")
      rec.payloadKind = readString(bytes, pos)
      rec.payloadBytes = readBlob(bytes, pos, filePath,
        "resourceBindings[" & $i & "].payloadBytes")
      if rec.payloadBytes.len > ManifestResourcePayloadMaxBytes:
        raiseManifestCorrupt(filePath,
          "resourceBindings[" & $i & "].payloadBytes",
          "payload size " & $rec.payloadBytes.len & " exceeds " &
          $ManifestResourcePayloadMaxBytes & "-byte cap")
    result.resourceBindings[i] = rec
  if version == ManifestSchemaVersionV4:
    if pos >= bodyEnd:
      raiseManifestCorrupt(filePath, "concernsDeclared", "truncated bool")
    let flag = bytes[pos]; inc pos
    if flag > 1'u8:
      raiseManifestCorrupt(filePath, "concernsDeclared",
        "expected 0 or 1, found " & $flag)
    result.concernsDeclared = flag == 1'u8
  elif version == ManifestSchemaVersionV3:
    result.concernsDeclared = true
  if result.concernsDeclared:
    let ocCount = int(readU32Le(bytes, pos))
    if ocCount > 64:
      raiseManifestCorrupt(filePath, "ownedConcerns",
        "implausible concern count " & $ocCount)
    for i in 0 ..< ocCount:
      result.ownedConcerns.add readString(bytes, pos)
  if version == ManifestSchemaVersionV4:
    result.completionsRecorded = true
    let ccCountRaw = readU32Le(bytes, pos)
    if not elementCountFits(ccCountRaw, bodyEnd - pos, 48):
      raiseManifestCorrupt(filePath, "ccCount",
        "element count exceeds remaining body")
    for i in 0 ..< int(ccCountRaw):
      var rec: ExportedCompletion
      rec.packageId = readString(bytes, pos)
      rec.shell = readString(bytes, pos)
      rec.shareRelativePath = readString(bytes, pos)
      rec.targetPath = readString(bytes, pos)
      rec.realizedPrefixId = readDigest(bytes, pos, filePath,
        "exportedCompletions[" & $i & "].realizedPrefixId")
      result.exportedCompletions.add rec
  if pos != bodyEnd:
    raiseManifestCorrupt(filePath, "body",
      "trailing " & $(bodyEnd - pos) & " bytes after audited record set")
