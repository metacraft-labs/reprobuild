## A recipe declares an edge's width range on ``buildAction``
## (docs/runquota-policy.md, "Actions that run a parallel tool").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE FAILS UNDER.
##
## * ``sizedBy`` with ``width = 2..8`` asks for 2000..8000 milli with that
##   flag; ``width = 4..4`` asks for exactly 4000; ``sizedBy`` alone keeps
##   the default 1..64 slots. Mutation: ``declaredWidth`` returning ``base``
##   (the declaration ignored).
## * On a typed sized call (``make``), ``width`` replaces the table's range
##   and keeps the call's own flag (``-j``). Mutation: the declared range
##   applied only to ``sizedBy`` edges.
## * Refused, naming the action: a ``width`` with no width flag, a minimum
##   below one, a minimum above the preferred width, a preferred width above
##   ``MaxDeclaredSlots``. Mutation: the no-flag check dropped (an unsized
##   action carries a range no command is told about).
## * An unsized action with no ``width`` keeps the one-slot default (all
##   zero), as before.
##
## NO MOCKS: ``buildAction`` itself, outside provider mode, as other unit
## tests of the DSL call it.

import std/[strutils, unittest]

import repro_project_dsl
import repro_project_dsl/sized_tools

proc command(id: string; sizedBy = ""; width: Slice[int] = 0 .. 0):
    BuildActionDef =
  buildAction(id, inlineExecCall(@["tool", "--workers", "1"]),
    outputs = @["out/" & id], sizedBy = sizedBy, width = width)

proc refusal(body: proc ()): string =
  try:
    body()
    ""
  except ValueError as e:
    e.msg

suite "a recipe declares an edge's width":
  test "a declared range replaces sizedBy's default range":
    let ranged = command("ranged", sizedBy = "--workers", width = 2 .. 8)
    check ranged.cpuMinMilli == 2000'u32
    check ranged.cpuPreferredMilli == 8000'u32
    check ranged.widthFlag == "--workers"
    let exact = command("exact", sizedBy = "--workers", width = 4 .. 4)
    check exact.cpuMinMilli == 4000'u32
    check exact.cpuPreferredMilli == 4000'u32
    let flagOnly = command("flag-only", sizedBy = "--workers")
    check flagOnly.cpuMinMilli == SizedMinMilli
    check flagOnly.cpuPreferredMilli == SizedPreferredMilli
    check flagOnly.widthFlag == "--workers"

  test "on a typed sized call the range is replaced and the flag kept":
    let make = PublicCliCall(packageName: "make", executableName: "makeBin")
    let typed = buildAction("typed-make", make, outputs = @["out/m"],
      width = 3 .. 6)
    check typed.widthFlag == "-j"
    check typed.cpuMinMilli == 3000'u32
    check typed.cpuPreferredMilli == 6000'u32
    let untouched = buildAction("typed-make-default", make,
      outputs = @["out/m2"])
    check untouched.widthFlag == "-j"
    check untouched.cpuPreferredMilli == SizedPreferredMilli

  test "an unsized action without a width keeps the one-slot default":
    let plain = command("plain")
    check plain.cpuMinMilli == 0'u32
    check plain.cpuPreferredMilli == 0'u32
    check plain.widthFlag == ""

  test "refusals name the action and say why":
    let noFlag = refusal(proc () = discard command("no-flag", width = 2 .. 4))
    check "no-flag" in noFlag
    check "no width flag" in noFlag
    for (id, slots) in [("below-one", 0 .. 4), ("inverted", 5 .. 2),
                        ("too-wide", 1 .. MaxDeclaredSlots + 1)]:
      let message = refusal(proc () =
        discard command(id, sizedBy = "--workers", width = slots))
      checkpoint id & ": " & message
      check id in message
      check "1 <= min <= preferred" in message
    # The widest allowed preferred width is accepted.
    check command("widest", sizedBy = "--workers",
      width = 1 .. MaxDeclaredSlots).cpuPreferredMilli ==
      uint32(MaxDeclaredSlots) * 1000'u32
