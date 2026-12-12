## Run-edges receive their package's declared dev environment.
##
## A recipe that declares ``devEnv:`` states the environment its work needs:
## the libraries on the loader path, the tools on ``PATH``. ``repro exec``
## and ``repro shell`` have always applied it. The engine's actions did not:
## they inherit the environment ``repro`` was started from, so a test that
## loads ``libwebp`` passed when ``repro test`` ran inside the dev shell and
## failed with ``could not load: libwebp.so.7`` when CI started it from a
## plain one. A run-edge's verdict then depended on an input nothing
## declared.
##
## This module applies the recipe's dev-environment contribution to the
## package's RUN-EDGES and makes the contribution part of their cache keys.
## It is two pure functions and one graph query; the CLI owns realizing the
## environment (``repro_cli_support.applyRunEdgeDevEnv``).
##
## ## Which edges
##
## The members of the package's ``test`` and ``bench`` collections (and of
## a collection nested in one), in packages whose root fragment carries the
## ``DevEnvDeclaredGraphStableName`` marker. That is the membership the
## Generic Build Exclude Rules already use to tell a run-edge from an
## artifact edge. Compiles and every other edge keep the environment they
## had: changing their keys buys nothing, and the dev shell is not what
## their toolchain resolution is.
##
## ## How the environment merges
##
## The ops are applied in order with ``repro exec``'s own semantics
## (``repro_dev_env_activation.applyShellOp``), over the environment the edge
## would otherwise launch with: its declared entries over the inherited ones.
##
## * A ``setEnv`` / ``setPathList`` / ``unsetEnv`` does not touch a name the
##   edge itself declares. The edge's declaration (``extraEnv``, a hermetic
##   ``PATH``) is the more specific statement.
## * A ``prependPath`` / ``appendPath`` composes onto the edge's declared
##   value when there is one, otherwise onto the inherited value.
## * ``setWorkingDirectory`` is not applied: an edge's working directory is
##   the graph's.
## * An edge with a hermetic ``PATH`` (its resolved tool directories,
##   ``apdHermetic``) receives no op on a build-tool selection variable
##   (``BuildToolSelectionEnvNames``: ``CC``, ``CXX``, ``AR``, ``LD``, ...).
##   Its tools decide which compiler it runs: the rule
##   Hermetic-Builds-And-Path-Independence.md, "Build-tool selection
##   variables", states for the inherited environment. (The launch does not
##   yet remove a ``CC`` the caller's own shell exports; this module only
##   stops the dev environment from adding one.) A dev shell's
##   ``CC=clang`` names the SHELL's compiler, which such an edge reaches only through the shell's ``PATH``
##   entries behind its own tools: a test that built a library with it and
##   preloaded the library into the edge's own ``true`` mixed two glibcs and
##   failed at load (``version `GLIBC_ABI_DT_X86_64_PLT' not found``, seen
##   in io-mon's preload tests on Linux). An edge that declares
##   the variable itself keeps its value, as above; an edge that inherits
##   its ``PATH`` gets the op, because its tools are the shell's too.
##
## ## How it is keyed
##
## Every value the contribution decides becomes a declared entry of the
## edge, so it reaches the process however the engine launches it. A value
## fully decided by the recipe and the dev environment is keyed by value,
## like any declared entry. A value COMPOSED onto an inherited one (the
## host ``PATH`` under path provisioning) keeps its name passthrough: the
## host part stays exactly as unkeyed as it was before, and a developer's
## login ``PATH`` does not start keying every test. In both cases the
## contribution itself -- every applied op, in order -- is folded into the
## edge's weak fingerprint (``devEnvRunEdgeIdentity``), so a changed flake
## (new store paths) or a changed ``devEnv:`` body re-runs the edge.
##
## An empty contribution changes nothing and folds nothing: a ``devEnv:``
## with no arm for this platform moves no key.

import std/[sets, strtabs, strutils, tables]

import repro_build_engine
import repro_hash
import repro_provider_runtime
import repro_dev_env_activation
import repro_project_dsl
from repro_core/codec import toBytes
import repro_core/process_env

