## The standard library's fetch hatch, reserved to its own fetch edges
## (SEC-866; Sandbox-And-Monitoring.md, "The hatch belongs to the standard
## library").
##
## One list, read by the DSL (`buildAction`, `withNetworkEscapeHatch`), the
## engine (a create-action record) and the build report, so the three cannot
## drift apart.

import std/strutils

const
  StdlibFetchHatchTag* = "stdlib-fetch: "
    ## The prefix the standard library's fetch edges carry in front of their
    ## justification.

  StdlibFetchHatchTexts* = [
    "downloads a pinned archive and verifies it against",
    "fetches a git source pinned by its object id",
    "downloads pinned crate archives"]
    ## The openings of the standard library's own justifications.

proc claimsStdlibFetchHatch*(justification: string): bool =
  ## Whether `justification` spells the reserved tag or one of the standard
  ## library's justifications, which only its own fetch edges may carry.
  let plain = justification.strip()
  if plain.startsWith(StdlibFetchHatchTag.strip()):
    return true
  for text in StdlibFetchHatchTexts:
    if plain.startsWith(text):
      return true
  false
