## The shell-completion tree of a home generation, and the per-shell blocks
## that make the shells read it.
##
## A package's completion files stay in its realized prefix. Each
## generation links them into `generations/<id>/share/` under the
## directories the shells search:
##
##   share/bash-completion/completions/<name>
##   share/zsh/site-functions/_<name>
##   share/fish/vendor_completions.d/<name>.fish
##   share/powershell/completions/<name>.ps1
##
## and users reach the active one through the stable
## `<state-dir>/current/share`, never through a generation's own directory
## (it is renamed at the next apply). One managed block per present shell
## names that stable directory, so the block's text does not change from
## one apply to the next and a rollback needs nothing beyond the switch of
## `current`.
##
## Files are found by scanning two conventional layouts of each prefix, not
## by the commands a package exports: a package exports a launcher named
## after the package (`reprobuild`), while its completion is for the
## program (`repro`).
##
## * The Nix / XDG layout (nixpkgs' `installShellCompletion`, and the
##   prefix layout of Reprobuild's own packaging producers):
##   `share/bash-completion/completions/*`, `share/zsh/site-functions/_*`,
##   `share/fish/vendor_completions.d/*.fish`.
## * The clispec archive layout (what a release archive and a Windows
##   installer tree carry): `share/<p>/completions/{<p>.bash,_<p>,<p>.fish,<p>.ps1}`.
##
## Search directories of the shells:
## * bash-completion: https://github.com/scop/bash-completion/blob/main/README.md
##   ("completions/" under each `XDG_DATA_DIRS` entry, loaded on demand).
## * zsh `fpath` and `compinit`: https://zsh.sourceforge.io/Doc/Release/Completion-System.html
## * fish `fish_complete_path`: https://fishshell.com/docs/current/completions.html#where-to-put-completions
##
## The Home Manager module writes the same per-shell text where Nix applies
## the shell environment (`nix/lib/intent.nix`, `completionInitTexts`); keep
## the two in step.

import std/[algorithm, os, sets, strutils, tables]
from repro_core/paths import extendedPath

import repro_local_store
import repro_home_resources
import repro_home_resources/shell_detect

import ./errors
import ./realize

type
  CompletionShell* = enum
    csBash = "bash"
    csZsh = "zsh"
    csFish = "fish"
    csPowerShell = "powershell"

  CompletionEntry* = object
    ## One file of the tree: the link `share/<shareRelativePath>` of the
    ## generation points at `targetPath`, a file in the realized prefix of
    ## `packageId`.
    packageId*: string
    shell*: CompletionShell
    shareRelativePath*: string  ## `/`-separated, below the generation's `share/`
    targetPath*: string         ## absolute path of the file in the prefix
    prefixId*: PrefixIdBytes

const
  CompletionTreeSupported* = not defined(windows)
    ## Whether this build stages the tree. The Windows tree (copies, and a
    ## stable `<state-dir>\share\` mirrored at the switch as `bin\` is) is
    ## not implemented yet; a Windows apply stages nothing and records no
    ## schema-4 manifest, so its no-op detection is unchanged.
  ShareDirName* = "share"
  CompletionBlockId* = "repro-home-completion"
    ## The block id of every completion block, in every host file.
  FishCompletionFileName* = "repro-home-completion.fish"

proc treeDir*(shell: CompletionShell): string =
  ## The directory of `shell`'s files below a `share/` (`/`-separated).
  case shell
  of csBash: "bash-completion/completions"
  of csZsh: "zsh/site-functions"
  of csFish: "fish/vendor_completions.d"
  of csPowerShell: "powershell/completions"

proc isFileOrLinkToFile(path: string): bool =
  ## A regular file, or a symbolic link that resolves to one: a Nix output
  ## may link its `share/` files into another store path.
  try:
    let info = getFileInfo(extendedPath(path), followSymlink = true)
    info.kind == pcFile
  except OSError:
    false

proc dirEntries(dir: string): seq[string] =
  ## The names directly in `dir`, sorted; none when it does not exist.
  if not dirExists(extendedPath(dir)):
    return
  for kind, path in walkDir(extendedPath(dir), relative = true):
    if kind in {pcFile, pcLinkToFile}:
      result.add path
  result.sort()

