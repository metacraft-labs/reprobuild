## A priority-only change to one contributor of a multi-contributor
## managed-block host file re-materialises that file in the new block
## order, and leaves every block's own bytes untouched.
##
## Generated-Configuration-Files.md §"Block ordering rule" sorts the
## blocks of one host file by ``(priority, packageName, blockId)``, so a
## priority is an input of the host file's bytes. §"Cache-key
## composition" therefore makes the host file's identity -- the value
## that decides whether the file is re-materialised -- carry every input
## of that rule: a contributor's priority as well as its content. A
## host-file identity that ignored priority would keep serving the old
## file, in the old block order, after an author moved one block ahead
## of another.
##
## The scenario is the spec's own ``/etc/profile`` one: a baseline
## assignment and an extension of it, contributed by two packages at
## priorities 100 and 500. The second generation changes ONLY the
## baseline's priority, to 600, so it must now follow the extension.
##
## What each generation runs is the production materialiser,
## ``consumeManagedBlock``, over contributions recorded with
## ``fs.managedBlock``. A generation is one evaluation of the package set:
## the recorded contributions and the per-evaluation materialisation
## table are reset, as every recipe fixture does before it re-registers;
## the content-addressed store on disk is kept, as it is across real
## builds. The host file's identity is the handle's ``hashHex`` (the
## store key of the materialised file).
##
## Assertions:
##   * the host file's identity changes, and the file materialised under
##     it holds the formerly first block second;
##   * each block's own bytes (sentinels and content) are byte-identical
##     to the previous generation's -- the change reorders blocks, it
##     does not re-render them;
##   * the previous generation's file is left as it was.
## Controls: an unchanged generation reproduces the same identity (so a
## changed identity is not noise), and a content-only change also
## re-materialises.
##
## No mocks: the test drives the DSL's recording and materialising procs
## directly and reads the files they write.

import std/[os, strutils, unittest]

import repro_project_dsl
import repro_project_dsl/fs as fs

const
  HostPath = "/etc/profile"
  BaselinePkg = "shell-baseline"
  ExtensionPkg = "shell-extension"
  BlockId = "path"
  BaselineContent = "export PATH=/usr/bin:/bin\n"
  ExtensionContent = "export PATH=\"$PATH:/opt/extension/bin\"\n"

proc buildGeneration(storeRoot: string; baselinePriority: int;
                     baselineContent = BaselineContent): DslManagedFiles =
  ## One generation: record both contributions and materialise the host
  ## file. The extension is recorded first so that the order on disk can
  ## only come from the sort, never from insertion order.
  resetDslPortFsState()
  resetDslPortMaterialiseState()
  registerStoreRoot(BaselinePkg, storeRoot, dhaSha256)
  registerStoreRoot(ExtensionPkg, storeRoot, dhaSha256)
  fs.managedBlock(
    path = HostPath,
    blockId = BlockId,
    scope = bsSystem,
    content = ExtensionContent,
    priority = 500,
    packageName = ExtensionPkg)
  fs.managedBlock(
    path = HostPath,
    blockId = BlockId,
    scope = bsSystem,
    content = baselineContent,
    priority = baselinePriority,
    packageName = BaselinePkg)
  consumeManagedBlock(HostPath)

proc chunkOf(fileBytes, packageName: string): string =
  ## The block's own bytes: its open sentinel through its close sentinel.
  let openS = managedBlockOpenSentinel(bsSystem, packageName, BlockId)
  let closeS = managedBlockCloseSentinel(bsSystem, packageName, BlockId)
  let a = fileBytes.find(openS)
  let b = fileBytes.find(closeS)
  if a < 0 or b < a:
    return ""
  fileBytes[a ..< b + closeS.len]

proc bytesOf(mf: DslManagedFiles): string =
  readFile(mf.storePath / mf.relPath)

suite "fs.managedBlock — a priority-only change re-materialises the host file":

  test "priority 100 -> 600 reorders the blocks under a new host-file identity":
    let storeRoot = getTempDir() / "dsl-mb-priority-rematerialise"
    if dirExists(storeRoot):
      removeDir(storeRoot)
    createDir(storeRoot)
    defer: removeDir(storeRoot)

    # Generation 1: baseline (100) precedes extension (500).
    let gen1 = buildGeneration(storeRoot, baselinePriority = 100)
    let gen1Bytes = bytesOf(gen1)
    check gen1Bytes.find("/usr/bin:/bin") >= 0
    check gen1Bytes.find("/usr/bin:/bin") <
          gen1Bytes.find("/opt/extension/bin")
    let baselineChunk1 = chunkOf(gen1Bytes, BaselinePkg)
    let extensionChunk1 = chunkOf(gen1Bytes, ExtensionPkg)
    check baselineChunk1.len > 0
    check extensionChunk1.len > 0

    # Control: the same inputs again give the same identity, so a
    # changed identity below is caused by the change, not by noise.
    let gen1Again = buildGeneration(storeRoot, baselinePriority = 100)
    check gen1Again.hashHex == gen1.hashHex

    # Generation 2: ONLY the baseline's priority changes, 100 -> 600.
    let gen2 = buildGeneration(storeRoot, baselinePriority = 600)
    checkpoint "gen1 hashHex = " & gen1.hashHex
    checkpoint "gen2 hashHex = " & gen2.hashHex
    check gen2.hashHex != gen1.hashHex
    check gen2.storePath != gen1.storePath

    # The file is re-materialised in the new order: the formerly first
    # block now follows the other.
    let gen2Bytes = bytesOf(gen2)
    checkpoint "gen2 file:\n" & gen2Bytes
    check gen2Bytes.find("/opt/extension/bin") >= 0
    check gen2Bytes.find("/opt/extension/bin") <
          gen2Bytes.find("/usr/bin:/bin")
    check gen2Bytes == mergedManagedBlockFile(HostPath)

    # Neither block was re-rendered: each block's own bytes are those of
    # generation 1.
    check chunkOf(gen2Bytes, BaselinePkg) == baselineChunk1
    check chunkOf(gen2Bytes, ExtensionPkg) == extensionChunk1

    # The previous generation's file is untouched.
    check bytesOf(gen1) == gen1Bytes

  test "control: a content-only change re-materialises the host file":
    let storeRoot = getTempDir() / "dsl-mb-content-rematerialise"
    if dirExists(storeRoot):
      removeDir(storeRoot)
    createDir(storeRoot)
    defer: removeDir(storeRoot)

    let gen1 = buildGeneration(storeRoot, baselinePriority = 100)
    let gen1Bytes = bytesOf(gen1)
    let extensionChunk1 = chunkOf(gen1Bytes, ExtensionPkg)

    let gen2 = buildGeneration(storeRoot, baselinePriority = 100,
      baselineContent = "export PATH=/usr/local/bin:/usr/bin:/bin\n")
    check gen2.hashHex != gen1.hashHex
    let gen2Bytes = bytesOf(gen2)
    check "/usr/local/bin:/usr/bin:/bin" in gen2Bytes
    # Order unchanged, and the untouched contributor's bytes unchanged.
    check gen2Bytes.find("/usr/local/bin") <
          gen2Bytes.find("/opt/extension/bin")
    check chunkOf(gen2Bytes, ExtensionPkg) == extensionChunk1
