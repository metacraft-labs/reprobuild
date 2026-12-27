## A scratch user for testing a Maven gate (`maven_help_plugin`) without
## Maven: a home whose local repository holds the pinned
## `maven-help-plugin` the way a host does after a FAILED download, and a
## PATH holding `mvn` and `javac`.
##
## *Mocking.* The `mvn` and `javac` it writes are stand-ins, marked
## executable. A gate only looks them up on PATH; nothing runs
## them. If something did, they fail loudly (a POSIX script that names
## itself and exits 97; on Windows a `.exe` that is not an executable), so a
## gate that reached Maven could not pass by accident. The failure markers
## are the files Maven's resolver leaves in the artifact's version directory
## when a download fails (`<file>.lastUpdated`); the gate reads no content.

import std/os

type MavenGateUser* = object
  home*: string ## the scratch home; `~/.m2/repository` is under it
  path*: string ## a PATH holding only the fake `mvn` and `javac`

proc helpPluginVersionDir*(home, version: string): string =
  ## `maven-help-plugin`'s version directory in `home`'s default local
  ## repository.
  home / ".m2" / "repository" / "org" / "apache" / "maven" / "plugins" /
    "maven-help-plugin" / version

proc mavenGateUser*(root, version: string; withJar: bool): MavenGateUser =
  ## A user under `root` whose local repository holds only the resolver's
  ## failure markers for `maven-help-plugin` `version` (and its jar when
  ## `withJar`), with `mvn` and `javac` on its PATH.
  result.home = root / "home"
  let dir = helpPluginVersionDir(result.home, version)
  createDir(dir)
  let stem = dir / ("maven-help-plugin-" & version)
  writeFile(stem & ".jar.lastUpdated", "")
  writeFile(stem & ".pom.lastUpdated", "")
  if withJar:
    writeFile(stem & ".jar", "")
  result.path = root / "bin"
  createDir(result.path)
  for tool in ["mvn", "javac"]:
    let exe = result.path / addFileExt(tool, ExeExt)
    writeFile(exe, "#!/bin/sh\necho \"maven_gate_fixture: the fake " & tool &
      " was run\" >&2\nexit 97\n")
    setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})