proc prefixCompletionFiles*(prefix: string):
    seq[tuple[shell: CompletionShell, name, path: string]] =
  ## The completion files a realized prefix carries, as (shell, the name
  ## the file has in the tree, its absolute path), in a stable order. The
  ## Nix / XDG layout wins over the archive layout for the same shell and
  ## name.
  if prefix.len == 0:
    return
  var seen = initHashSet[string]()
  proc add(res: var seq[tuple[shell: CompletionShell, name, path: string]];
           shell: CompletionShell; name, path: string) =
    let key = $shell & "/" & name
    if key in seen or not isFileOrLinkToFile(path):
      return
    seen.incl key
    res.add((shell: shell, name: name, path: path))
  let share = prefix / ShareDirName
  for name in dirEntries(share / "bash-completion" / "completions"):
    if not name.startsWith("."):
      result.add(csBash, name, share / "bash-completion" / "completions" / name)
  for name in dirEntries(share / "zsh" / "site-functions"):
    if name.startsWith("_"):
      result.add(csZsh, name, share / "zsh" / "site-functions" / name)
  for name in dirEntries(share / "fish" / "vendor_completions.d"):
    if name.endsWith(".fish") and not name.startsWith("."):
      result.add(csFish, name, share / "fish" / "vendor_completions.d" / name)
  # The archive layout: share/<p>/completions/, only the files named after
  # <p>, so the directory may hold anything else.
  if dirExists(extendedPath(share)):
    var programs: seq[string]
    for kind, p in walkDir(extendedPath(share), relative = true):
      if kind in {pcDir, pcLinkToDir}:
        programs.add p
    programs.sort()
    for p in programs:
      let dir = share / p / "completions"
      if not dirExists(extendedPath(dir)):
        continue
      result.add(csBash, p, dir / (p & ".bash"))
      result.add(csZsh, "_" & p, dir / ("_" & p))
      result.add(csFish, p & ".fish", dir / (p & ".fish"))
      result.add(csPowerShell, p & ".ps1", dir / (p & ".ps1"))

proc planCompletionEntries*(realized: openArray[RealizedRecord]):
    seq[CompletionEntry] =
  ## Every completion file of the realized packages, as tree entries sorted
  ## by tree path. An application bundle is not searched (its files sit
  ## inside the bundle). Two packages providing one tree path are refused:
  ## a tree, like a bin directory, holds one file per name.
  var owner = initTable[string, string]()
  for r in realized:
    if r.appBundle.storeBundlePath.len > 0:
      continue
    for f in prefixCompletionFiles(r.prefixAbsolutePath):
      let rel = treeDir(f.shell) & "/" & f.name
      if rel in owner:
        if owner[rel] == r.packageId:
          continue
        raiseLauncherFailed(rel, "two packages provide the completion " &
          "file share/" & rel & ": " & owner[rel] & " and " & r.packageId &
          "; a home profile's completion tree can hold only one")
      owner[rel] = r.packageId
      result.add CompletionEntry(packageId: r.packageId, shell: f.shell,
        shareRelativePath: rel, targetPath: f.path, prefixId: r.prefixId)
  result.sort(proc(a, b: CompletionEntry): int =
    cmp(a.shareRelativePath, b.shareRelativePath))

proc generationShareDir*(generationDir: string): string =
  generationDir / ShareDirName

proc entryPath(shareDir, rel: string): string =
  result = shareDir
  for part in rel.split('/'):
    result = result / part

proc stageCompletionTree*(generationDir: string;
                          entries: openArray[CompletionEntry]) =
  ## Make `generationDir/share/` hold exactly `entries`. Each link is made
  ## under a temporary name and renamed over the old entry, so a kill at
  ## any instant leaves every entry either its old target or its new one
  ## (the generation directory may already be committed: ids are content
  ## addressed). Entries the generation no longer has are removed.
  when not CompletionTreeSupported:
    discard generationDir
    discard entries
  else:
    let shareDir = generationShareDir(generationDir)
    var wanted = initHashSet[string]()
    for e in entries:
      wanted.incl e.shareRelativePath
      let dst = entryPath(shareDir, e.shareRelativePath)
      createDir(extendedPath(dst.parentDir))
      try:
        if symlinkExists(dst) and expandSymlink(dst) == e.targetPath:
          continue
      except OSError:
        discard
      let tmp = dst.parentDir / ("." & extractFilename(dst) & ".tmp-" &
        $getCurrentProcessId())
      try:
        if symlinkExists(tmp) or fileExists(tmp):
          removeFile(tmp)
        createSymlink(e.targetPath, tmp)
        moveFile(tmp, dst)
      except OSError as err:
        raiseLauncherFailed(e.shareRelativePath,
          "could not link the completion file into " & dst & ": " & err.msg)
    for shell in CompletionShell:
      let dir = shareDir / treeDir(shell).replace('/', DirSep)
      if not dirExists(dir):
        continue
      for kind, path in walkDir(dir, relative = true):
        let rel = treeDir(shell) & "/" & path
        if rel notin wanted and kind in {pcFile, pcLinkToFile, pcLinkToDir}:
          try:
            removeFile(dir / path)
          except OSError:
            discard

