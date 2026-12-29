## test_shell_rc_writes_through_completion_hooks: where `repro hooks ensure
## --shell-autocomplete` writes, driven only through the entry points
## `completion_hooks` and `shell_rc_files` have always had
## (`ensureCompletionHooks`, `rcFileWritePath`), so that the module compiles
## on code without the descriptor-based writer and shows what that code did.
##
## * **A relative link is read from the real directory it is in.**
##   `alias -> real/h`, `real/h/.bashrc -> ../dot/bashrc`: through `alias`
##   the kernel reads `real/dot/bashrc`, so the write goes there, not to a
##   `dot/bashrc` beside `alias` (a lexical `..`). Fails at run time on code
##   that folds the `..` lexically.
## * **The owner rule names the way out.** A per-user registration whose
##   home does not exist yet under `/tmp` (owned by root, writable by
##   everyone) would create its directories in a directory another account
##   owns: it is refused before anything is created, and the error names the
##   directory, its owner and the way out. Fails at run time on code without
##   the owner rule, which writes there. Not run as root, nor where `/tmp` is
##   not root-owned.
## * **A link at a script's place is kept on removal.** The generated
##   script moved away and a link to it put at its place: uninstall keeps the
##   link and the script it leads to; the control, the script back at its
##   place, is removed.
## * **A search-only directory is passed through** (Linux). A home below a
##   `0711` directory (search, no read) is written. Passes on code that
##   writes by path too; it guards the descriptor walk, which must open the
##   directories on the way for search only. Not run as root, for whom no
##   permission bit stops a read.
##
## Every path is under a scratch directory made with `createTempDir`, except
## the owner case's home, which must lie directly in `/tmp`: it has a random
## name, is checked absent first, and anything the write left there (on code
## without the owner rule) is removed by that exact path. The shells are the
## host's own bash, linked into a scratch `PATH`; the script is a fixed
## text. The system root (`systemRoot`) is a scratch directory too, so the
## host's bash-completion is not found and nothing outside the scratch is
## read for it. Nothing is mocked. POSIX only.

import std/[os, strutils, sysrand, tempfiles, unittest]

import repro_test_support/reasoned_skip

