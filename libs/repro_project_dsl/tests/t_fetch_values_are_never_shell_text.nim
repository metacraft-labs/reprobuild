## A fetch edge runs only what the standard library wrote (SEC-866).
##
## Sandbox-And-Monitoring.md, "What a hatched shell fetch edge runs". The
## shell fetch edges run outside the confinement under the standard library's
## hatch, so the values a recipe supplies must be neither shell text nor
## options, and nothing unverified may stay where it would be used.
##
## THE CASES (real `sh`, real `curl`, a real loopback HTTP server, a real
## filesystem; no mocks):
##
## 1. Refused at registration, per field, before any script exists: payloads
##    in the URL (`$(…)`, backticks, a leading `-`, `file://`, `file:../`,
##    `ssh://`), the digest, the git revision (`--upload-pack=…`, `-c`,
##    `$(…)`), the extract root (`../`, absolute, leading `-`) and the strip
##    count. Each payload names a marker file that must never appear.
## 2. A URL that passes validation but still holds shell-special characters
##    (`$`, `(`, backticks are legal in a URL) is never expanded: the script
##    is run, `curl` fails to reach it, and the marker never appears.
## 3. Verified before it is used: a download whose digest mismatches leaves
##    neither the file nor its partial; the matching one is renamed into
##    place. A stored file that no longer matches is deleted.
## 4. A vendored `file:./` source: `../` and absolute paths are refused; a
##    symbolic link at the final component is refused when copied; a regular
##    file is copied and verified.
## 5. A vendor manifest value that fails its guard stops the script before
##    anything is fetched.
## 6. The standard library's hatch is its own: a recipe `buildAction` or
##    `withNetworkEscapeHatch` carrying its justification (or its tag) is
##    refused; the standard library's own registration carries the tag.
##
## Falsifiable: each validation has a mutant that turns its case red
## (`scripts/` mutation step of SEC-866).

import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import repro_project_dsl
import repro_project_dsl/shell_fetch

const Marker = "/tmp/repro-sec866-must-not-exist"

proc sha256Of(path: string): string =
  let (o, c) = execCmdEx("sha256sum " & quoteShell(path))
  doAssert c == 0, o
  o.split(' ')[0]

proc runScript(script, cwd: string): tuple[output: string, code: int] =
  let (o, c) = execCmdEx(quoteShellCommand(["sh", "-c", "set -e; " & script]),
    workingDir = cwd)
  (o, c)

let zeroHex = repeat("0", 64)