proc completionTreeIntact*(generationDir: string;
                           shareRelativePaths: openArray[string]): bool =
  ## Whether every recorded entry exists and resolves to a file: the
  ## no-op check's part for the tree.
  let shareDir = generationShareDir(generationDir)
  for rel in shareRelativePaths:
    if not isFileOrLinkToFile(entryPath(shareDir, rel)):
      return false
  true

# ---------------------------------------------------------------------------
# Per-shell blocks
# ---------------------------------------------------------------------------

proc shQuote(s: string): string =
  ## `s` as one single-quoted word for Bash, Zsh and Fish.
  "'" & s.replace("'", "'\\''") & "'"

proc fishQuote(s: string): string =
  ## Fish single quotes escape `\` and `'` with a backslash.
  "'" & s.replace("\\", "\\\\").replace("'", "\\'") & "'"

proc psQuote(s: string): string =
  "'" & s.replace("'", "''") & "'"

proc completionBlockText*(shell: CompletionShell; shareDir: string): string =
  ## The block that makes `shell` read the tree under `shareDir` (the
  ## stable `<state-dir>/current/share`).
  ##
  ## * Bash: puts `shareDir` first on `XDG_DATA_DIRS` (keeping the
  ##   specification's default when it was unset), which bash-completion
  ##   searches at Tab time; with no bash-completion loader defined when the
  ##   block runs, it sources the files itself.
  ## * Zsh: puts the tree's `site-functions` first on `fpath` for a later
  ##   `compinit`, and when `compinit` has already run (`compdef` exists),
  ##   autoloads and registers each function for the commands its
  ##   `#compdef` line names.
  ## * Fish: inserts the tree's `vendor_completions.d` into
  ##   `fish_complete_path` after the user's and the administrator's own
  ##   completion directories, so their files still win.
  ## * PowerShell: evaluates each `*.ps1` of the tree.
  case shell
  of csBash:
    "__repro_share=" & shQuote(shareDir) & "\n" &
      "case \":${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:\" in\n" &
      "  *\":$__repro_share:\"*) ;;\n" &
      "  *) export XDG_DATA_DIRS=\"$__repro_share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}\" ;;\n" &
      "esac\n" &
      "if ! declare -F _comp_load >/dev/null 2>&1 &&\n" &
      "   ! declare -F __load_completion >/dev/null 2>&1 &&\n" &
      "   ! declare -F _completion_loader >/dev/null 2>&1; then\n" &
      "  for __repro_f in \"$__repro_share\"/bash-completion/completions/*; do\n" &
      "    if [ -r \"$__repro_f\" ]; then . \"$__repro_f\"; fi\n" &
      "  done\n" &
      "  unset __repro_f\n" &
      "fi\n" &
      "unset __repro_share\n"
  of csZsh:
    "() {\n" &
      "  local d=" & shQuote(shareDir & "/zsh/site-functions") & " f w\n" &
      "  fpath=(\"$d\" ${fpath:#${(b)d}})\n" &
      "  if (( ${+functions[compdef]} )); then\n" &
      "    for f in \"$d\"/_*(N); do\n" &
      "      autoload -Uz -- \"${f:t}\"\n" &
      "      w=''\n" &
      "      IFS= read -r w < \"$f\"\n" &
      "      if [[ $w == '#compdef '* ]]; then\n" &
      "        compdef \"${f:t}\" ${${=${w#\\#compdef }}:#-*}\n" &
      "      fi\n" &
      "    done\n" &
      "  fi\n" &
      "}\n"
  of csFish:
    "set -l __repro_d " & fishQuote(shareDir & "/fish/vendor_completions.d") & "\n" &
      "if not contains -- $__repro_d $fish_complete_path\n" &
      "    set -l __repro_at 0\n" &
      "    for __repro_p in $__fish_config_dir/completions $__fish_sysconf_dir/completions\n" &
      "        set -l __repro_i (contains -i -- $__repro_p $fish_complete_path)\n" &
      "        and test $__repro_i -gt $__repro_at\n" &
      "        and set __repro_at $__repro_i\n" &
      "    end\n" &
      "    if test $__repro_at -eq 0\n" &
      "        set -g fish_complete_path $__repro_d $fish_complete_path\n" &
      "    else if test $__repro_at -ge (count $fish_complete_path)\n" &
      "        set -g fish_complete_path $fish_complete_path $__repro_d\n" &
      "    else\n" &
      "        set -g fish_complete_path $fish_complete_path[1..$__repro_at] $__repro_d $fish_complete_path[(math $__repro_at + 1)..-1]\n" &
      "    end\n" &
      "end\n"
  of csPowerShell:
    "$__reproCompletionDir = " & psQuote(shareDir & "/powershell/completions") & "\n" &
      "if (Test-Path -LiteralPath $__reproCompletionDir) {\n" &
      "  Get-ChildItem -LiteralPath $__reproCompletionDir -Filter '*.ps1' | ForEach-Object {\n" &
      "    Invoke-Expression ([System.IO.File]::ReadAllText($_.FullName))\n" &
      "  }\n" &
      "}\n" &
      "Remove-Variable __reproCompletionDir\n"