when not defined(windows):
  import std/posix
  import clispec/[completion, completion_install, completion_scripts]
  import repro_cli_support/completion_hooks
  import repro_cli_support/shell_rc_files

  # The trusted-link rule refuses a link in a directory a group other than
  # root's may write, so the scratch directories are made under umask 022
  # whatever the runner's umask is (002 on user-private-group systems).
  discard umask(Mode(0o022))

  type Scratch = object
    base, root, bin: string

  proc newScratch(name: string): Scratch =
    # A new directory with an unpredictable name, made by this run alone.
    result.base = expandFilename(createTempDir("rc_hooks_" & name & "_", ""))
    result.root = result.base / "root"
    result.bin = result.base / "bin"
    createDir(result.root)
    createDir(result.bin)

  proc request(s: Scratch; home: string): CompletionHookRequest =
    CompletionHookRequest(
      scope: csUser, systemRoot: s.root, program: "repro",
      env: CliInstallEnv(home: home, xdgDataHome: home / ".local/share",
        xdgConfigHome: home / ".config"),
      pathEnv: s.bin, user: "nobody",
      script: proc (shell: CliShell): string =
        "# repro completion for " & $shell & "\n")

  proc linkBash(s: Scratch): bool =
    ## The host's bash, as the one shell on the scratch `PATH`.
    let exe = findExe("bash")
    if exe.len == 0:
      return false
    createSymlink(exe, s.bin / "bash")
    true

  proc fileEntry(entries: openArray[CompletionHookEntry]): CompletionHookEntry =
    for e in entries:
      if e.shell == cshBash and e.target == ctkFile:
        return e
    doAssert false, "no bash script entry in the report"

  proc randomName(): string =
    const digits = "0123456789abcdef"
    for b in urandom(8):
      result.add(digits[int(b) shr 4])
      result.add(digits[int(b) and 15])

  suite "test_shell_rc_writes_through_completion_hooks":

    test "a relative link is read from the real directory it is in":
      let s = newScratch("relative")
      createDir(s.base / "real/h")
      createDir(s.base / "real/dot")
      writeFile(s.base / "real/dot/bashrc", "")
      createSymlink("../dot/bashrc", s.base / "real/h/.bashrc")
      createSymlink(s.base / "real/h", s.base / "alias")
      check rcFileWritePath(s.base / "alias/.bashrc") ==
        s.base / "real/dot/bashrc"

    test "the owner rule names the way out":
      var tmp: Stat
      let tmpDir = expandFilename("/tmp")
      doAssert lstat(tmpDir.cstring, tmp) == 0
      if geteuid() == 0 or tmp.st_uid != Uid(0):
        skip("this case needs an unprivileged user and a root-owned /tmp")
      else:
        let s = newScratch("owner")
        let home = tmpDir / ("repro-rc-owner-" & randomName())
        doAssert not dirExists(home) and not symlinkExists(home)
        if not linkBash(s):
          skip("no bash on PATH")
        else:
          try:
            let e = fileEntry(ensureCompletionHooks(request(s, home)))
            check e.outcome == coRefusedForeign
            check (tmpDir & " is owned by uid 0") in e.detail
            check "with sudo and --system" in e.detail
            check "or per user" in e.detail
            check not dirExists(home)
          finally:
            # On code without the owner rule the write went ahead: remove
            # what it left, by this run's own random name.
            if dirExists(home) and not symlinkExists(home):
              removeDir(home)

    test "a link at a script's place is kept on removal, never followed":
      # The generated script moved away and a link to it put at its place:
      # removal keeps the link and the script it leads to (the plan followed
      # a link, so the file is not the one repro wrote there).
      let s = newScratch("removelink")
      createDir(s.base / "home")
      if not linkBash(s):
        skip("no bash on PATH")
      else:
        # A real generated script: removal takes a file for repro's only by
        # clispec's generated header (cliIsGeneratedCompletionScript).
        var req = request(s, s.base / "home")
        req.script = proc (shell: CliShell): string =
          cliCompletionScript(shell, "repro")
        let e = fileEntry(ensureCompletionHooks(req))
        check e.outcome == coInstalled
        check cliIsGeneratedCompletionScript(readFile(e.path), cshBash, "repro")
        let moved = s.base / "moved-script"
        moveFile(e.path, moved)
        createSymlink(moved, e.path)
        let r = fileEntry(uninstallCompletionHooks(req))
        check r.outcome == coKeptForeign
        check symlinkExists(e.path)
        check fileExists(moved)
        # Control: the script back at its place is removed.
        removeFile(e.path)
        moveFile(moved, e.path)
        let c = fileEntry(uninstallCompletionHooks(req))
        check c.outcome == coRemoved
        check not fileExists(e.path)

    test "a search-only directory is passed through":
      when not defined(linux):
        skip("only Linux opens the directories on the way for search only")
      else:
        if geteuid() == 0:
          skip("root reads every directory; this case needs an unprivileged " &
               "user")
        else:
          let s = newScratch("searchonly")
          createDir(s.base / "top/home")
          let home = s.base / "top/home"
          if not linkBash(s):
            skip("no bash on PATH")
          else:
            setFilePermissions(s.base / "top",
              {fpUserExec, fpGroupExec, fpOthersExec})
            try:
              let e = fileEntry(ensureCompletionHooks(request(s, home)))
              check e.outcome == coInstalled
              check fileExists(e.path)
            finally:
              setFilePermissions(s.base / "top",
                {fpUserRead, fpUserWrite, fpUserExec})

else:
  suite "test_shell_rc_writes_through_completion_hooks":
    test "POSIX only":
      skip("the owner rule and the descriptor walk are POSIX; the Windows " &
           "writer is not run here")
