## The ALPM hook, the Omarchy post-update hook and the verification they run
## (milestone AR6; spec ReproOS-Add-On-Mode §4.3.1, §4.3.2, §7.7, §7.8, §7.9;
## threat model T45-T50, G43, G45).
##
## - *The ALPM hook file* is a well-formed alpm-hooks(5) file: a
##   ``PostTransaction`` action over every package and operation, whose
##   ``Exec`` libalpm splits into exactly ``/bin/sh``, ``-c`` and the bounded
##   command (the split is libalpm's ``_alpm_wordsplit`` rule, reimplemented
##   below from pacman's ``lib/libalpm/util.c``). The command itself is run
##   with ``/bin/sh -c``, as libalpm runs it, against stand-ins for the
##   verification -- clean, missing, failing and hung -- and must exit 0
##   every time and end within the deadline plus the kill grace
##   (``alpm-hook-without-timeout`` / ``alpm-hook-without-exit0`` turn the
##   hang and failure cases red).
## - *The Omarchy hook script* runs under ``bash``, as ``omarchy-hook`` runs
##   it, with a stand-in ``sudo``: when ``sudo -n`` fails it prints and logs
##   ``verify-unprivileged`` and exits 0
##   (``omarchy-hook-no-unprivileged-record`` turns this red); when it
##   succeeds the root side's bounded command runs, its hung verification
##   ended at the deadline, and the script still exits 0.
## - *The no-follow writer with the owner checks* (``omarchy_hook.nim``):
##   it creates ``post-update.d`` owned by the account and writes the hook
##   beside nothing else; it refuses a link at the hook's path, a link in
##   place of a directory and a directory writable by others, writing
##   nothing outside the home; observation reports a changed, linked or
##   missing hook; removal leaves anything that is not the add-on's object
##   and removes the directory only while empty; a created directory's mode
##   or owner changing is observed (``omarchy-hook-writer-follows-links``
##   turns the writer's link cases red, ``omarchy-hook-remover-follows-links``
##   the removal ones, ``omarchy-hook-preflight-skips-walk`` the preflight's
##   read-only checks).
## - On an Omarchy base every object is a copy, never a link into the store
##   (spec §13 decision 189; ``omarchy-objects-link-form`` turns this red).
## - Generation 0 on an Arch-family base carries the ALPM hook and no apt
##   hook; the re-assert unit sees ``/home`` read-only only when generation 0
##   carries the Omarchy hook; the ledger round-trips the new class and its
##   expected fingerprint records are ``omarchy-hooks`` records.
## - ``.pacnew`` and ``.pacsave`` beside ledger paths are reported naming the
##   package (``alpm-hook-ignores-pacnew`` turns this red); a packaged hook
##   under the ALPM hook's name is refused by the preflight and reported by
##   the verification; the ``overrideBaseLayer`` re-check reports an
##   acknowledgement the installed Omarchy no longer needs, and a declared
##   path its scripts now name (``omarchy-override-not-rechecked`` turns
##   this red).
##
## *Mocking.* The verification, ``sudo`` and ``logger`` are replaced by
## small shell scripts: what is under test is each hook's wrapper -- its
## deadline, its exit status, its record -- which treats the binary it names
## as a black box; the real verification runs in the VM gates. The hook
## file's owner is the test's own uid (it cannot chown to root); every other
## check is the production code's. The pacman database and Omarchy's
## scripts are fixture files in pacman's format (alpm-db(7)).

import std/[os, osproc, posix, streams, strutils, tables, tempfiles, times, unittest]

import repro_core/process_streams

import repro_infra/profile
import repro_elevation/nofollow_write

import repro_addon/[addon_apply, apt_hook, base_identity, collision,
  fingerprint, generation0, ledger, mutations, omarchy, omarchy_hook,
  pending_plan, preflight]

proc tool(name: string): string =
  result = findExe(name, followSymlinks = false)
  doAssert result.len > 0, name & " is not on PATH"

proc wordsplit(s: string): seq[string] =
  ## libalpm's ``_alpm_wordsplit`` (pacman ``lib/libalpm/util.c``): words
  ## split on white space; a run quoted with ``'`` or ``"`` is part of one
  ## word, the quotes dropped; a backslash escapes only a quote character
  ## (inside a quoted run, only that run's quote).
  var i = 0
  while i < s.len and s[i] in Whitespace: inc i
  while i < s.len:
    var w = ""
    while i < s.len and s[i] notin Whitespace:
      if s[i] in {'\'', '"'}:
        let q = s[i]
        inc i
        while i < s.len and s[i] != q:
          if s[i] == '\\' and i + 1 < s.len and s[i + 1] == q: inc i
          w.add(s[i]); inc i
        doAssert i < s.len, "unbalanced quote"
        inc i
      else:
        if s[i] == '\\' and i + 1 < s.len and s[i + 1] in {'\'', '"'}: inc i
        w.add(s[i]); inc i
    result.add(w)
    while i < s.len and s[i] in Whitespace: inc i

proc execOf(hookFile: string): string =
  for l in hookFile.splitLines():
    if l.startsWith("Exec = "): return l["Exec = ".len .. ^1]

let dir = createTempDir("repro-ar6-hooks-", "")

