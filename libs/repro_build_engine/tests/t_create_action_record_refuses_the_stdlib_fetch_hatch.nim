## A create-action record cannot claim the standard library's fetch hatch
## (SEC-866; Sandbox-And-Monitoring.md, "The hatch belongs to the standard
## library").
##
## A record is parsed by the engine (`parseCreatedActionSpec`), not by the
## DSL, so the DSL's refusal in `buildAction` does not cover it. Each spelling
## the standard library's fetch edges use -- the reserved tag, the archive
## justification, the git one and the cargo vendor one -- is refused when the
## record is parsed. CONTROL: a hatch with a reason of its own round-trips.

import std/[strutils, unittest]

import repro_build_engine

proc recordWith(hatch: string): string =
  var spec = initCreatedActionSpec("recipe.created-fetch",
    ["/bin/sh", "-c", "true"])
  spec.networkEscapeHatch = hatch
  createActionRecord(spec)

suite "a create-action record and the standard library's fetch hatch":
  test "every standard-library spelling is refused":
    for hatch in [
        "stdlib-fetch: downloads a pinned archive and verifies it against " &
          "its SHA-256 before anything reads it",
        "stdlib-fetch: anything at all",
        "downloads a pinned archive and verifies it against its SHA-256 " &
          "before anything reads it",
        "fetches a git source pinned by its object id and verifies its " &
          "archive against its SHA-256",
        "downloads pinned crate archives, verifying each against its " &
          "SHA-256 before anything reads it, and fetches git sources " &
          "pinned by their object ids"]:
      checkpoint hatch
      var why = ""
      try:
        discard parseCreatedActionSpec(recordWith(hatch))
      except ValueError as err:
        why = err.msg
      check "standard library's" in why

  test "CONTROL: a hatch with its own reason round-trips":
    let spec = parseCreatedActionSpec(
      recordWith("talks to the build farm's license server"))
    check spec.networkEscapeHatch == "talks to the build farm's license server"
