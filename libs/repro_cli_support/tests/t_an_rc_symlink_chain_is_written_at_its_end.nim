## A shell rc file reached through a chain of symlinks
## (`repro_cli_support/shell_rc_files.rcFileWritePath`).
##
## A dotfiles manager often links `~/.bashrc` to a link of its own, which
## links to the real file:
##
##     ~/.bashrc -> ~/links/bashrc -> ~/dotfiles/bash/bashrc
##
## `repro hooks ensure` (the native shell hooks and `--shell-autocomplete`)
## resolves the rc path through `rcFileWritePath` and then replaces the file
## it returns with the managed-block writer, which renames a new file over
## that path. If the returned path is any link of the chain but the last,
## the rename turns that link into a regular file: the dotfiles file never
## gets the block, and the link tying `~/.bashrc` to it is gone.
##
## Each case drives the same calls `repro hooks ensure` makes for a native
## shell block (`rcFileWritePath`, then `applyManagedBlockResource` and
## `destroyManagedBlockResource` on the path it returned), on real files and
## real symlinks under a per-case scratch home. Nothing is mocked.
##
## * A two-link chain (one relative link, one absolute) is written at its
##   end: the block lands in the dotfiles file, which keeps its `0600` mode,
##   and both links stay links; removing the block restores the file.
## * A chain whose last link points at nothing is refused, and nothing is
##   created where it points.
## * A chain with a link into a Nix store (`.../nix/store/...`) is refused
##   even when that link is not the first one, and the store file is left
##   as it is.

import std/[os, strutils, unittest]

import repro_cli_support/shell_rc_files
import repro_home_resources/drivers/managed_block

const
  BlockId = "repro-chain-test"
  Body = "echo repro-chain-test-block\n"
  Original = "# managed by my dotfiles\n"

proc scratchHome(name: string): string =
  result = getTempDir() / ("rc_chain_" & name & "_" & $getCurrentProcessId())
  if dirExists(result):
    removeDir(result)
  createDir(result)

suite "an rc file reached through a chain of symlinks":

  test "the block is written in the file at the end of the chain":
    let home = scratchHome("written")
    let real = home / "dotfiles" / "bash" / "bashrc"
    createDir(parentDir(real))
    writeFile(real, Original)
    setFilePermissions(real, {fpUserRead, fpUserWrite})
    createDir(home / "links")
    createSymlink("../dotfiles/bash/bashrc", home / "links" / "bashrc")
    createSymlink(home / "links" / "bashrc", home / ".bashrc")

    let writePath = rcFileWritePath(home / ".bashrc")
    checkpoint("rcFileWritePath returned " & writePath)
    check writePath == real
    discard applyManagedBlockResource(writePath, BlockId, Body)

    check symlinkExists(home / ".bashrc")
    check symlinkExists(home / "links" / "bashrc")
    check not symlinkExists(real)
    check "repro-chain-test-block" in readFile(real)
    check readFile(home / ".bashrc") == readFile(real)
    check getFilePermissions(real) == {fpUserRead, fpUserWrite}

    destroyManagedBlockResource(rcFileWritePath(home / ".bashrc"), BlockId)
    check readFile(real) == Original
    check symlinkExists(home / ".bashrc")
    check symlinkExists(home / "links" / "bashrc")

  test "a chain that ends at nothing is refused":
    let home = scratchHome("dangling")
    createDir(home / "links")
    createSymlink(home / "not-cloned" / "dotfiles" / "bashrc",
      home / "links" / "bashrc")
    createSymlink(home / "links" / "bashrc", home / ".bashrc")

    expect ValueError:
      discard rcFileWritePath(home / ".bashrc")
    check not dirExists(home / "not-cloned")
    check symlinkExists(home / ".bashrc")
    check symlinkExists(home / "links" / "bashrc")

  test "a chain through a Nix store link is refused":
    let home = scratchHome("store")
    let storeFile = home / "fake" / "nix" / "store" /
      "0000000000000000000000000000000-home-manager-files" / "bashrc"
    createDir(parentDir(storeFile))
    writeFile(storeFile, Original)
    createDir(home / "links")
    createSymlink(storeFile, home / "links" / "bashrc")
    createSymlink(home / "links" / "bashrc", home / ".bashrc")

    var refused = ""
    try:
      discard rcFileWritePath(home / ".bashrc")
    except ValueError as err:
      refused = err.msg
    checkpoint("refusal: " & refused)
    check "Nix store" in refused
    check readFile(storeFile) == Original
    check symlinkExists(home / ".bashrc")
    check symlinkExists(home / "links" / "bashrc")
