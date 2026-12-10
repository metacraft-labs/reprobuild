## The rc and profile files `repro hooks` writes managed blocks into, and the
## guard every such write goes through.
##
## A shell rc file is often not the user's to edit in place: on a host whose
## home directory is managed by Home Manager or a dotfiles tool, `~/.bashrc`
## is a symlink into the Nix store, read-only, and replacing it with a regular
## file would silently detach it from the configuration that produces it. So
## the writers (the native shell hooks and shell completion) resolve the path
## they are about to edit here first, and refuse a Nix-store or read-only
## target with the remedy, instead of writing. A symlink is resolved to the
## file at the end of its whole chain of links, so that no link of the chain
## is replaced by a file, and a chain that ends at nothing is refused.

import std/os
from std/strutils import replace, startsWith, contains

from repro_core/paths import extendedPath
import repro_core/link_target

proc containsNixStoreSegment*(path: string): bool =
  let normalized = path.replace('\\', '/')
  normalized.startsWith("/nix/store/") or normalized.contains("/nix/store/")

proc absoluteSymlinkTarget(linkPath: string): string =
  let rawTarget = readSymlinkTarget(extendedPath(linkPath))
  if rawTarget.isAbsolute:
    os.normalizedPath(rawTarget)
  else:
    os.normalizedPath(parentDir(linkPath) / rawTarget)

proc inNixStore(path, root: string): bool =
  ## Whether writing `path` would write into the Nix store. Below a test root
  ## (`--system-root`) a path mirrors a system path (`<root>/nix/store/...`
  ## for a PowerShell installed by Nix) without being in the store, so only
  ## the root itself decides.
  if root.len > 0 and path.startsWith(root):
    root.containsNixStoreSegment()
  else:
    path.containsNixStoreSegment()

const MaxRcSymlinks = 40
  ## The most links of a chain `rcFileWritePath` follows: Linux's own limit
  ## on the symlinks one path resolution follows (path_resolution(7)). A
  ## longer chain, or a cycle, is refused.

proc rcFileWritePath*(rcPath: string; root = ""): string =
  ## Return the file to edit for a shell rc managed block: `rcPath`, or the
  ## file at the end of the chain of symlinks starting at it. Every link of
  ## the chain is followed, because the managed-block writer renames a new
  ## file over the path it is given, which turns a link into a regular file:
  ## `~/.bashrc` linking to a link a dotfiles manager keeps, which links to
  ## the real file, would lose that middle link and the dotfiles file would
  ## never get the block. Refuses (`ValueError`) a chain with a link into the
  ## Nix store, one that ends at a read-only file, and one that ends at
  ## nothing, instead of replacing a symlink with a regular file or creating
  ## directories wherever a dangling link points.
  ## `root` is a test root the path may lie under (`--system-root`): a path
  ## below it is in the Nix store only when the root is.
  let expandedRc = extendedPath(rcPath)
  if symlinkExists(expandedRc):
    var target = rcPath
    var links = 0
    while symlinkExists(extendedPath(target)):
      inc links
      if links > MaxRcSymlinks:
        raise newException(ValueError,
          "refusing to write shell rc file " & rcPath & ": it is a chain " &
            "of more than " & $MaxRcSymlinks & " symlinks (or a cycle). " &
            "Fix the links and run this again.")
      target = absoluteSymlinkTarget(target)
      if target.inNixStore(root):
        raise newException(ValueError,
          "refusing to write shell rc file " & rcPath &
            ": it is a Nix-managed symlink into the Nix store (" & target &
            "). Edit the source file in your dotfiles/home-manager " &
            "configuration and rebuild with home-switch.")
    if not fileExists(extendedPath(target)):
      raise newException(ValueError,
        "refusing to write shell rc file " & rcPath &
          ": it is a symlink to " & target & ", which is not a file. " &
          "Fix or remove the link and run this again.")
    let permissions = getFilePermissions(extendedPath(target))
    if fpUserWrite notin permissions:
      raise newException(ValueError,
        "refusing to write shell rc file " & rcPath &
          ": it points at a read-only file (" & target &
          "). Edit the owning source file instead.")
    return target
  if rcPath.inNixStore(root):
    raise newException(ValueError,
      "refusing to write shell rc file in the Nix store: " & rcPath &
        ". Edit the source file in your dotfiles/home-manager configuration " &
        "and rebuild with home-switch.")
  if fileExists(expandedRc):
    let permissions = getFilePermissions(expandedRc)
    if fpUserWrite notin permissions:
      raise newException(ValueError,
        "refusing to write read-only shell rc file " & rcPath &
          ". Edit the owning source file instead.")
  rcPath
