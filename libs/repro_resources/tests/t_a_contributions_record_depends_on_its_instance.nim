## A service instance's cross-process contributions are stored as a record
## of their own, and that record depends on the instance it belongs to.
##
## The dependency is what the store's sweep orders by: a record is swept
## before what it depends on, and a record kept in use keeps what it
## depends on. Without the edge the contributions of a running instance are
## an unrelated record, and nothing ties their lifetime to the instance's.

import std/[os, tempfiles, unittest]

import repro_project_dsl
import repro_resources
import repro_resources/service_identity
import repro_resources/service_registry

proc keyFor(identity: string): ServiceInstanceKey =
  ServiceInstanceKey(identityKind: sikStable, identity: identity,
                     scope: sscWorkspace, scopeKey: "workspace-id-0001")

proc contribution(contributor: string; members: seq[string]):
    ServiceContribution =
  ServiceContribution(point: "relyingParties", contributor: contributor,
    operation: "coAppend", precedence: "epSet", members: members,
    site: "recipe.nim:1")

suite "the contributions record depends on its instance":
  test "a deposit writes the record with the instance as its one dependency":
    let root = createTempDir("contributions-edge-", "")
    defer: removeDir(root)
    let key = keyFor("com.example.idp")
    discard depositServiceContributions(root, key, "consumerA",
      [contribution("consumerA", @["a-1", "a-2"])])
    let rec = readStateRecord(openStateStore(root),
      serviceContributionsAddress(key))
    check rec.present
    check rec.dependsOn == @[serviceInstanceAddress(key)]

  test "a withdrawal rewrites the record and keeps the dependency":
    let root = createTempDir("contributions-edge-", "")
    defer: removeDir(root)
    let key = keyFor("com.example.idp")
    discard depositServiceContributions(root, key, "consumerA",
      [contribution("consumerA", @["a-1"])])
    discard depositServiceContributions(root, key, "consumerA", [])
    let rec = readStateRecord(openStateStore(root),
      serviceContributionsAddress(key))
    check readServiceContributions(root, key).contributions.len == 0
    check rec.dependsOn == @[serviceInstanceAddress(key)]