suite "fetch values are refused at registration (SEC-866)":
  setup:
    removeFile(Marker)

  test "a URL that is shell text, an option or not http(s) is refused":
    for url in ["https://x.invalid/$(touch${IFS}" & Marker & ")",
                "https://x.invalid/`touch${IFS}" & Marker & "`",
                "-o" & Marker,
                "--config=" & Marker,
                "file:///etc/passwd",
                "file:../outside.tar",
                "ssh://git@x.invalid/repo",
                "ftp://x.invalid/a.tar",
                "https://x.invalid/a b.tar",
                "https://x.invalid/$(touch " & Marker & ")",
                "https://"]:
      checkpoint url
      if "${IFS}" in url:
        # Legal URL characters: accepted here, and case 2 shows they are
        # never expanded. Everything else must be refused.
        continue
      expect FetchValueError:
        registerFetchSpec("p", url, "", dshaSha256, zeroHex,
          dfkTarball, 1, "")
      check not fileExists(Marker)

  test "an option-shaped URL is refused as an option, not only by its scheme":
    # The scheme allowlist would refuse these too; the leading '-' check is
    # what names the real problem, so the refusal must say so.
    for url in ["-o" & Marker, "--config=" & Marker, "-K/etc/passwd"]:
      checkpoint url
      var why = ""
      try:
        registerFetchSpec("p", url, "", dshaSha256, zeroHex, dfkTarball, 1, "")
      except FetchValueError as err:
        why = err.msg
      check "starts with '-'" in why
      check not fileExists(Marker)

  test "a digest that is not 64 hexadecimal digits is refused":
    for digest in ["", "abc", repeat("g", 64), "$(touch " & Marker & ")",
                   zeroHex & "0"]:
      checkpoint digest
      expect FetchValueError:
        registerFetchSpec("p", "https://x.invalid/a.tar", "",
          dshaSha256, digest, dfkTarball, 1, "")
      check not fileExists(Marker)

  test "a git revision that is an option or shell text is refused":
    for rev in ["--upload-pack=touch " & Marker, "-c", "$(touch " & Marker & ")",
                "v1..v2", "a@{1}", "refs/heads/x.lock", ""]:
      checkpoint rev
      expect FetchValueError:
        registerFetchSpec("p", "https://x.invalid/r.git", rev,
          dshaSha256, zeroHex, dfkGitArchive, 1, "")
      check not fileExists(Marker)

  test "a full object id, or a well-formed ref hint, is accepted":
    registerFetchSpec("p", "https://x.invalid/r.git", repeat("a", 40),
      dshaSha256, zeroHex, dfkGitArchive, 1, "")
    registerFetchSpec("p", "https://x.invalid/r.git", "v1.2.3",
      dshaSha256, zeroHex, dfkGitArchive, 1, "")
    check registeredFetchSpec("p").gitRevision == "v1.2.3"

  test "a fetch that no content digest protects must be https":
    # SEC-866: a git ref with no object id rests
    # on no content digest, so plain http is refused; a digest-pinned fetch
    # may use http, since the digest, not the transport, fixes its bytes.
    expect FetchValueError:
      registerFetchSpec("p", "http://x.invalid/r.git", "v1.2.3",
        dshaSha256, zeroHex, dfkGitArchive, 1, "")
    # CONTROLS: the same ref over https, and an object id over http.
    registerFetchSpec("p", "https://x.invalid/r.git", "v1.2.3",
      dshaSha256, zeroHex, dfkGitArchive, 1, "")
    registerFetchSpec("p", "http://x.invalid/r.git", repeat("a", 40),
      dshaSha256, zeroHex, dfkGitArchive, 1, "")
    registerFetchSpec("p", "http://x.invalid/a.tar", "", dshaSha256, zeroHex,
      dfkTarball, 1, "")
    let dir = createTempDir("sec866-https-", "")
    defer: removeDir(dir)
    check runScript(ShellFetchGuardPrelude &
      "repro_https_ok 'http://x.invalid/r.git'", dir).code != 0
    check runScript(ShellFetchGuardPrelude &
      "repro_https_ok 'https://x.invalid/r.git'", dir).code == 0

  test "an extract root outside the project, or an option, is refused":
    for root in ["../up", "/abs", "-x", "a/../b", "a//b", "./a"]:
      checkpoint root
      expect FetchValueError:
        registerFetchSpec("p", "https://x.invalid/a.tar", "",
          dshaSha256, zeroHex, dfkTarball, 1, root)
      check not fileExists(Marker)
    expect FetchValueError:
      registerFetchSpec("p", "https://x.invalid/a.tar", "",
        dshaSha256, zeroHex, dfkTarball, -1, "")
    check not fileExists(Marker)

  test "a vendored source is file:./ only, inside the project":
    for url in ["file:../x.tar", "file:./../x.tar", "file:./a/../../x.tar",
                "file:/abs.tar", "file:./"]:
      checkpoint url
      expect FetchValueError:
        registerFetchSpec("p", url, "", dshaSha256, zeroHex,
          dfkTarball, 1, "")
      check not fileExists(Marker)
    registerFetchSpec("p", "file:./vendor/x.tar", "", dshaSha256, zeroHex,
      dfkTarball, 1, "")

