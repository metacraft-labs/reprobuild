## Three things every git subprocess in this library relies on:
##
## * `hasGitEntry`: a checkout is a directory with a `.git` entry of EITHER
##   kind -- the directory of an ordinary clone, or the `gitdir:` file of a
##   linked worktree or a submodule (or a link to either);
## * `scrubbedGitRepositoryEnvFrom`: the repository-local variables git
##   exports to hooks and aliases (`GIT_DIR`, `GIT_INDEX_FILE`, the
##   `GIT_CONFIG_KEY_<n>`/`GIT_CONFIG_VALUE_<n>` family, ...) never reach a git
##   that operates on another repository, and the object-store bindings are
##   kept only when the caller asks to preserve them;
## * `gitInputFileCommand`: git reading stdin from a file through git's own
##   POSIX shell, with every word quoted as data.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import git_tool

suite "git_tool":
  test "a .git directory, a gitdir file and a link all make a checkout; nothing else does":
    let scratch = createTempDir("git-tool-", "")
    defer: removeDir(scratch)
    createDir(scratch / "clone" / ".git")
    createDir(scratch / "worktree")
    writeFile(scratch / "worktree" / ".git", "gitdir: /elsewhere/.git/worktrees/w\n")
    createDir(scratch / "linked")
    createSymlink(scratch / "clone" / ".git", scratch / "linked" / ".git")
    createDir(scratch / "plain")
    check hasGitEntry(scratch / "clone")
    check hasGitEntry(scratch / "worktree")
    check hasGitEntry(scratch / "linked")
    check not hasGitEntry(scratch / "plain")
    check not hasGitEntry(scratch / "missing")

  test "repository-local variables are scrubbed, the config-pair family by prefix":
    let env = scrubbedGitRepositoryEnvFrom([
      ("PATH", "/usr/bin"),
      ("GIT_AUTHOR_NAME", "someone"),
      ("GIT_DIR", "/hook/repo/.git"),
      ("GIT_WORK_TREE", "/hook/repo"),
      ("GIT_INDEX_FILE", "/hook/repo/.git/index"),
      ("GIT_CONFIG_COUNT", "1"),
      ("GIT_CONFIG_KEY_0", "core.hooksPath"),
      ("GIT_CONFIG_VALUE_0", "/hook/hooks"),
      ("GIT_CONFIG_KEY_17", "x.y"),
      ("GIT_OBJECT_DIRECTORY", "/hook/repo/.git/objects"),
      ("GIT_ALTERNATE_OBJECT_DIRECTORIES", "/alt"),
      ("GIT_QUARANTINE_PATH", "/hook/repo/.git/objects/incoming")],
      caseInsensitive = false)
    check env.hasKey("PATH")
    check env["GIT_AUTHOR_NAME"] == "someone"
    for scrubbed in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
        "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0",
        "GIT_CONFIG_KEY_17", "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_QUARANTINE_PATH"]:
      checkpoint(scrubbed)
      check not env.hasKey(scrubbed)

  test "preserving the object store keeps exactly the object-store bindings":
    let env = scrubbedGitRepositoryEnvFrom([
      ("GIT_DIR", "/hook/repo/.git"),
      ("GIT_CONFIG_KEY_0", "core.hooksPath"),
      ("GIT_OBJECT_DIRECTORY", "/objects"),
      ("GIT_ALTERNATE_OBJECT_DIRECTORIES", "/alt"),
      ("GIT_QUARANTINE_PATH", "/incoming")],
      preserveObjectStore = true, caseInsensitive = false)
    check env["GIT_OBJECT_DIRECTORY"] == "/objects"
    check env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] == "/alt"
    check env["GIT_QUARANTINE_PATH"] == "/incoming"
    check not env.hasKey("GIT_DIR")
    check not env.hasKey("GIT_CONFIG_KEY_0")
    check isGitObjectStoreEnvKey("GIT_OBJECT_DIRECTORY")
    check not isGitObjectStoreEnvKey("GIT_DIR")

  test "an input file whose path has spaces and quotes reaches git as one word":
    let scratch = createTempDir("git tool input ", "")
    defer: removeDir(scratch)
    let input = scratch / "it's an input file.txt"
    writeFile(input, "hello from stdin\n")
    let gitBin = findExe("git")
    let (program, argv) = gitInputFileCommand(gitBin,
      ["hash-object", "--stdin"], input)
    let viaShell = execProcess(program, args = argv, options = {})
    let direct = execProcess(gitBin, args = ["hash-object", input],
      options = {})
    check viaShell.strip() == direct.strip()
    check viaShell.strip().len == 40