const
  RunEdgeCollectionNames* = ["test", "bench"]
    ## The collections whose members are run-edges for this purpose.
    ## ``lint`` is deliberately absent: its members are static checks, and
    ## the decision this implements covers execute edges.

  DevEnvRunEdgeFoldDomain = "dev-env-run-edge.v1"

  BuildToolSelectionEnvNames* = ["CC", "CXX", "CPP", "CXXCPP", "AS", "LD",
    "AR", "NM", "RANLIB", "STRIP", "OBJCOPY", "OBJDUMP", "READELF"]
    ## The variables that choose which build tool a process runs: the closed
    ## set of Hermetic-Builds-And-Path-Independence.md, "Build-tool
    ## selection variables". A dev-environment contribution does not set
    ## them on an edge with a hermetic ``PATH`` (module header).

proc isBuildToolSelectionEnvName*(name: string;
    caseInsensitive = HostEnvNamesAreCaseInsensitive): bool =
  ## Whether ``name`` is one of ``BuildToolSelectionEnvNames``, as the host
  ## (or ``caseInsensitive``) compares environment names.
  for item in BuildToolSelectionEnvNames:
    if sameEnvName(item, name, caseInsensitive):
      return true
  false

proc isRunEdgeCollectionName*(name: string): bool =
  ## ``test`` / ``bench``, bare or ``<package>:``-qualified, the spelling
  ## ``lowerProviderSnapshot``'s exclude rule accepts.
  for base in RunEdgeCollectionNames:
    if name == base or name.endsWith(":" & base):
      return true
  false

proc devEnvRunEdgeActionIds*(snapshot: ProviderGraphSnapshot;
                             aliasByAction: Table[string, string]):
    HashSet[string] =
  ## The ids, as the lowered graph spells them, of the run-edges that
  ## receive a dev environment: members of a ``test`` / ``bench`` collection
  ## declared by a fragment that carries the dev-env marker.
  ##
  ## ``aliasByAction`` is the lowering's own rename table
  ## (``DirectTargetAliases.byAction``): an edge a ``target(...)`` renamed is
  ## lowered under that name, and this set must name it the same way.
  var targets = initTable[string, BuildTargetDef]()
  var roots: seq[string] = @[]
  for fragment in snapshot.fragments:
    var marked = false
    var names: seq[string] = @[]
    for node in fragment.nodes:
      if node.kind != gnkMetadata:
        continue
      if node.stableName == DevEnvDeclaredGraphStableName:
        marked = true
      elif node.stableName == "reprobuild.build-target.v1":
        let target = decodeBuildTargetPayload(toBytes(node.payload))
        targets[target.name] = target
        names.add(target.name)
    if marked:
      for name in names:
        if isRunEdgeCollectionName(name):
          roots.add(name)
  var visited = initHashSet[string]()
  var ids = initHashSet[string]()
  var pending = roots
  while pending.len > 0:
    let name = pending.pop()
    if visited.containsOrIncl(name) or not targets.hasKey(name):
      continue
    let target = targets[name]
    for actionId in target.actions:
      ids.incl(aliasByAction.getOrDefault(actionId, actionId))
    for nested in target.targets:
      pending.add(nested)
  ids

proc devEnvRunEdgeIdentity*(ops: openArray[DevEnvShellOp]): ContentDigest =
  ## The identity of a dev-environment contribution: every op, in order,
  ## length-framed so no two distinct op lists render alike. Order is part
  ## of it because order decides the result (two prepends).
  const US = "\x1f"
  const RS = "\x1e"
  var text = DevEnvRunEdgeFoldDomain & RS
  for op in ops:
    text.add($ord(op.kind) & US)
    for field in [op.name, op.value, op.separator]:
      text.add($field.len & US & field & US)
    text.add(RS)
  var bytes = newSeq[byte](text.len)
  for i, ch in text:
    bytes[i] = byte(ord(ch))
  blake3DomainDigest(bytes, hdActionFingerprint)

proc digestText(digest: ContentDigest): string =
  for b in digest.bytes:
    result.add(toHex(int(b), 2).toLowerAscii())