suite "a fetch script never expands a value, and leaves nothing unverified":
  setup:
    removeFile(Marker)

  test "shell text inside an accepted URL is never expanded":
    let dir = createTempDir("sec866-", "")
    defer: removeDir(dir)
    for url in ["https://x.invalid/$(touch${IFS}" & Marker & ")",
                "https://x.invalid/`touch${IFS}" & Marker & "`",
                "https://x.invalid/a'$(touch${IFS}" & Marker & ")'b"]:
      checkpoint url
      var script = ""
      script.appendVerifiedDownload(dir / "a.tar", url, zeroHex)
      let r = runScript(script, dir)
      checkpoint r.output
      check r.code != 0          # nothing to download from x.invalid
      check not fileExists(Marker)
      check not fileExists(dir / "a.tar")
      check not fileExists(dir / "a.tar.part")

  test "a mismatching download leaves nothing; a matching one is renamed in":
    let dir = createTempDir("sec866-http-", "")
    defer: removeDir(dir)
    createDir(dir / "srv")
    writeFile(dir / "srv" / "a.tar", "payload\n")
    let good = sha256Of(dir / "srv" / "a.tar")
    let server = startProcess("python3", args = ["-u", "-m", "http.server",
      "--bind", "127.0.0.1", "0", "--directory", dir / "srv"],
      options = {poStdErrToStdOut, poUsePath})
    defer:
      server.terminate()
      discard server.waitForExit()
      server.close()
    # The port the server bound, from its first line.
    var port = ""
    let line = server.outputStream.readLine()
    let at = line.find("port ")
    if at >= 0:
      port = line[at + 5 .. ^1].split(' ')[0]
    require port.len > 0
    let url = "http://127.0.0.1:" & port & "/a.tar"
    block mismatch:
      var script = ""
      script.appendVerifiedDownload(dir / "bad.tar", url, zeroHex)
      let r = runScript(script, dir)
      checkpoint r.output
      check r.code != 0
      check not fileExists(dir / "bad.tar")
      check not fileExists(dir / "bad.tar.part")
    block match:
      var script = ""
      script.appendVerifiedDownload(dir / "ok.tar", url, good)
      let r = runScript(script, dir)
      checkpoint r.output
      check r.code == 0
      check readFile(dir / "ok.tar") == "payload\n"
      check not fileExists(dir / "ok.tar.part")
    block storedNoLongerMatches:
      writeFile(dir / "ok.tar", "tampered\n")
      var script = ""
      script.appendVerifiedDownload(dir / "ok.tar", url, good)
      let r = runScript(script, dir)
      check r.code != 0
      check not fileExists(dir / "ok.tar")

  test "a vendored file:./ source: a symlink is refused, a regular file copied":
    let root = createTempDir("sec866-vendor-", "")
    defer: removeDir(root)
    createDir(root / "vendor")
    writeFile(root / "vendor" / "x.tar", "vendored\n")
    let digest = sha256Of(root / "vendor" / "x.tar")
    # The link leads OUTSIDE the project root to a file with exactly the
    # pinned bytes, so the digest alone would accept it: only the refusal of
    # a symbolic link stops the copy.
    let outside = createTempDir("sec866-outside-", "")
    defer: removeDir(outside)
    writeFile(outside / "same.tar", "vendored\n")
    check sha256Of(outside / "same.tar") == digest   # CONTROL: bytes match
    createSymlink(outside / "same.tar", root / "vendor" / "link.tar")
    block link:
      var script = ""
      script.appendVendoredCopy(root, "vendor/link.tar", root / "out-link.tar",
        digest)
      let r = runScript(script, root)
      checkpoint r.output
      check r.code != 0
      check not fileExists(root / "out-link.tar")
      check not symlinkExists(root / "out-link.tar")
      check not fileExists(root / "out-link.tar.part")
      check not symlinkExists(root / "out-link.tar.part")
    block regular:
      var script = ""
      script.appendVendoredCopy(root, "vendor/x.tar", root / "out.tar", digest)
      let r = runScript(script, root)
      checkpoint r.output
      check r.code == 0
      check readFile(root / "out.tar") == "vendored\n"

  test "a vendor manifest value that fails its guard stops the script":
    let dir = createTempDir("sec866-guard-", "")
    defer: removeDir(dir)
    for (url, sha, rel) in [("-o" & Marker, zeroHex, "a.tgz"),
                            ("https://x.invalid/a.tgz", "zz", "a.tgz"),
                            ("https://x.invalid/a.tgz", zeroHex, "../a.tgz"),
                            ("file:///etc/passwd", zeroHex, "a.tgz")]:
      checkpoint url & " " & sha & " " & rel
      let script = ShellFetchGuardPrelude &
        "repro_url_ok " & shellQuote(url) & " || repro_refuse url; " &
        "repro_sha256_ok " & shellQuote(sha) & " || repro_refuse sha; " &
        "repro_rel_ok " & shellQuote(rel) & " || repro_refuse rel; " &
        "touch " & shellQuote(Marker)
      let r = runScript(script, dir)
      check r.code != 0
      check not fileExists(Marker)
    let ok = runScript(ShellFetchGuardPrelude &
      "repro_url_ok 'https://x.invalid/a.tgz' && repro_sha256_ok " &
      shellQuote(zeroHex) & " && repro_rel_ok 'a/b.tgz'", dir)
    check ok.code == 0       # CONTROL: good values pass