proc configHome(homeDir: string): string =
  let x = getEnv("XDG_CONFIG_HOME")
  if x.len > 0 and x.isAbsolute: x else: homeDir / ".config"

proc completionHostFile*(shell: CompletionShell; homeDir: string): string =
  ## The file each shell's block goes in: `~/.bashrc`,
  ## `${ZDOTDIR:-~}/.zshrc`, a `conf.d` file of fish's own, and PowerShell
  ## 7's `CurrentUserAllHosts` profile on Linux and macOS.
  case shell
  of csBash: homeDir / ".bashrc"
  of csZsh:
    let z = getEnv("ZDOTDIR")
    (if z.len > 0 and z.isAbsolute: z else: homeDir) / ".zshrc"
  of csFish: configHome(homeDir) / "fish" / "conf.d" / FishCompletionFileName
  of csPowerShell: configHome(homeDir) / "powershell" / "profile.ps1"

proc completionShellOf(kind: NativeShellKind): CompletionShell =
  case kind
  of nskBash: csBash
  of nskZsh: csZsh
  of nskFish: csFish
  of nskPowerShell: csPowerShell

proc completionResourceAddress*(shell: CompletionShell): string =
  "home.completion." & (if shell == csPowerShell: "pwsh" else: $shell)

proc planCompletionBlocks*(entries: openArray[CompletionEntry];
                           stableShareDir, homeDir: string;
                           present: openArray[DetectedShell]): seq[Resource] =
  ## One `shell.integration` resource per present shell, when the tree has
  ## any entry; none otherwise, so a profile without completion touches no
  ## rc file and the lifecycle removes blocks an earlier generation wrote.
  when not CompletionTreeSupported:
    discard entries
    discard stableShareDir
    discard homeDir
    discard present
  else:
    if entries.len == 0:
      return
    var done = initHashSet[CompletionShell]()
    for s in present:
      let shell = completionShellOf(s.kind)
      if shell in done:
        continue
      done.incl shell
      result.add Resource(kind: rkShellIntegration,
        address: completionResourceAddress(shell),
        lifecyclePolicy: lpDefault,
        shellHostFilePath: completionHostFile(shell, homeDir),
        shellBlockId: CompletionBlockId,
        shellBlockContent: completionBlockText(shell, stableShareDir))

proc presentShells*(extraBinDirs: openArray[string] = []):
    seq[DetectedShell] =
  ## The shells found on this host now: `repro hooks`' detector over
  ## `PATH` and `/etc/shells`, plus `extraBinDirs`. The apply passes the
  ## bin directory of the generation it writes, so a shell the profile
  ## itself installs counts at the apply that installs it: the `PATH` of
  ## the apply still reaches the previous generation's launchers.
  var path = getEnv("PATH")
  for dir in extraBinDirs:
    if dir.len > 0:
      path = (if path.len > 0: path & $PathSep else: "") & dir
  when defined(windows):
    detectShells(path)
  else:
    detectShells(path, "/etc/shells")

proc completionBlockAddresses*(present: openArray[DetectedShell]):
    seq[string] =
  ## The resource addresses of the blocks `planCompletionBlocks` writes for
  ## `present` when the tree has an entry: the no-op check's part for the
  ## blocks, so a shell that appeared since the last apply is not missed.
  when CompletionTreeSupported:
    for s in present:
      let address = completionResourceAddress(completionShellOf(s.kind))
      if address notin result:
        result.add address
  else:
    discard present
