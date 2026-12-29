## A service instance's durable record survives a registry rebuild whole.
##
## The instance registry is rebuilt from the state store whenever the daemon
## starts. Two promises of `service_registry.nim` are pinned here:
##
##   * the record's codec carries every field of the materialised process,
##     the output log included: `repro logs` and an operator reading a
##     rebuilt entry find the instance's output where it was written;
##   * `registeredServiceInstances` lists the rebuilt entries sorted by
##     address, so two rebuilds of the same store list them alike.

import std/[json, os, strutils, tempfiles, unittest]

import repro_project_dsl
import repro_resources
import repro_resources/service_identity
import repro_resources/service_registry

proc keyFor(identity: string): ServiceInstanceKey =
  ServiceInstanceKey(identityKind: sikStable, identity: identity,
                     scope: sscWorkspace, scopeKey: "workspace-id-0001")

proc recordFor(identity: string): ServiceInstanceRecord =
  let key = keyFor(identity)
  ServiceInstanceRecord(key: key, address: serviceInstanceAddress(key),
    process: ServiceInstanceProcess(pid: 4242,
      processIdentity: "proc:" & identity,
      command: @["/bin/" & identity, "--serve"],
      workingDir: "/srv/" & identity,
      outputLog: "/store/" & identity & "/instance-output.log",
      readinessPriorMarker: "1:2:3.4/1:2:3.4"),
    startedByHolder: "holder:" & identity, startedAtUnix: 1_900_000_000)

proc alwaysUnknown(processIdentity: string): ServiceInstanceLiveness =
  silUnknown

suite "a service instance record survives the store whole":
  test "every process field round-trips through the record's codec":
    let rec = recordFor("com.example.sso")
    let back = decodeServiceInstanceAttrs(rec.address,
      ServiceInstanceAttrsTypeId, encodeServiceInstanceAttrs(rec))
    check back.key == rec.key
    check back.process.pid == 4242
    check back.process.processIdentity == "proc:com.example.sso"
    check back.process.command == @["/bin/com.example.sso", "--serve"]
    check back.process.workingDir == "/srv/com.example.sso"
    check back.process.outputLog ==
      "/store/com.example.sso/instance-output.log"
    check back.process.readinessPriorMarker == "1:2:3.4/1:2:3.4"
    check back.startedByHolder == "holder:com.example.sso"
    check back.startedAtUnix == 1_900_000_000

  test "a record written before the prior marker was kept still decodes":
    let rec = recordFor("com.example.sso")
    let node = parseJson(encodeServiceInstanceAttrs(rec))
    doAssert node["process"].hasKey("readinessPriorMarker")
    node["process"].delete("readinessPriorMarker")
    let back = decodeServiceInstanceAttrs(rec.address,
      ServiceInstanceAttrsTypeId, $node)
    check back.process.readinessPriorMarker == ""
    check back.process.outputLog == rec.process.outputLog

  test "a rebuilt registry lists its instances sorted by address":
    let root = createTempDir("instance-rebuild-", "")
    defer: removeDir(root)
    let store = openStateStore(root)
    for identity in ["com.example.zeta", "com.example.alpha",
                     "com.example.mid"]:
      let rec = recordFor(identity)
      writeStateRecord(store, ResourceStateRecord(address: rec.address,
        typeId: ServiceInstanceTypeId, attrsTypeId: ServiceInstanceAttrsTypeId,
        attrsJson: encodeServiceInstanceAttrs(rec), identity: identity,
        present: true, keepHoldersKnown: true))
    let registry = openServiceInstanceRegistry(root, alwaysUnknown)
    var listed: seq[string] = @[]
    for entry in registeredServiceInstances(registry):
      listed.add(entry.record.address)
      check entry.record.process.outputLog.endsWith("/instance-output.log")
    check listed.len == 3
    check listed == @[serviceInstanceAddress(keyFor("com.example.alpha")),
                      serviceInstanceAddress(keyFor("com.example.mid")),
                      serviceInstanceAddress(keyFor("com.example.zeta"))]