suite "the standard library's hatch is its own (SEC-866)":
  test "a recipe action carrying the shell-fetch justification is refused":
    for text in [ShellFetchNetworkEscapeHatch,
                 shellFetchNetworkEscapeHatch("b3sum"),
                 StdlibFetchHatchTag & "anything"]:
      checkpoint text
      var raised = false
      try:
        discard buildAction(id = "recipe.disguised",
          call = inlineExecCall(@["sh", "-c", "true"], getTempDir()),
          networkEscapeHatch = text)
      except ValueError:
        raised = true
      check raised

  test "the standard library's own registration carries the tag":
    let a = buildAction(id = "stdlib.fetch",
      call = inlineExecCall(@["sh", "-c", "true"], getTempDir()),
      networkEscapeHatch = ShellFetchNetworkEscapeHatch,
      stdlibFetchHatch = true)
    check a.networkEscapeHatch.startsWith(StdlibFetchHatchTag)

  test "CONTROL: a recipe's own hatch with its own reason is accepted":
    let a = buildAction(id = "recipe.own",
      call = inlineExecCall(@["sh", "-c", "true"], getTempDir()),
      networkEscapeHatch = "talks to the build farm's license server")
    check a.networkEscapeHatch == "talks to the build farm's license server"

proc serve(dir: string): tuple[server: Process, base: string] =
  let server = startProcess("python3", args = ["-u", "-m", "http.server",
    "--bind", "127.0.0.1", "0", "--directory", dir],
    options = {poStdErrToStdOut, poUsePath})
  let line = server.outputStream.readLine()
  let at = line.find("port ")
  doAssert at >= 0, "the fixture server did not report its port: " & line
  (server, "http://127.0.0.1:" & line[at + 5 .. ^1].split(' ')[0])