proc script(name, body: string): string =
  result = dir / name
  writeFile(result, "#!/bin/sh\n" & body & "\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc readPid(path: string): int =
  ## The pid a stand-in recorded in ``path`` (0 when absent or malformed).
  ## Only pids this test's own stand-ins wrote are ever signalled.
  try:
    result = parseInt(readFile(path).strip())
  except CatchableError:
    result = 0
  if result <= 1: result = 0

proc pidAlive(pid: int): bool =
  ## True while ``pid`` is a live process; a zombie counts as gone.
  if pid <= 1 or posix.kill(Pid(pid), 0) != 0: return false
  try:
    let st = readFile("/proc/" & $pid & "/stat")
    let rp = st.rfind(')')
    if rp >= 0 and rp + 2 < st.len and st[rp + 2] == 'Z': return false
  except CatchableError:
    discard
  true

proc killRecorded(pidFiles: openArray[string]) =
  ## SIGKILL exactly the processes this test's stand-ins recorded; never a
  ## pattern match over other people's processes.
  for f in pidFiles:
    let pid = readPid(f)
    if pid > 1 and pidAlive(pid):
      discard posix.kill(Pid(pid), SIGKILL)

proc hangScript(name: string): tuple[path, pidFile, childFile: string] =
  ## A verification that ignores SIGTERM and leaves a grandchild, recording
  ## its own pid and the grandchild's so the test can check and stop
  ## exactly those.
  result.pidFile = dir / (name & ".pid")
  result.childFile = dir / (name & ".child")
  removeFile(result.pidFile)
  removeFile(result.childFile)
  result.path = script(name, "trap '' TERM\necho $$ > " & result.pidFile &
    "\nsleep 3600 &\necho $! > " & result.childFile &
    "\nwhile :; do sleep 1; done")

proc runBounded(argv: seq[string]; boundSec: int;
                pidFiles: seq[string] = @[]):
    tuple[code: int; secs: float; timedOut: bool; output: string] =
  let t0 = epochTime()
  let p = startProcess(argv[0], args = argv[1 .. ^1],
                       options = {poStdErrToStdOut})
  defer: p.close()
  while p.peekExitCode() == -1:
    if epochTime() - t0 > boundSec.float:
      killRecorded(pidFiles)
      p.kill()
      discard p.waitForExit()
      return (-1, epochTime() - t0, true, "")
    sleep(50)
  (p.peekExitCode(), epochTime() - t0, false, drainStream(p.outputStream))

suite "the ALPM hook":
  let exe = "/repro/store/0123-repro/bin/repro"
  let hook = alpmHook(exe)

  test "a PostTransaction action over every package and operation":
    check "When = PostTransaction\n" in hook
    for op in ["Install", "Upgrade", "Remove"]:
      check ("Operation = " & op & "\n") in hook
    check "Type = Package\nTarget = *\n" in hook
    check "AbortOnFail" notin hook          # a post hook cannot, never asks
    check AlpmHookPath == "/etc/pacman.d/hooks/90-repro-addon.hook"

  test "libalpm splits Exec into /bin/sh, -c and the whole bounded command":
    let w = wordsplit(execOf(hook))
    check w.len == 3
    check w[0] == "/bin/sh" and w[1] == "-c"
    check w[2] == alpmHookCommand(exe)
    check "verify --after-pacman" in w[2]
    check "repro-addon-alpm-hook" in w[2]
    check AlpmHookLogPath in w[2]

  proc runAlpm(verifier, log: string; timeoutSec, boundSec: int;
               pidFiles: seq[string] = @[]):
      tuple[code: int; secs: float; timedOut: bool; output: string] =
    let cmd = boundedHookCommand(verifier, AlpmBoundedHook, timeoutSec, log,
      tool("setsid"), "/nonexistent/logger", dir)
    runBounded(@[tool("sh"), "-c", cmd], boundSec, pidFiles)

  test "clean, missing and failing verifications: exit 0, the non-clean recorded":
    let log = dir / "alpm-hook.log"
    removeFile(log)
    check runAlpm(script("ok", "exit 0"), log, 2, 20).code == 0
    check not fileExists(log)
    check runAlpm(dir / "absent", log, 2, 20).code == 0
    check "verify-missing" in readFile(log)
    check runAlpm(script("fail", "exit 4"), log, 2, 20).code == 0
    check "verify-failed exit=4" in readFile(log)

  test "a hung verification: ended at the deadline plus the grace, exit 0":
    let log = dir / "alpm-hook-hang.log"
    removeFile(log)
    let h = hangScript("hang")
    let r = runAlpm(h.path, log, 2, 20, @[h.pidFile, h.childFile])
    check not r.timedOut
    check r.code == 0
    check r.secs < 2.0 + AptHookKillGraceSeconds.float + 3.0
    check fileExists(log) and "verify-timeout" in readFile(log)
    sleep(500)
    let child = readPid(h.childFile)
    check child > 1
    check not pidAlive(child)
    # This run's grandchild, if a mutated hook left it (never anyone else's).
    killRecorded([h.childFile])

suite "the Omarchy post-update hook script":
  let exe = "/repro/store/0123-repro/bin/repro"

  test "it is bash, runs the root side through sudo -n and always exits 0":
    let s = omarchyHookScript(exe)
    check s.startsWith("#!/bin/bash\n")
    check "/usr/bin/sudo -n /usr/bin/true" in s
    check "/usr/bin/sudo -n /bin/sh -s <<'REPRO_ADDON_ROOT_EOF'" in s
    check "verify --after-base-update" in s
    check s.strip().endsWith("exit 0")
    check omarchyHookPath("/home/omarchy/") ==
      "/home/omarchy/.config/omarchy/hooks/post-update.d/90-repro-addon"

  proc run(sudoBody, verifier: string; boundSec = 20;
          pidFiles: seq[string] = @[]):
      tuple[code: int; secs: float; timedOut: bool; output: string; logged: string] =
    let logged = dir / "logger-out"
    removeFile(logged)
    let logger = script("logger", "echo \"$@\" >> " & logged)
    let sudo = script("sudo", sudoBody)
    let log = dir / "omarchy-hook.log"
    removeFile(log)
    let s = omarchyHookScript(verifier, timeoutSeconds = 2, logPath = log,
      setsidTool = tool("setsid"), loggerTool = logger, sudoTool = sudo,
      trueTool = tool("true"))
    writeFile(dir / "90-repro-addon", s)
    let r = runBounded(@[tool("bash"), dir / "90-repro-addon"], boundSec,
                       pidFiles)
    sleep(300)              # the backgrounded logger
    (r.code, r.secs, r.timedOut, r.output,
     (if fileExists(logged): readFile(logged) else: ""))

  test "sudo -n fails: verify-unprivileged printed and logged, exit 0":
    let r = run("exit 1", script("v-ok", "exit 0"))
    check r.code == 0
    check "verify-unprivileged" in r.output
    check "-t repro-addon-omarchy-hook" in r.logged
    check "verify-unprivileged" in r.logged

  test "sudo -n works: the root side runs the verification, exit 0":
    let mark = dir / "verified"
    removeFile(mark)
    # The stand-in sudo drops `-n` and runs the rest as this user.
    let r = run("[ \"$1\" = -n ] && shift\nexec \"$@\"",
                script("v-mark", "touch " & mark & "\nexit 0"))
    check r.code == 0
    check fileExists(mark)
    check "verify-unprivileged" notin r.output

  test "a hung root-side verification is bounded; the script still exits 0":
    let h = hangScript("v-hang")
    let r = run("[ \"$1\" = -n ] && shift\nexec \"$@\"", h.path, 20,
                @[h.pidFile, h.childFile])
    check not r.timedOut
    check r.code == 0
    check r.secs < 2.0 + AptHookKillGraceSeconds.float + 3.0
    check "verify-timeout" in readFile(dir / "omarchy-hook.log")
    sleep(500)
    let child = readPid(h.childFile)
    check child > 1
    check not pidAlive(child)
    killRecorded([h.childFile])

suite "the no-follow writer with the owner checks":
  let uid = int(getuid())
  let gid = int(getgid())
  # Observation and removal read the account's uid from the password
  # database again (``targetFor``): the account is this test's own.
  let me = $getpwuid(getuid()).pw_name

  proc home(name: string): OmarchyHookTarget =
    let h = dir / name
    createDir(h / ".config/omarchy/hooks")
    for p in [h, h / ".config", h / ".config/omarchy",
              h / ".config/omarchy/hooks"]:
      setFilePermissions(p, {fpUserRead, fpUserWrite, fpUserExec,
                             fpGroupRead, fpGroupExec, fpOthersRead,
                             fpOthersExec})
    OmarchyHookTarget(account: me, uid: uid, gid: gid, home: h,
      dir: h / OmarchyHookDirRel, path: omarchyHookPath(h),
      fileUid: uid, fileGid: gid)

  proc lmode(p: string): int =
    var st: Stat
    doAssert lstat(p.cstring, st) == 0
    int(st.st_mode) and 0o7777

  test "creates post-update.d owned by the account, writes the hook 0644":
    let t = home("h1")
    let objs = writeOmarchyHook(t, "hook\n")
    check objs.len == 2
    check objs[0].kindHint == KindDir and objs[0].path == t.dir and
      objs[0].owner == $uid & ":" & $gid and objs[0].mode == "0755"
    check objs[1].kindHint == KindFile and objs[1].path == t.path and
      objs[1].sha256 == sha256Hex("hook\n") and objs[1].mode == "0644"
    check readFile(t.path) == "hook\n"
    check lmode(t.path) == 0o644 and lmode(t.dir) == 0o755
    check observeOmarchyHook(objs[0]) == ""
    check observeOmarchyHook(objs[1]) == ""
    # Nothing but the hook is left in the directory: the bytes went to an
    # unnamed inode (O_TMPFILE), so no temporary name ever existed there.
    var names: seq[string]
    for k, p in walkDir(t.dir): names.add(extractFilename(p))
    check names == @["90-repro-addon"]
    # A second write refuses: the path is taken.
    expect OmarchyHookError:
      discard writeOmarchyHook(t, "again\n")
    check readFile(t.path) == "hook\n"

  test "an existing post-update.d is used, not recorded as created":
    let t = home("h2")
    createDir(t.dir)
    setFilePermissions(t.dir, {fpUserRead, fpUserWrite, fpUserExec,
                               fpGroupRead, fpGroupExec, fpOthersRead,
                               fpOthersExec})
    let objs = writeOmarchyHook(t, "x\n")
    check objs.len == 1 and objs[0].kindHint == KindFile

  test "a link at the hook's path is refused; its target is not written":
    let t = home("h3")
    createDir(t.dir)
    setFilePermissions(t.dir, {fpUserRead, fpUserWrite, fpUserExec,
                               fpGroupRead, fpGroupExec})
    let outside = dir / "outside-file"
    writeFile(outside, "outside\n")
    createSymlink(outside, t.path)
    expect OmarchyHookError:
      discard writeOmarchyHook(t, "hook\n")
    check readFile(outside) == "outside\n"
    check symlinkExists(t.path)

  test "a directory replaced with a link is refused; nothing is written through it":
    let t = home("h4")
    let elsewhere = dir / "elsewhere-dir"
    createDir(elsewhere)
    createSymlink(elsewhere, t.dir)
    expect OmarchyHookError:
      discard writeOmarchyHook(t, "hook\n")
    check not fileExists(elsewhere / "90-repro-addon")
    # The hooks directory itself replaced with a link: refused as well.
    let t2 = home("h4b")
    let hooks = t2.home / ".config/omarchy/hooks"
    removeDir(hooks)
    createSymlink(elsewhere, hooks)
    expect OmarchyHookError:
      discard writeOmarchyHook(t2, "hook\n")
    check not dirExists(elsewhere / "post-update.d")

  test "a directory below the home writable by others is refused":
    let t = home("h5")
    let hooks = t.home / ".config/omarchy/hooks"
    setFilePermissions(hooks, {fpUserRead, fpUserWrite, fpUserExec,
                               fpGroupRead, fpGroupExec, fpOthersRead,
                               fpOthersWrite, fpOthersExec})
    expect OmarchyHookError:
      discard writeOmarchyHook(t, "hook\n")
    check not dirExists(t.dir)

  # The preflight's read-only walk, in cases of its own: the writer's
  # mutation must not redden them, nor the preflight's mutation the
  # writer's.
  test "the preflight passes a clean home and refuses a taken hook path":
    let t = home("p1")
    check omarchyHookPathProblem(t) == ""
    discard writeOmarchyHook(t, "hook\n")
    check "already exists" in omarchyHookPathProblem(t)

  test "the preflight refuses a link at the hook's path or on the way":
    let t = home("p2")
    createDir(t.dir)
    setFilePermissions(t.dir, {fpUserRead, fpUserWrite, fpUserExec,
                               fpGroupRead, fpGroupExec})
    createSymlink(dir / "outside-p2", t.path)
    check "symbolic link" in omarchyHookPathProblem(t)
    let t2 = home("p2b")
    createDir(dir / "elsewhere-p2b")
    createSymlink(dir / "elsewhere-p2b", t2.dir)
    check "symbolic link" in omarchyHookPathProblem(t2)

  test "the preflight refuses a directory below the home writable by others":
    let t = home("p3")
    setFilePermissions(t.home / ".config/omarchy/hooks",
      {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpGroupExec,
       fpOthersRead, fpOthersWrite, fpOthersExec})
    check "writable by no one else" in omarchyHookPathProblem(t)

  test "the preflight decides O_TMPFILE support read-only, from the filesystem type":
    check tmpFileCapable(0xEF53'u32) and tmpFileCapable(0x9123683E'u32)
    check not tmpFileCapable(0x6969'u32)       # NFS
    check not tmpFileCapable(0xF15F'u32)       # ecryptfs
    # The preflight leaves the directory as it was. This cannot tell the
    # fstatfs check from the O_TMPFILE probe it replaced (an unlinked
    # inode never shows in a listing either); what does is the VM gate
    # e2e_arch_addon_preflight_is_zero_write, whose disk is write-protected.
    let t = home("p4")
    check omarchyHookPathProblem(t) == ""
    var names: seq[string]
    for k, p in walkDir(t.home / ".config/omarchy/hooks"): names.add(p)
    check names.len == 0

  test "a created post-update.d is 0755 whatever the umask":
    let t = home("h5u")
    let old = posix.umask(Mode(0o077))
    defer: discard posix.umask(old)
    let objs = writeOmarchyHook(t, "hook\n")
    check lmode(t.dir) == 0o755 and objs[0].mode == "0755"
    check observeOmarchyHook(objs[0]) == ""

  test "observation: a created directory's mode or owner changed":
    let t = home("h6d")
    let objs = writeOmarchyHook(t, "hook\n")
    check objs[0].kindHint == KindDir and observeOmarchyHook(objs[0]) == ""
    setFilePermissions(t.dir, {fpUserRead, fpUserWrite, fpUserExec,
                               fpGroupRead, fpGroupExec})
    check observeOmarchyHook(objs[0]).startsWith("owner or mode changed")

  test "observation: changed, replaced by a link, missing":
    let t = home("h6")
    let objs = writeOmarchyHook(t, "hook\n")
    let f = objs[1]
    writeFile(t.path, "edited\n")
    check observeOmarchyHook(f).startsWith("content changed")
    removeFile(t.path)
    check observeOmarchyHook(f) == "missing"
    createSymlink("/etc/passwd", t.path)
    check observeOmarchyHook(f).startsWith("replaced by a symbolic link")

  test "removal: the add-on's hook and an empty created directory go":
    let t = home("h7")
    let objs = writeOmarchyHook(t, "hook\n")
    check removeOmarchyHook(objs[1]) == (true, "")
    check not fileExists(t.path)
    check removeOmarchyHook(objs[0]) == (true, "")
    check not dirExists(t.dir)
    # Already gone: still removed, nothing to report.
    check removeOmarchyHook(objs[1]).removed

  test "removal leaves a planted link, a changed hook and a non-empty directory":
    let t = home("h8")
    let objs = writeOmarchyHook(t, "hook\n")
    removeFile(t.path)
    let outside = dir / "outside-2"
    writeFile(outside, "keep\n")
    createSymlink(outside, t.path)
    let r = removeOmarchyHook(objs[1])
    check not r.removed and "symbolic link" in r.left
    check symlinkExists(t.path) and readFile(outside) == "keep\n"
    removeFile(t.path)
    writeFile(t.path, "the account's own\n")
    check not removeOmarchyHook(objs[1]).removed
    check readFile(t.path) == "the account's own\n"
    let d = removeOmarchyHook(objs[0])
    check not d.removed and "is not empty" in d.left
    check dirExists(t.dir)

  test "removal through a directory replaced with a link removes nothing there":
    let t = home("h9")
    let objs = writeOmarchyHook(t, "hook\n")
    let moved = dir / "moved-dir"
    moveDir(t.dir, moved)
    createSymlink(moved, t.dir)
    let r = removeOmarchyHook(objs[1])
    check not r.removed and "symbolic link" in r.left
    check fileExists(moved / "90-repro-addon")

suite "generation 0, the ledger and the fingerprint":
  let exe = "/repro/store/0123-repro/bin/repro"

  test "an Arch-family generation 0 carries the ALPM hook and no apt hook":
    let objs = generation0Objects(Gen0Inputs(reproExe: exe,
      packageManagerHook: pmhAlpm))
    var paths: seq[string]
    for o in objs: paths.add(o.path)
    check AlpmHookPath in paths
    check AptHookPath notin paths
    let deb = generation0Objects(Gen0Inputs(reproExe: exe))
    var debPaths: seq[string]
    for o in deb: debPaths.add(o.path)
    check AptHookPath in debPaths and AlpmHookPath notin debPaths

  test "the re-assert unit sees /home read-only only with the Omarchy hook":
    proc reassertOf(inp: Gen0Inputs): string =
      for o in generation0Objects(inp):
        if o.unit == ReassertUnit: return o.content
    let plain = reassertOf(Gen0Inputs(reproExe: exe, packageManagerHook: pmhAlpm))
    check "ProtectHome=yes\n" in plain and "ProtectHome=read-only" notin plain
    let om = reassertOf(Gen0Inputs(reproExe: exe, packageManagerHook: pmhAlpm,
                                   omarchyHome: "/home/omarchy"))
    check "ProtectHome=read-only\n" in om and "ProtectHome=yes" notin om
    # Only the re-assert unit: the secrets unit keeps ProtectHome=yes.
    for o in generation0Objects(Gen0Inputs(reproExe: exe,
        packageManagerHook: pmhAlpm, omarchyHome: "/home/omarchy")):
      if o.unit == SecretsUnit:
        check "ProtectHome=yes\n" in o.content

  test "the ledger round-trips the hook's entries; expected omarchy-hooks records":
    let l = Ledger(generation: "g1", entries: @[
      LedgerEntry(class: lcOmarchyHook, path: "/home/o/.config/omarchy/hooks/post-update.d",
                  unit: "o", kindHint: KindDir, mode: "0755", owner: "1000:1000"),
      LedgerEntry(class: lcOmarchyHook, path: "/home/o/.config/omarchy/hooks/post-update.d/90-repro-addon",
                  unit: "o", kindHint: KindFile, sha256: sha256Hex("x"),
                  mode: "0644", owner: "0:0")])
    let back = parseLedger(render(l))
    check back.entries.len == 2
    check back.entries[1].class == lcOmarchyHook
    check back.entries[1].unit == "o" and back.entries[1].kindHint == KindFile
    var recs: seq[(FingerprintComponent, string, string)]
    for r in expectedRecords(l): recs.add((r.component, r.key, r.value))
    check (fcOmarchyHooks, l.entries[0].path, "d 0755 1000:1000") in recs
    check (fcOmarchyHooks, l.entries[1].path,
           "f 0644 0:0 sha256:" & sha256Hex("x")) in recs

  test "an account entry still accounts for the account database files":
    # Regression (AR6 measurement at 7b1aa9d76e): inserting the hook's
    # branch into ``expectedRecords`` once moved these records under it,
    # and every generation that created an account failed its delta.
    var recs: seq[(FingerprintComponent, string, bool)]
    for r in expectedRecords(Ledger(entries: @[LedgerEntry(class: lcAccount,
        path: "user:svc", value: "x")])):
      recs.add((r.component, r.key, r.anyChange))
    check (fcEtc, "/etc/passwd", true) in recs
    check (fcEtc, "/etc/shadow", true) in recs
    var hookRecs: seq[FingerprintComponent]
    for r in expectedRecords(Ledger(entries: @[LedgerEntry(class: lcOmarchyHook,
        path: "/home/o/.config/omarchy/hooks/post-update.d/90-repro-addon",
        unit: "o", kindHint: KindFile, sha256: "x", mode: "0644", owner: "0:0")])):
      hookRecs.add(r.component)
    check hookRecs == @[fcOmarchyHooks]

suite "objects on an Omarchy base are copies":
  # Spec §4.3.2, §13 decision 189: Omarchy's migrations write /etc through
  # links (sudo tee / cp / sed -i); a link into the read-only store would
  # make the migration fail (`omarchy-objects-link-form` turns this red).
  test "an unresolved side file holds an update and refuses any other write":
    # Spec §7.8, threat model T47 (``pacnew-not-held`` turns this red).
    for v in [cvCreate, cvNoOp, cvAdopt, cvUpdate, cvDivert, cvDropIn,
              cvReplace, cvReconcile, cvTakeOver]:
      check sideFileAction(v, false) == sfaNone
    check sideFileAction(cvUpdate, true) == sfaHold
    for v in [cvCreate, cvNoOp, cvAdopt]:
      check sideFileAction(v, true) == sfaNone
    for v in [cvReconcile, cvReplace, cvDivert, cvDropIn, cvTakeOver]:
      check sideFileAction(v, true) == sfaRefuse

  test "a link is converted only while it is exactly the add-on's link":
    # Spec §13 decision 189: re-checked right before the conversion.
    let d = createTempDir("repro-ar6-conv-", "")
    let p = d / "x.conf"
    createSymlink("/etc/repro/static/x.conf", p)
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n") == lcsLink
    check linkConversionState(p, "/etc/repro/static/other.conf", "x\n") == lcsChanged
    removeFile(p)
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n") == lcsChanged
    writeFile(p, "x\n")       # a replay after a reset: already the copy
    setFilePermissions(p, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n") == lcsDone
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n",
      owner = int(getuid()), group = int(getgid())) == lcsDone
    # The same bytes in a file of another mode or owner are not the add-on's
    # copy (``conversion-done-ignores-attributes`` turns these red).
    setFilePermissions(p, {fpUserRead, fpUserWrite, fpGroupRead, fpGroupWrite,
                           fpOthersRead, fpOthersWrite})
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n") == lcsChanged
    setFilePermissions(p, {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n",
      owner = int(getuid()) + 1, group = int(getgid())) == lcsChanged
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n",
      owner = int(getuid()), group = int(getgid()) + 1) == lcsChanged
    writeFile(p, "edited\n")  # a hand edit or a migration since the plan
    check linkConversionState(p, "/etc/repro/static/x.conf", "x\n") == lcsChanged

  test "the conversion replaces exactly the add-on's link, atomically, or nothing":
    # replaceLinkWithFileNoFollow: an exchange checked after the fact, so a
    # file renamed into place a moment before is put back, untouched.
    let d = createTempDir("repro-ar6-xchg-", "")
    let p = d / "x.conf"
    createSymlink("/etc/repro/static/x.conf", p)
    replaceLinkWithFileNoFollow(p, "copy\n", 0o644,
                                linkTarget = "/etc/repro/static/x.conf")
    check not symlinkExists(p) and readFile(p) == "copy\n"
    var names: seq[string]
    for k, f in walkDir(d): names.add(extractFilename(f))
    check names == @["x.conf"]            # no temporary left
    # A regular file (a migration's `sed -i`): refused, untouched.
    writeFile(p, "operator\n")
    expect LinkNoLongerThere:
      replaceLinkWithFileNoFollow(p, "copy\n", 0o644,
                                  linkTarget = "/etc/repro/static/x.conf")
    check readFile(p) == "operator\n"
    # A link to something else: refused, the link left as it was.
    removeFile(p)
    createSymlink("/elsewhere", p)
    expect LinkNoLongerThere:
      replaceLinkWithFileNoFollow(p, "copy\n", 0o644,
                                  linkTarget = "/etc/repro/static/x.conf")
    check symlinkExists(p) and expandSymlink(p) == "/elsewhere"
    names = @[]
    for k, f in walkDir(d): names.add(extractFilename(f))
    check names == @["x.conf"]

  test "a refused conversion records the leaf it left as found, for the revert":
    # recordRefusedAtWrite: the regular file's digest at the refusal,
    # durable in the write-ahead record; a link or a missing path is not
    # recorded; a new switch's plan and the clear both drop the list.
    let st = createTempDir("repro-ar6-refused-", "")
    let d = createTempDir("repro-ar6-leaf-", "")
    writeFile(d / "b.conf", "edited\n")
    createSymlink("/elsewhere", d / "l.conf")
    recordRefusedAtWrite(st, d / "b.conf")
    recordRefusedAtWrite(st, d / "l.conf")
    recordRefusedAtWrite(st, d / "missing.conf")
    check readRefusedAtWrite(st) == @[(path: d / "b.conf",
                                       sha256: sha256Hex("edited\n"))]
    writePendingPlan(st, PendingPlan())
    check readRefusedAtWrite(st).len == 0
    recordRefusedAtWrite(st, d / "b.conf")
    check readRefusedAtWrite(st).len == 1
    clearPendingPlan(st)
    check readRefusedAtWrite(st).len == 0

  test "the exchange hands what it took out to the caller before putting it back":
    # A leaf that is a link, but to elsewhere, passes the check before the
    # exchange; the exchange takes it out, the caller sees it at the
    # staged name, and it goes back.
    let d = createTempDir("repro-ar6-putback-", "")
    let p = d / "x.conf"
    createSymlink("/elsewhere", p)
    var seen = ""
    var stagedCopy = ""
    expect LinkNoLongerThere:
      replaceLinkWithFileNoFollow(p, "copy\n", 0o644,
        linkTarget = "/etc/repro/static/x.conf",
        beforePutBack = proc(taken: string) =
          seen = expandSymlink(taken)
          stagedCopy = readFile(p))
    check seen == "/elsewhere" and stagedCopy == "copy\n"
    check symlinkExists(p) and expandSymlink(p) == "/elsewhere"
    var names: seq[string]
    for k, f in walkDir(d): names.add(extractFilename(f))
    check names == @["x.conf"]

  test "a leftover at the exchange's staged name is never removed by the next conversion":
    let d = createTempDir("repro-ar6-leftover-", "")
    let p = d / "x.conf"
    createSymlink("/etc/repro/static/x.conf", p)
    writeFile(exchangeTempPath(p), "taken out by an earlier exchange\n")
    expect OSError:
      replaceLinkWithFileNoFollow(p, "copy\n", 0o644,
                                  linkTarget = "/etc/repro/static/x.conf")
    check readFile(exchangeTempPath(p)) == "taken out by an earlier exchange\n"
    check symlinkExists(p)

  test "a recovery resolves a conversion a reset interrupted, at every point":
    let link = "/etc/repro/static/x.conf"
    let copy = "copy\n"
    proc setup(): tuple[st, p, x: string] =
      let st = createTempDir("repro-ar6-rcv-st-", "")
      let d = createTempDir("repro-ar6-rcv-", "")
      let p = d / "x.conf"
      let x = d / ".x.conf.repro-xchg-4242"     # another process's PID
      recordConversionIntent(st, p, x, link, sha256Hex(copy))
      (st, p, x)
    # (1) Reset before the copy was staged: nothing to do.
    block:
      let (st, p, x) = setup()
      createSymlink(link, p)
      check recoverInterruptedConversions(st).len == 0
      check symlinkExists(p) and not fileExists(x)
    # (2) Staged, not yet exchanged: the copy goes, the link stays.
    block:
      let (st, p, x) = setup()
      createSymlink(link, p)
      writeFile(x, copy)
      check recoverInterruptedConversions(st).len == 1
      check symlinkExists(p) and not fileExists(x)
      check readRefusedAtWrite(st).len == 0
    # (3) Exchanged, the add-on's link taken out (checked or not): it goes.
    block:
      let (st, p, x) = setup()
      writeFile(p, copy)
      createSymlink(link, x)
      check recoverInterruptedConversions(st).len == 1
      check readFile(p) == copy and not symlinkExists(x)
      check readRefusedAtWrite(st).len == 0
    # (4) Exchanged, a migration's file taken out: it goes back, refused
    # with its own digest, and the copy that comes out goes.
    block:
      let (st, p, x) = setup()
      writeFile(p, copy)
      writeFile(x, "edited\n")
      check recoverInterruptedConversions(st).len == 1
      check readFile(p) == "edited\n" and not symlinkExists(p)
      check not fileExists(x)
      check readRefusedAtWrite(st) == @[(path: p, sha256: sha256Hex("edited\n"))]
    # (5) Exchanged, a link to elsewhere taken out: it goes back; nothing
    # is recorded (a revert keeps only a regular file as found).
    block:
      let (st, p, x) = setup()
      writeFile(p, copy)
      createSymlink("/elsewhere", x)
      check recoverInterruptedConversions(st).len == 1
      check symlinkExists(p) and expandSymlink(p) == "/elsewhere"
      check not symlinkExists(x) and not fileExists(x)
      check readRefusedAtWrite(st).len == 0
    # (6) Put back already (the copy is at the staged name again): it goes.
    block:
      let (st, p, x) = setup()
      writeFile(p, "edited\n")
      writeFile(x, copy)
      check recoverInterruptedConversions(st).len == 1
      check readFile(p) == "edited\n" and not fileExists(x)
    # (7) Reset while the copy was being written (empty or truncated),
    # the link untouched: the partial file is the conversion's own; it
    # goes, the link stays, and nothing is recorded as refused.
    for partial in ["", "co"]:
      let (st, p, x) = setup()
      createSymlink(link, p)
      writeFile(x, partial)
      check recoverInterruptedConversions(st).len == 1
      check symlinkExists(p) and expandSymlink(p) == link
      check not fileExists(x)
      check readRefusedAtWrite(st).len == 0
    # (8) The leaf changed since (neither link nor copy) and the staged
    # name holds neither either: not the add-on's to decide -- left
    # untouched, the leaf too, nothing recorded.
    block:
      let (st, p, x) = setup()
      writeFile(p, "edited later\n")
      writeFile(x, "something else\n")
      check recoverInterruptedConversions(st).len == 1
      check readFile(p) == "edited later\n"
      check readFile(x) == "something else\n"
      check readRefusedAtWrite(st).len == 0
    # (9) The leaf removed since: the staged copy goes; a staged object
    # that is not the add-on's stays; nothing raises.
    block:
      let (st, p, x) = setup()
      writeFile(x, copy)
      check recoverInterruptedConversions(st).len == 1
      check not fileExists(x) and not fileExists(p)
    block:
      let (st, p, x) = setup()
      writeFile(x, "edited\n")
      check recoverInterruptedConversions(st).len == 1
      check readFile(x) == "edited\n" and not fileExists(p)

  test "every link-form kind is a copy on Omarchy, a link on Arch":
    # ``arch-objects-copy-form`` turns this red (and the next test's last
    # check): plain Arch keeps the link form.
    for k in LinkFormKinds:
      check linkFormOnBase(k, "arch")
      check not linkFormOnBase(k, "omarchy")
      check not linkFormOnBase(k, "Omarchy")
    check not linkFormOnBase(srkSystemdSystemUnit, "arch")

  test "every link-form kind is a copy on Debian, Ubuntu and Raspberry Pi OS":
    # §13 decision 206 (``debian-objects-link-form`` turns this red).
    for k in LinkFormKinds:
      for id in ["debian", "ubuntu", "raspbian", "Debian"]:
        check not linkFormOnBase(k, id)
    check isCopyFormBase("debian") and isCopyFormBase("omarchy")
    check not isCopyFormBase("arch")

suite "pacman's side files and the hook's name":
  test ".pacnew and .pacsave beside ledger paths are reported, naming the package":
    let d = createTempDir("repro-ar6-pacnew-", "")
    let a = d / "a.conf"
    let b = d / "b.conf"
    writeFile(a, "copy\n")
    writeFile(a & ".pacnew", "vendor\n")
    writeFile(b & ".pacsave", "kept\n")
    let drv = newPacmanDriver(createTempDir("repro-ar6-pacroot-", ""),
      proc(u: string): UnitProvision = UnitProvision(loadState: "not-found"))
    let l = Ledger(entries: @[
      LedgerEntry(class: lcEtcFile, path: a, resource: "fs.systemFile.a",
                  observation: "backup:repro-fx-a", collision: "takeOver"),
      LedgerEntry(class: lcEtcFile, path: b, resource: "fs.systemFile.b",
                  observation: "backup:repro-fx-b"),
      LedgerEntry(class: lcDir, path: d, resource: "fs.systemFile.a")])
    let f = pacnewFindings(l, drv)
    check f.len == 2
    check f.len == 2 and "repro-fx-a" in f[0] and (a & ".pacnew") in f[0] and
      "taken-over file" in f[0]
    check f.len == 2 and "repro-fx-b" in f[1] and (b & ".pacsave") in f[1]

  test "a packaged hook under the ALPM hook's name is refused and reported":
    let root = createTempDir("repro-ar6-alpmroot-", "")
    proc put(rel, content: string) =
      createDir(parentDir(root / rel))
      writeFile(root / rel, content)
    put("var/lib/pacman/local/ALPM_DB_VERSION", "9\n")
    put("var/lib/pacman/local/other-1-1/desc", "%NAME%\nother\n\n%VERSION%\n1-1\n\n")
    put("var/lib/pacman/local/other-1-1/files", "%FILES%\nusr/\nusr/bin/x\n\n")
    check alpmHookNameProblem(root) == ""
    check alpmHookShadowFindings(root).len == 0
    put("var/lib/pacman/local/shadow-1-1/desc", "%NAME%\nshadow\n\n%VERSION%\n1-1\n\n")
    put("var/lib/pacman/local/shadow-1-1/files",
        "%FILES%\nusr/\nusr/share/\nusr/share/libalpm/\nusr/share/libalpm/hooks/\n" &
        "usr/share/libalpm/hooks/90-repro-addon.hook\n\n")
    put("usr/share/libalpm/hooks/90-repro-addon.hook", "[Trigger]\n")
    check "shadow" in alpmHookNameProblem(root)
    let f = alpmHookShadowFindings(root)
    check f.len == 1 and "shadow" in f[0] and "silently disables" in f[0]

suite "the overrideBaseLayer re-check after an Omarchy update":
  let root = createTempDir("repro-ar6-omroot-", "")
  let state = createTempDir("repro-ar6-state-", "")
  proc put(rel, content: string) =
    createDir(parentDir(root / rel))
    writeFile(root / rel, content)
  proc omarchyVersion(version, script: string) =
    removeDir(root / "var/lib/pacman/local")
    put("var/lib/pacman/local/ALPM_DB_VERSION", "9\n")
    let d = "var/lib/pacman/local/omarchy-" & version
    put(d & "/desc", "%NAME%\nomarchy\n\n%VERSION%\n" & version & "\n\n")
    put(d & "/files", "%FILES%\nusr/\nusr/share/\nusr/share/omarchy/\n" &
      "usr/share/omarchy/install/\nusr/share/omarchy/install/a.sh\n" &
      "usr/share/omarchy/migrations/\nusr/share/omarchy/migrations/1.sh\n\n")
    put("usr/share/omarchy/install/a.sh", "sudo tee /etc/omarchy-fixture/kept.conf\n")
    put("usr/share/omarchy/migrations/1.sh", script)
  createDir(state / "addon")
  writeFile(state / "addon/user.profile",
    "addOn {\n  managedEtcPrefixes = [\"/etc/repro-x/\"]\n" &
    "  omarchyAccount = \"omarchy\"\n}\n\n" &
    "fs.systemFile {\n  path = \"/etc/repro-x/acked.conf\"\n" &
    "  content = \"a\"\n  collision = \"overrideBaseLayer\"\n}\n\n" &
    "fs.systemFile {\n  path = \"/etc/repro-x/plain.conf\"\n  content = \"b\"\n}\n")

  test "the first version names the acknowledged path: nothing to report":
    omarchyVersion("4.5.0-3", "sudo cp x /etc/repro-x/acked.conf\n")
    check overrideRecheckFindings(state, root).len == 0

  test "the second version no longer names it, and names a declared path":
    omarchyVersion("4.5.0-4", "sudo cp x /etc/repro-x/plain.conf\n")
    let f = overrideRecheckFindings(state, root)
    # The acknowledgement, and the declaration the new script names (the
    # file, and the managed prefix that covers it).
    check f.len >= 2
    var acked, named = false
    for x in f:
      if "acknowledges nothing now" in x and "acked.conf" in x and
          "4.5.0-4" in x: acked = true
      if "now names a path" in x and "plain.conf" in x and
          "migrations/1.sh" in x: named = true
    check acked
    check named
