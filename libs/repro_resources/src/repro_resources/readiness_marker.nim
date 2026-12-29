## Whether a `readiness fileExists` marker is evidence about THIS start.
##
## A marker file outlives the process that wrote it: a service killed before
## its cleanup, or one that has none, leaves it on disk. A probe that asks
## only whether the file exists is then satisfied before the next process has
## run a line. So whoever starts the process records which file is at the
## path BEFORE the start (`readinessMarkerIdentity`), and every probe of that
## start counts the marker only when a different file, or a rewritten one, is
## there (`readinessMarkerIsFresh`).
##
## THE EARLIER FILE IS IGNORED, NOT DELETED. The path is whatever the recipe
## declared, and it may be data the service keeps between runs.
##
## THE FILE IS COMPARED WITH ITSELF, NOT WITH A CLOCK. A file's modification
## time comes from the kernel's coarse clock or, on a network file system,
## from another machine, so it can read as earlier than a start it follows.
##
## Used by the dev-session supervisor for the services it owns and by the
## daemon and the readiness edge for shared instances. It imports nothing of
## either, and no codec: `readiness_edge.nim` is linked into provider
## libraries.

import std/[os, times]

from repro_core/paths import extendedPath

proc identityOf(info: FileInfo): string =
  # Not `creationTime`: on POSIX it is the inode's change time, which a
  # launcher's `chown -R` of its state directory moves without the marker
  # having been written.
  $info.id.device & ":" & $info.id.file & ":" &
    $info.lastWriteTime.toUnix & "." & $info.lastWriteTime.nanosecond

proc readinessMarkerIdentity*(path: string): string =
  ## Which file is at `path` now: "" when there is none, and otherwise a
  ## string that changes when the file is replaced or written again.
  ##
  ## For a symbolic link it covers the link and its target, because either
  ## can be what the service renews.
  if path.len == 0 or not fileExists(extendedPath(path)):
    return ""
  try:
    identityOf(getFileInfo(extendedPath(path), followSymlink = false)) & "/" &
      identityOf(getFileInfo(extendedPath(path), followSymlink = true))
  except OSError as err:
    # Removed between the two calls: there is no marker.
    #
    # The exception is named and read on purpose. Under `-d:useNimRtl`, which
    # provider libraries are built with, the pinned Nim fork emits C for an
    # unnamed `except OSError:` here that uses the exception type without
    # defining it, and the library does not compile.
    discard err.msg
    ""

proc readinessMarkerIsFresh*(path, priorMarker: string): bool =
  ## Whether the marker at `path` was written since `priorMarker` was
  ## recorded. An empty `priorMarker` means no file was there before the
  ## start, so any file counts.
  let current = readinessMarkerIdentity(path)
  current.len > 0 and current != priorMarker

proc describeStaleReadinessMarker*(path, priorMarker: string): string =
  ## The clause a readiness timeout adds when the marker exists but predates
  ## the start, and "" otherwise. Without it the message would report a
  ## missing marker beside a file the reader can see.
  if priorMarker.len > 0 and readinessMarkerIdentity(path) == priorMarker:
    "the marker " & path & " exists, but it was written before this start " &
      "and has not been written since, so it is not evidence that this " &
      "start is ready"
  else:
    ""
