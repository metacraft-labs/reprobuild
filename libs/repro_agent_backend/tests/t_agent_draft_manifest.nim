## The manifest drafted for an accepted change keeps what its author wrote
## (`Remix-Protocol.md` §"Canonical form": health checks run in the order
## written). Real encoder; nothing to mock.

import std/[strutils, unittest]

import repro_remix
import repro_agent_backend

suite "Agent backend — the drafted manifest":

  test "health checks keep the order given":
    let checks = @[
      HealthCheck(kind: hcSocketListening, target: "z", timeoutSeconds: 5),
      HealthCheck(kind: hcUnitActive, target: "b", timeoutSeconds: 5),
      HealthCheck(kind: hcUnitActive, target: "a", timeoutSeconds: 5)]
    var author: Digest32
    author[0] = 1
    let m = draftManifest(
      OwnershipRecord(recipeName: "greeter", catalogRoot: "/recipes",
        recipeTreeDigest: repeat("0a", 32)),
      InterfaceIdentity(), "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n", "Greet.",
      "x86_64-linux", checks, KeyId(author))
    check m.healthChecks == checks
    check decodeManifest(encodeManifest(m)).healthChecks == checks