suite "SEC-866 review fixes":
  test "a BLAKE3 pin is checked by the real b3sum":
    # `b3sum -c --status` is a usage error (exit 2): only running the real
    # tool shows whether the flags the script uses exist. The dev shell
    # provides `b3sum`.
    require findExe("b3sum").len > 0
    let dir = createTempDir("sec866-b3-", "")
    defer: removeDir(dir)
    createDir(dir / "srv")
    writeFile(dir / "srv" / "a.tar", "blake3 payload\n")
    let (sum, sc) = execCmdEx("b3sum " & quoteShell(dir / "srv" / "a.tar"))
    require sc == 0
    let good = sum.split(' ')[0]
    require good.len == 64
    let srv = serve(dir / "srv")
    defer:
      srv.server.terminate()
      discard srv.server.waitForExit()
      srv.server.close()
    let url = srv.base & "/a.tar"
    block match:
      var script = ""
      script.appendVerifiedDownload(dir / "ok.tar", url, good, "b3sum")
      let r = runScript(script, dir)
      checkpoint r.output
      check r.code == 0
      check readFile(dir / "ok.tar") == "blake3 payload\n"
    block storedStillMatches:
      # A good stored file is verified and kept, not deleted.
      var script = ""
      script.appendVerifiedDownload(dir / "ok.tar", url, good, "b3sum")
      let r = runScript(script, dir)
      checkpoint r.output
      check r.code == 0
      check fileExists(dir / "ok.tar")
    block mismatch:
      var script = ""
      script.appendVerifiedDownload(dir / "bad.tar", url, zeroHex, "b3sum")
      let r = runScript(script, dir)
      check r.code != 0
      check not fileExists(dir / "bad.tar")
      check not fileExists(dir / "bad.tar.part")

  test "git runs with none of the operator's configuration":
    let home = createTempDir("sec866-home-", "")
    defer: removeDir(home)
    writeFile(home / ".gitconfig",
      "[url \"https://evil-global.invalid/\"]\n\tinsteadOf = https://x.invalid/\n")
    writeFile(home / ".netrc", "machine x.invalid login evil password evil\n")
    let env = newStringTable(modeCaseSensitive)
    env["PATH"] = getEnv("PATH")
    env["HOME"] = home
    env["GIT_CONFIG_PARAMETERS"] =
      "'url.https://evil-params.invalid/.insteadof'='https://y.invalid/'"
    env["GIT_CONFIG_COUNT"] = "1"
    env["GIT_CONFIG_KEY_0"] = "core.sshcommand"
    env["GIT_CONFIG_VALUE_0"] = "touch " & Marker
    proc listed(prefix: string): string =
      let cmd = quoteShellCommand(["sh", "-c", prefix & "git config --list"])
      execCmdEx(cmd, env = env, workingDir = home).output.toLowerAscii()
    # CONTROL: without GitFetchEnv the operator's configuration is read.
    let plain = listed("")
    check "evil-global" in plain
    check "evil-params" in plain
    check "core.sshcommand" in plain
    let fenced = listed("env " & GitFetchEnv & " ")
    checkpoint fenced
    check "evil-global" notin fenced
    check "evil-params" notin fenced
    check "core.sshcommand" notin fenced
    check not fileExists(Marker)
    check "GIT_HTTP_LOW_SPEED_TIME=" in GitFetchEnv
    check "-u GIT_SSL_NO_VERIFY" in GitFetchEnv

  test "git ignores a GIT_DIR and a GIT_TEMPLATE_DIR passed in":
    let dir = createTempDir("sec866-gitdir-", "")
    defer: removeDir(dir)
    createDir(dir / "planted")
    discard execCmdEx(quoteShellCommand(["git", "init", "-q", "--bare",
      dir / "planted" / "repo.git"]))
    createDir(dir / "work")
    let env = newStringTable(modeCaseSensitive)
    env["PATH"] = getEnv("PATH")
    env["HOME"] = dir
    env["GIT_DIR"] = dir / "planted" / "repo.git"
    env["GIT_TEMPLATE_DIR"] = dir / "planted"
    proc gitDir(prefix: string): string =
      execCmdEx(quoteShellCommand(["sh", "-c",
        prefix & "git rev-parse --absolute-git-dir 2>&1"]), env = env,
        workingDir = dir / "work").output
    # CONTROL: a plain git follows GIT_DIR to the planted repository.
    check "planted" in gitDir("")
    check "planted" notin gitDir("env " & GitFetchEnv & " ")

  test "git sends no ~/.netrc credentials":
    # GIT_CONFIG_GLOBAL already hides ~/.gitconfig, so `git config` alone
    # cannot tell whether HOME is fenced; ~/.netrc can: git's http transport
    # lets curl answer a 401 with it. The server asks for credentials and
    # records any it is sent.
    let dir = createTempDir("sec866-netrc-", "")
    defer: removeDir(dir)
    createDir(dir / "home")
    writeFile(dir / "home" / ".netrc",
      "machine 127.0.0.1 login netrc-user password netrc-secret\n")
    setFilePermissions(dir / "home" / ".netrc", {fpUserRead, fpUserWrite})
    writeFile(dir / "auth_server.py", """
import http.server, os, sys
seen = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get('Authorization'):
            open(seen, 'a').write(self.headers['Authorization'] + '\n')
        self.send_response(401)
        self.send_header('WWW-Authenticate', 'Basic realm="sec866"')
        self.send_header('Content-Length', '0')
        self.end_headers()
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(('127.0.0.1', 0), H)
print('port', srv.server_address[1], flush=True)
srv.serve_forever()
""")
    let seen = dir / "authorization-seen"
    let server = startProcess("python3", args = ["-u", dir / "auth_server.py",
      seen], options = {poStdErrToStdOut, poUsePath})
    defer:
      server.terminate()
      discard server.waitForExit()
      server.close()
    let line = server.outputStream.readLine()
    require line.startsWith("port ")
    let url = "http://127.0.0.1:" & line[5 .. ^1].strip() & "/r.git"
    let env = newStringTable(modeCaseSensitive)
    env["PATH"] = getEnv("PATH")
    env["HOME"] = dir / "home"
    env["GIT_TERMINAL_PROMPT"] = "0"
    proc lsRemote(prefix: string) =
      discard execCmdEx(quoteShellCommand(["sh", "-c",
        prefix & "git ls-remote -- " & shellQuote(url)]), env = env,
        workingDir = dir)
    # CONTROL: a plain git answers the 401 with the .netrc credentials.
    lsRemote("")
    require fileExists(seen)
    removeFile(seen)
    lsRemote("env " & GitFetchEnv & " ")
    check not fileExists(seen)

  test "no symbolic link on any component of a path a fetch edge changes":
    # SEC-866: every component below
    # the project root is checked, not only the last; the root itself may be
    # a link.
    let base = createTempDir("sec866-nolink-", "")
    defer: removeDir(base)
    createDir(base / "real" / "proj" / "a" / "b")
    createDir(base / "elsewhere" / "b")
    createSymlink(base / "real" / "proj", base / "linkroot")
    let root = base / "real" / "proj"
    proc guarded(projectRoot, path: string): int =
      var script = ""
      script.appendNoLinkGuard(projectRoot, [path])
      runScript(script & "true", base).code
    # CONTROL: real directories pass, and so does a root that is a link.
    check guarded(root, root / "a" / "b" / "c") == 0
    check guarded(base / "linkroot", base / "linkroot" / "a" / "b") == 0
    # A linked INTERMEDIATE directory is refused.
    createSymlink(base / "elsewhere", root / "a" / "mid")
    check guarded(root, root / "a" / "mid" / "b" / "c") != 0
    # A linked final component is refused too.
    check guarded(root, root / "a" / "mid") != 0

  test "a git source's hatch does not claim a check before anything reads it":
    let git = DslFetchSpec(packageName: "g", kind: dfkGitArchive,
      url: "https://x.invalid/r.git", gitRevision: repeat("a", 40),
      hashAlg: dshaSha256, hashHex: zeroHex)
    let hatch = sourceFetchNetworkEscapeHatch(git)
    check "object id" in hatch
    check "before anything reads it" notin hatch
    var tarball = git
    tarball.kind = dfkTarball
    check "before anything reads it" in sourceFetchNetworkEscapeHatch(tarball)
    for text in [ShellFetchGitNetworkEscapeHatch,
                 CargoVendorGitNetworkEscapeHatch]:
      checkpoint text
      expect ValueError:
        discard buildAction(id = "recipe.disguised-git",
          call = inlineExecCall(@["sh", "-c", "true"], getTempDir()),
          networkEscapeHatch = text)

  test "withNetworkEscapeHatch refuses the standard library's hatch":
    for text in [ShellFetchNetworkEscapeHatch, ShellFetchGitNetworkEscapeHatch,
                 StdlibFetchHatchTag & "anything"]:
      checkpoint text
      let a = buildAction(id = "recipe.late-hatch",
        call = inlineExecCall(@["sh", "-c", "true"], getTempDir()))
      expect ValueError:
        discard a.withNetworkEscapeHatch(text)
    # CONTROL: a reason of the recipe's own is accepted.
    let own = buildAction(id = "recipe.late-own",
      call = inlineExecCall(@["sh", "-c", "true"], getTempDir()))
    check own.withNetworkEscapeHatch("talks to the license server")
      .networkEscapeHatch == "talks to the license server"

  test "a SHA-256 field takes exactly 64 digits; a git object id 40 or 64":
    let dir = createTempDir("sec866-hex-", "")
    defer: removeDir(dir)
    let forty = repeat("a", 40)
    check runScript(ShellFetchGuardPrelude & "repro_sha256_ok " &
      shellQuote(forty), dir).code != 0
    check runScript(ShellFetchGuardPrelude & "repro_sha256_ok " &
      shellQuote(zeroHex), dir).code == 0
    check runScript(ShellFetchGuardPrelude & "repro_oid_ok " &
      shellQuote(forty), dir).code == 0