proc applyDevEnvToRunEdge*(action: var BuildAction;
                           ops: openArray[DevEnvShellOp];
                           identity: ContentDigest;
                           inheritedValue: proc (name: string): string;
                           caseInsensitive = HostEnvNamesAreCaseInsensitive):
    seq[string] =
  ## Apply the contribution ``ops`` to ``action`` and fold ``identity``
  ## (``devEnvRunEdgeIdentity(ops)``) into its weak fingerprint. See the
  ## module header for the merge and keying rules.
  ##
  ## ``inheritedValue`` answers what a name would hold if the action
  ## inherited it: the engine process's environment, read now (empty means
  ## unset). It is a parameter so the rules can be tested without touching
  ## the process environment.
  ##
  ## ``caseInsensitive`` is how environment names compare: an op, the edge's
  ## own declaration, a passthrough entry and the inherited environment name
  ## one variable when ``repro_core/process_env`` says they do (``Path`` and
  ## ``PATH`` on Windows). It defaults to the host's rule and is a parameter,
  ## as everywhere in that module, so the Windows rule runs in a test on any
  ## host; ``inheritedValue`` must answer by the same rule.
  ##
  ## Returns the names an ``unsetEnv`` op could not remove: the launch
  ## layers the action's environment over the inherited one, so an inherited
  ## value has no removal channel. The caller reports them.
  if ops.len == 0:
    return
  # The LAST entry naming a variable is the edge's declaration: the launch
  # reads ``action.env`` last-write-wins. ``declaredSpelling`` is the name
  # as that entry spells it.
  let declared = newEnvTable(caseInsensitive)
  let declaredSpelling = newEnvTable(caseInsensitive)
  for entry in action.env:
    let eq = entry.find('=')
    if eq > 0:
      declared[entry[0 ..< eq]] = entry[eq + 1 .. ^1]
      declaredSpelling[entry[0 ..< eq]] = entry[0 ..< eq]
  let passthrough = action.envPassthrough
  proc isPassthrough(name: string): bool =
    for item in passthrough:
      if sameEnvName(item, name, caseInsensitive):
        return true
    false

  # The edge's tools are resolved and its PATH is theirs: the variables that
  # pick a build tool are not the dev environment's to set (module header).
  let toolsAreResolved = classifyActionPath(action) == apdHermetic

  let env = newEnvTable(caseInsensitive)
  var touched: seq[string] = @[]
  var composedOnInherited = initHashSet[string]()
  var ignoredCwd = ""
  for op in ops:
    if op.kind == deskSetWorkingDirectory:
      continue
    # Skipped before the name is tracked at all: tracking it would declare
    # the inherited value on the edge, which is just as foreign to its tools.
    if toolsAreResolved and
        isBuildToolSelectionEnvName(op.name, caseInsensitive):
      continue
    let edgeDeclares = declared.hasKey(op.name)
    # The variable is tracked under one spelling, whatever later ops call
    # it: the edge's own when the edge declares it, otherwise the first
    # op's.
    var touchedName = ""
    for name in touched:
      if sameEnvName(name, op.name, caseInsensitive):
        touchedName = name
        break
    if touchedName.len == 0:
      touchedName =
        if edgeDeclares: declaredSpelling[op.name] else: op.name
      touched.add(touchedName)
      # Seed the base value the first time a name is touched: the edge's
      # declaration when it has one, otherwise what it would inherit.
      if edgeDeclares:
        env[touchedName] = declared[op.name]
      else:
        let inherited = inheritedValue(op.name)
        if inherited.len > 0:
          env[touchedName] = inherited
          composedOnInherited.incl(touchedName)
    case op.kind
    of deskSetEnv, deskSetPathList, deskUnsetEnv:
      if edgeDeclares:
        continue
      env.applyShellOp(op, ignoredCwd)
      composedOnInherited.excl(touchedName)
    of deskPrependPath, deskAppendPath:
      env.applyShellOp(op, ignoredCwd)
    of deskSetWorkingDirectory:
      discard

  for name in touched:
    var kept: seq[string] = @[]
    for entry in action.env:
      let eq = entry.find('=')
      if eq > 0 and sameEnvName(entry[0 ..< eq], name, caseInsensitive):
        continue
      kept.add(entry)
    action.env = kept
    if not env.hasKey(name):
      if inheritedValue(name).len > 0:
        result.add(name)
      continue
    action.env.add(name & "=" & env[name])
    if name in composedOnInherited and not isPassthrough(name):
      action.envPassthrough.add(name)

  var payload = DevEnvRunEdgeFoldDomain & "\x00" &
    digestText(action.weakFingerprint) & "\x00" & digestText(identity) & "\x00"
  var bytes = newSeq[byte](payload.len)
  for i, ch in payload:
    bytes[i] = byte(ord(ch))
  action.weakFingerprint = blake3DomainDigest(bytes, hdActionFingerprint)
