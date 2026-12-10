## Several enabled instances of one activity keep their persisted
## configurable values apart.
##
## A configurable's scope-derived name comes from its declaration site,
## which is the same for every instance of the activity that declares
## it. One activity enabled several times in one evaluation -- the
## `for envName in [...]: enable batchWorker(...) as envName` shape of a
## system -- therefore needs the instance key in the persistent
## identity: `activity.batchWorker[us].region`, and `<id>[us]` for an
## explicit id. Without it the instances shared one lookup key: a value
## set for one instance was persisted under an evaluation-order suffix
## (`...region#1`), and a reload in a fresh `evalConfig` failed closed
## with `EAmbiguousLookup` because every instance claimed the first
## entry.
##
## The test runs the real `evalConfig`, `prSet` contribution, RBCG
## encode and `decodeRbcgInto` reload path. No mocks.

import std/[strutils, tables, unittest]
import repro_dsl_stdlib/configurables

const
  Envs = ["us", "eu", "ap"]

proc batchWorker(): Configurable[string] =
  ## The activity's entry point. Its declaration is named under the
  ## activity's kind-prefixed scope, `activity.batchWorker.region`.
  scope "activity":
    scope "batchWorker":
      config:
        ## Region the worker runs in.
        region = "none"
      result = region

proc apiServer(): Configurable[int] =
  ## An activity whose configurable carries an explicit id.
  scope "activity":
    scope "apiServer":
      config:
        ## TCP port the API server binds.
        ## @id api-server-port
        port = 8080
      result = port

type Handles = Table[string, Configurable[string]]

proc valueFor(env: string): string = "region-of-" & env

proc enableKeyed(envs: openArray[string]; persisted: seq[byte] = @[];
                 setValues = false): (ConfigContext, Handles) =
  ## A system enabling `batchWorker` once per environment, each instance
  ## named by its environment. With `setValues`, each instance gets its
  ## own value through a `prSet` contribution (the out-of-source path a
  ## `repro home set` takes); otherwise it carries none and reads what
  ## the persisted envelope recorded.
  var handles = initTable[string, Configurable[string]]()
  let ctx = evalConfig:
    if persisted.len > 0:
      decodeRbcgInto(currentContext(), persisted)
    for envName in envs:
      enableActivity "batchWorker", envName:
        let region = batchWorker()
        handles[envName] = region
        if setValues:
          region.set(valueFor(envName))
  (ctx, handles)

proc entryNames(envelope: seq[byte]): seq[string] =
  for n in decodeRbcg(envelope).nodes:
    if n.scopeDerivedName.len > 0:
      result.add n.scopeDerivedName

suite "activity instances keep their persisted configurables":

  test "control: an activity enabled once persists and reloads under its plain name":
    var handle: Configurable[string]
    let first = evalConfig:
      enableActivity "batchWorker":
        handle = batchWorker()
        handle.set(valueFor("us"))
    let envelope = encodeRbcg(first)
    check entryNames(envelope) == @["activity.batchWorker.region"]

    var reloaded: Configurable[string]
    let again = evalConfig:
      decodeRbcgInto(currentContext(), envelope)
      enableActivity "batchWorker":
        reloaded = batchWorker()
    check again.read(reloaded) == valueFor("us")

  test "three instances from one loop each persist and reload their own value":
    let (first, setHandles) = enableKeyed(Envs, setValues = true)
    for env in Envs:
      check first.read(setHandles[env]) == valueFor(env)
    let envelope = encodeRbcg(first)

    # (a) one entry per instance, named by its instance key.
    check entryNames(envelope) == @[
      "activity.batchWorker[us].region",
      "activity.batchWorker[eu].region",
      "activity.batchWorker[ap].region"]

    # (b) a fresh evaluation reads each instance's own value back.
    let (again, handles) = enableKeyed(Envs, envelope)
    for env in Envs:
      check again.read(handles[env]) == valueFor(env)

    # (c) moving "eu" to the front keeps every value with its instance.
    let (reordered, moved) = enableKeyed(["eu", "us", "ap"], envelope)
    for env in Envs:
      check reordered.read(moved[env]) == valueFor(env)

    # Removing an instance leaves the others' values where they were.
    let (fewer, remaining) = enableKeyed(["us", "ap"], envelope)
    check fewer.read(remaining["us"]) == valueFor("us")
    check fewer.read(remaining["ap"]) == valueFor("ap")

  test "an explicit id is unique within its instance, not across instances":
    var ports = initTable[string, Configurable[int]]()
    let first = evalConfig:
      for envName in Envs:
        enableActivity "apiServer", envName:
          let port = apiServer()
          ports[envName] = port
          port.set(9000 + Envs.find(envName))
    let envelope = encodeRbcg(first)
    var ids: seq[string] = @[]
    for n in decodeRbcg(envelope).nodes:
      ids.add n.explicitId
    check ids == @["api-server-port[us]", "api-server-port[eu]",
                   "api-server-port[ap]"]

    var reloaded = initTable[string, Configurable[int]]()
    let again = evalConfig:
      decodeRbcgInto(currentContext(), envelope)
      for envName in ["ap", "us", "eu"]:
        enableActivity "apiServer", envName:
          reloaded[envName] = apiServer()
    for i, env in Envs:
      check again.read(reloaded[env]) == 9000 + i

  test "a second instance without a key is refused at the second enable":
    var message = ""
    try:
      discard evalConfig:
        for envName in Envs:
          enableActivity "batchWorker":
            discard batchWorker()
    except EDuplicateActivityInstance as err:
      message = err.msg
    check message.len > 0
    # Both enable sites are named, and they are this file's lines.
    check message.count("t_activity_instances_keep_their_persisted_configurables.nim:") >= 2

  test "an unkeyed instance next to a keyed one is refused":
    expect EDuplicateActivityInstance:
      discard evalConfig:
        enableActivity "batchWorker":
          discard batchWorker()
        enableActivity "batchWorker", "eu":
          discard batchWorker()

  test "two instances with the same key are refused":
    expect EDuplicateActivityInstance:
      discard evalConfig:
        for envName in ["us", "us"]:
          enableActivity "batchWorker", envName:
            discard batchWorker()

  test "an instance key that cannot appear in a persistence key is refused":
    for bad in ["", "u]s", "u[s"]:
      expect EInvalidId:
        discard evalConfig:
          enableActivity "batchWorker", bad:
            discard batchWorker()
