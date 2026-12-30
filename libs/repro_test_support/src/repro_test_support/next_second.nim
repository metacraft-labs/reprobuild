## Waiting for the clock's next second.
##
## A binary-cache manifest carries its signing time in whole seconds, and the
## server takes a replacement only when it was signed after the manifest it
## replaces. A test that publishes an entry and replaces it at once has to
## let that second pass first.

import std/[os, times]

proc waitForNextSecond*() =
  ## Returns once the clock shows a later second than at the call.
  let start = getTime().toUnix
  while getTime().toUnix <= start:
    sleep(10)
