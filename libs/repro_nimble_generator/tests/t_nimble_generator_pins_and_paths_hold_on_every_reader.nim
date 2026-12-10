## Pins and paths the generator and the client must read the same way.
##
## * An `[[override]]` pin is kept or refused, never dropped: a `commit`
##   beside an empty `origin` is refused (the generator and the client both
##   skip an override whose origin is empty), and so is a second override
##   naming an origin for one package (the generator would apply the last
##   one, the client the first).
## * Git is run against an origin only when it reads `http.curloptResolve`
##   (git 2.37 and later): an older git ignores the option and would connect
##   wherever its own lookup answers. The version is read once per binary;
##   a version that cannot be read is refused too.

import std/[net, os, strutils, tempfiles, unittest]

import repro_nimble_generator

const
  Commit = "0123456789abcdef0123456789abcdef01234567"
  Base = "schema = \"reprobuild.nimble-source-set.v1\"\n" &
    "[[extra]]\nname = \"a\"\norigin = \"https://x.invalid/a\"\n"

proc refusal(text: string): string =
  try:
    discard parseSourceSet(text, "nimble-sources.toml")
    ""
  except SourceSetError as e:
    e.msg

proc twoOrigins(first, second: string): string =
  Base &
    "[[override]]\npackage = \"" & first & "\"\n" &
    "origin = \"https://x.invalid/one\"\ncommit = \"" & Commit & "\"\n" &
    "tag = \"v1.0.0\"\nrequires = [\"nim >= 1.6\"]\n" &
    "[[override]]\npackage = \"" & second & "\"\n" &
    "origin = \"https://x.invalid/two\"\n" &
    "tag = \"v2.0.0\"\nrequires = [\"nim >= 1.6\"]\n"

suite "an [[override]] pin is kept or refused, never dropped":
  test "a commit beside an empty origin is refused":
    check "the `origin` of [[override]] is empty" in refusal(Base &
      "[[override]]\npackage = \"lib\"\norigin = \"\"\ncommit = \"" &
      Commit & "\"\n")

  test "a second override naming an origin for one package is refused":
    for (first, second) in [("lib", "lib"), ("my_lib", "MyLib")]:
      checkpoint first & " / " & second
      let why = refusal(twoOrigins(first, second))
      check "a second [[override]] of " & second.escape() in why
      check "names an `origin`" in why

  test "one origin and per-tag requires for one package still read":
    let s = parseSourceSet(Base &
      "[[override]]\npackage = \"lib\"\norigin = \"https://x.invalid/one\"\n" &
      "commit = \"" & Commit & "\"\n" &
      "[[override]]\npackage = \"lib\"\ntag = \"v1.0.0\"\n" &
      "requires = [\"nim >= 1.6\"]\n" &
      "[[override]]\npackage = \"lib\"\ntag = \"v2.0.0\"\n" &
      "requires = [\"nim >= 1.6\"]\n", "nimble-sources.toml")
    check s.overrides.len == 3
    check "a second [[override]]" in refusal(Base &
      "[[override]]\npackage = \"lib\"\ntag = \"v1.0.0\"\n" &
      "requires = [\"nim >= 1.6\"]\n" &
      "[[override]]\npackage = \"Lib\"\ntag = \"v1.0.0\"\n" &
      "requires = [\"nim >= 1.6\"]\n")

proc fakeGit(dir, banner: string): string =
  ## A git that answers `--version` with ``banner``, records every argument
  ## it is given, and succeeds without output otherwise.
  createDir(dir)
  result = dir / "git"
  let log = quoteShell(dir / "argv.log")
  writeFile(result, "#!" & findExe("sh", followSymlinks = false) & "\n" &
    "for a in \"$@\"; do printf '%s\\n' \"$a\" >> " & log & "; done\n" &
    "for a in \"$@\"; do if [ \"$a\" = --version ]; then printf '%s\\n' " &
    quoteShell(banner) & "; exit 0; fi; done\nexit 0\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

suite "origin git holds every call to the vetted addresses":
  test "a git that cannot read the resolve pin never reaches an origin":
    let v = VettedOrigin(final: parseOriginUrl("https://forge.test/x.git"),
      addresses: @[parseIpAddress("1.2.3.4")],
      connectTo: @[parseIpAddress("1.2.3.4")])
    let dir = createTempDir("origin-git-pin", "")
    defer: removeDir(dir)
    for i, (banner, runs) in [
        ("git version 2.36.9", false),
        ("git version 2.30.1 (Apple Git-130)", false),
        ("git version 2.37", false),
        ("git version +2.40.0", false),
        ("git version 2.40.0x", false),
        ("garbage", false),
        ("git version 2.37.0", true),
        ("git version 2.39.3 (Apple Git-146)", true),
        ("git version 2.45.1.windows.1", true),
        ("git version 3.0.0", true)]:
      let g = OriginGit(gitBin: fakeGit(dir / $i, banner))
      var raised = ""
      for _ in 0 .. 1:
        try:
          discard lsRemote(g, v, dir / $i / "s", DefaultLimits)
        except CatchableError as e:
          raised = $e.name
      let logged = dir / $i / "argv.log"
      let argv = if fileExists(logged): readFile(logged) else: ""
      checkpoint banner & " -> " & raised & "\n" & argv
      check argv.count("--version\n") == 1
      if runs:
        check raised == ""
        check argv.count("http.curloptResolve=forge.test:443:1.2.3.4\n") == 2
      else:
        check raised == "OriginGitError"
        check "http.curloptResolve" notin argv
        check "ls-remote" notin argv
