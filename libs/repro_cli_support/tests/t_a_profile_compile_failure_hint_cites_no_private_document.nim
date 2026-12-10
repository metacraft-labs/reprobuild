## A profile compile failure's hints are for the person who ran the command.
##
## Every `repro home` / `repro infra` / `repro system` command that compiles
## a profile reports a compile failure through `formatProfileCompileError`
## (directly, or through `formatCompileAdaptFailure`). The message used to end
## with two hints that did not hold up for a reader of the output:
##
## - one sent the reader to a document by file name in a specification set
##   that is not published, for a "migration recipe" that only concerns
##   profiles being migrated -- not an arbitrary compile failure such as a
##   configuration-trust refusal. A user of the public CLI cannot open it.
## - the other told the reader to run the plan command "to see whether the
##   issue is profile syntax vs. an apply-side problem", even when the command
##   that failed WAS the plan command: it repeated the command just run.
##
## The rule this pins: the output cites no unpublished document, every hint
## explains itself, and the plan hint appears only when the failing command
## is not the plan command it would suggest.

import std/[strutils, unittest]

import repro_cli_support/home

const
  profilePath = "/home/u/.config/repro/home.nim"
  diagnostic = "home.nim(3, 1) Error: undeclared identifier: 'nope'"

proc citesNoUnpublishedDocument(message: string) =
  check "Profile-Migration-Patterns" notin message
  check "internal specification" notin message.toLowerAscii
  check "migration recipe" notin message.toLowerAscii

suite "profile compile failure hints":

  test "repro home plan: no unpublished document, no hint to run plan":
    let message = formatProfileCompileError("repro home plan", profilePath,
      diagnostic, planCommand = "repro home plan")
    check message.startsWith(
      "repro home plan: profile compilation failed for " & profilePath)
    check diagnostic in message
    citesNoUnpublishedDocument(message)
    check "`repro home plan`" notin message
    # What is left is still a hint that says what to do.
    check "hint:" in message

  test "repro home plan through the compile-adapt path omits the plan hint":
    let outcome = CompileAdaptOutcome(compileError: diagnostic)
    let message = formatCompileAdaptFailure("repro home plan", profilePath,
      outcome)
    check diagnostic in message
    citesNoUnpublishedDocument(message)
    check "`repro home plan`" notin message

  test "repro home apply --plan is the plan: no hint to run it again":
    let message = formatProfileCompileError("repro home apply --plan",
      profilePath, diagnostic, planCommand = "repro home apply --plan")
    citesNoUnpublishedDocument(message)
    check "`repro home apply --plan`" notin message

  test "repro system plan: no hint to run the command just run":
    let message = formatProfileCompileError("repro system plan",
      profilePath, diagnostic, planCommand = "repro system plan")
    citesNoUnpublishedDocument(message)
    check "`repro system plan`" notin message

  test "repro home apply keeps the plan hint, without the unpublished one":
    let outcome = CompileAdaptOutcome(compileError: diagnostic)
    let message = formatCompileAdaptFailure("repro home apply", profilePath,
      outcome)
    check message.startsWith(
      "repro home apply: profile compilation failed for " & profilePath)
    check diagnostic in message
    citesNoUnpublishedDocument(message)
    check "`repro home plan`" in message

  test "repro system apply names its own plan command":
    let message = formatProfileCompileError("repro system apply",
      profilePath, diagnostic, planCommand = "repro system plan")
    citesNoUnpublishedDocument(message)
    check "`repro system plan`" in message