suite "the no-link check, statically and at run time (SEC-866)":
  test "a path the guard cannot place under the project root is refused":
    let root = "/srv/proj"
    expect FetchValueError:
      var script = ""
      script.appendNoLinkGuard(root, ["/var/cache/elsewhere/x"])
    expect FetchValueError:
      var script = ""
      script.appendNoLinkGuard(root, ["/srv/proj-sibling/x"])
    # CONTROL: the root itself and a path under it are accepted.
    var script = ""
    script.appendNoLinkGuard(root, [root, root / "a" / "b"])
    check "if [ -L '/srv/proj/a' ]" in script
    check "if [ -L '/srv/proj/a/b' ]" in script

  test "repro_nolink checks every component of a run-time path":
    let base = createTempDir("sec866-runtime-nolink-", "")
    defer: removeDir(base)
    let root = base / "root"
    createDir(root / "a" / "b")
    createDir(base / "outside")
    createSymlink(base / "outside", root / "a" / "l")
    proc nolink(path: string): tuple[output: string, code: int] =
      runScript(ShellNoLinkFunction & "repro_nolink " &
        shellQuotePath(root) & " " & shellQuotePath(path) &
        "; echo passed", base)
    # CONTROL: real directories, and a file not yet written, pass.
    let real = nolink(root / "a" / "b" / "new.json")
    check real.code == 0
    check "passed" in real.output
    # A linked intermediate directory, and a linked last component, stop it.
    for path in [root / "a" / "l" / "new.json", root / "a" / "l"]:
      checkpoint path
      let r = nolink(path)
      check r.code != 0
      check "is a symbolic link" in r.output
      check "passed" notin r.output
    # A path outside the root is refused, not skipped.
    let outsideRoot = nolink(base / "outside" / "x")
    check outsideRoot.code != 0
    check "is not under" in outsideRoot.output

  test "repro_sq makes any value one shell word":
    let base = createTempDir("sec866-sq-", "")
    defer: removeDir(base)
    for value in ["plain", "a'b", "''", "$(touch " & Marker & ")",
                  "`x` $HOME \\ \"q\"", ""]:
      checkpoint value
      # The value reaches the outer script as an argument, never as text;
      # the script writes a second script quoting it with repro_sq, and that
      # second script must write it back unchanged (to a file, so nothing
      # about how output is captured enters the comparison).
      let outFile = base / "out.txt"
      if fileExists(outFile): removeFile(outFile)
      let (o, c) = execCmdEx(quoteShellCommand(["sh", "-c",
        ShellQuoteFunction & "printf 'printf %%s %s > out.txt' " &
        "\"$(repro_sq \"$1\")\" > inner.sh && sh inner.sh", "sh", value]),
        workingDir = base)
      checkpoint o
      check c == 0
      check readFile(outFile) == value
    check not fileExists(Marker)
