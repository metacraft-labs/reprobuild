## Trust in the Nim configuration files a compile evaluates.
##
## A compile whose main module is a module the user wrote -- a recipe
## (`repro.nim`: the provider compile and the extraction's `nim dump`) or a
## home/system profile (the profile compile, its configuration dump and its
## per-platform `nim check` probes) -- makes Nim read `nim.cfg` and evaluate
## `config.nims` in every ancestor of that module's directory, and the
## project files in the directory itself (`loadConfigs`,
## https://github.com/nim-lang/Nim/blob/devel/compiler/nimconf.nim), with
## this user's privileges. `requireTrustedRecipeConfiguration` refuses such
## a compile when one of those files was written, or can be replaced, by
## another account: a project kept under `/tmp` has `/tmp` among its
## ancestors, and any local account can create `/tmp/config.nims`. The
## recipe compiles (`repro_interface_artifacts`) and the profile compiles
## (`repro_profile_compile`) share this one implementation, so the two
## cannot apply different rules.
##
## The names keep the `recipeConfig` prefix they had when the recipe
## compiles were the only callers; "recipe" there means the compile's main
## module, whichever kind it is.

import std/[os, strutils]

when defined(posix):
  import std/posix

from ./nix_store_roots import nixStoreDir
from ./paths import extendedPath
from ./windows_acl import PathAcl, PathAclReader, AdminSids,
  ContentWriteRights, foreignGrant, untrustedReason

# Trust in the configuration files above a recipe.
#
# A compile whose main module is the recipe -- the provider compile, and the
# extraction's `nim dump` (`recipeConfigSearchPathFlags`) -- makes Nim read
# `nim.cfg` and evaluate `config.nims` in every ancestor of the recipe's
# directory (`loadConfigs` in Nim's `compiler/nimconf.nim`), with this user's
# privileges. A project under `/tmp` has `/tmp` among those ancestors, and
# any local account can create `/tmp/config.nims`. Such a file -- and one in
# the recipe's own directory, where the same applies to a recipe written
# straight into `/tmp` -- is refused before the compiler starts. It is the
# rule the extraction's nimcache pool follows
# (`ensureInterfaceNimcacheStoreDir`), applied to configuration files:
# nothing another account wrote, or can replace, is used with this user's
# privileges.

type RecipeConfigurationRefusedError* = object of IOError
  ## A configuration file Nim would evaluate in a recipe compile may be
  ## replaced or was written by another account. The message names the file,
  ## its owner and its mode.

const RecipeConfigFileNames* = ["nim.cfg", "config.nims"]
  ## The files Nim reads in each ancestor of the main module's directory
  ## (`DefaultConfig` and `DefaultConfigNims` in `compiler/options.nim`).

proc recipeConfigRealModule(modulePath: string): string =
  ## The recipe as Nim names its main module: absolute, symbolic links
  ## resolved (`setFromProjectName` in `compiler/options.nim`).
  let absoluteModule = absolutePath(modulePath)
  try: expandFilename(absoluteModule)
  except OSError: absoluteModule

proc recipeConfigProjectDir*(modulePath: string): string =
  ## Nim's project directory for the main module `modulePath`: the real
  ## file's directory, itself resolved.
  let moduleDir = parentDir(recipeConfigRealModule(modulePath))
  try: expandFilename(moduleDir)
  except OSError: moduleDir

proc recipeConfigAncestorDirs*(modulePath: string): seq[string] =
  ## The directories whose `RecipeConfigFileNames` Nim reads for a compile
  ## whose main module is `modulePath`, from `/` down to the parent of the
  ## module's directory. Nim resolves the main module, and then its
  ## directory, with `expandFilename` (`setFromProjectName` in
  ## `compiler/options.nim`), so a symbolic link to the recipe, or on the way
  ## to it, is followed here as there: the chain is that of the real file's
  ## directory. The recipe's own directory is not included here; the files
  ## Nim reads there are `recipeConfigProjectFiles`.
  let projectDir = recipeConfigProjectDir(modulePath)
  for dir in parentDirs(projectDir, fromRoot = true, inclusive = false):
    result.add(dir)

proc recipeConfigProjectFiles*(modulePath: string): seq[string] =
  ## The configuration files Nim reads in the recipe's own directory for a
  ## compile whose main module is `modulePath` (`loadConfigs`): `nim.cfg`
  ## and `config.nims`, the recipe's `<name>.nimcfg` / `<name>.nim.cfg`, and
  ## its `<name>.nims`, which `nim c` and `nim dump` both evaluate. Named
  ## after the real file, as Nim names them (`setFromProjectName`).
  ##
  ## They are held to the same rule as the files above the recipe. Most
  ## recipes sit in a directory only their owner can write, where the rule
  ## admits their own files; but a recipe written straight into a shared
  ## sticky directory such as `/tmp` would otherwise have its neighbours'
  ## `/tmp/config.nims` or `/tmp/repro.nims` evaluated without a check.
  let projectDir = recipeConfigProjectDir(modulePath)
  let name = splitFile(recipeConfigRealModule(modulePath)).name
  for file in RecipeConfigFileNames:
    result.add(projectDir / file)
  for ext in [".nimcfg", ".nim.cfg", ".nims"]:
    result.add(projectDir / (name & ext))

proc recipeConfigCandidateFiles*(modulePath: string): seq[string] =
  ## Every configuration file Nim would read for a compile whose main module
  ## is `modulePath`, whether or not it exists: `RecipeConfigFileNames` in
  ## each directory above the recipe's (`recipeConfigAncestorDirs`), then
  ## the files of the recipe's own directory (`recipeConfigProjectFiles`).
  ## The one list both the trust check (`requireTrustedRecipeConfiguration`)
  ## and the provider launch (`providerCompileLaunchCommand`) consult, so a
  ## file one of them knows about the other cannot miss.
  for dir in recipeConfigAncestorDirs(modulePath):
    for name in RecipeConfigFileNames:
      result.add(dir / name)
  result.add(recipeConfigProjectFiles(modulePath))

proc recipeHasConfiguration*(modulePath: string): bool =
  ## Whether Nim would read any configuration file for a compile whose main
  ## module is `modulePath` (`recipeConfigCandidateFiles`).
  for path in recipeConfigCandidateFiles(modulePath):
    if fileExists(extendedPath(path)):
      return true
  false

proc recipeConfigEntryRefusal*(fileOwner, fileMode: int;
                               fileGroupIsOwnPrivate: bool;
                               dirOwner, dirMode: int;
                               dirGroupIsOwnPrivate: bool;
                               me: int): string =
  ## The reason a configuration file may not be evaluated, or "" when it
  ## may. A pure decision over `lstat`/`stat` facts, so that the
  ## other-account cases, which a test cannot create without privilege, are
  ## tested as directly as the rest.
  ##
  ## * The file must be this user's or root's. Anyone else wrote it.
  ## * It must not be writable by another account: group write is accepted
  ##   only from this user's private group (login.defs(5) `USERGROUPS_ENAB`).
  ## * Its directory must be this user's or root's -- a directory's owner can
  ##   rename any entry in it, sticky or not -- and writable by no other
  ##   account unless it is sticky (in a sticky directory, such as `/tmp`,
  ##   only an entry's owner can remove or rename it).
  proc foreign(owner: int): bool = owner != me and owner != 0
  proc othersWrite(mode: int; ownPrivateGroup: bool): bool =
    (mode and 0o002) != 0 or ((mode and 0o020) != 0 and not ownPrivateGroup)
  if foreign(fileOwner):
    return "it belongs to another account"
  if othersWrite(fileMode, fileGroupIsOwnPrivate):
    return "it is writable by other accounts"
  if foreign(dirOwner):
    return "its directory belongs to another account, which can replace it"
  if (dirMode and 0o1000) == 0 and othersWrite(dirMode, dirGroupIsOwnPrivate):
    return "its directory is writable by other accounts and not sticky, so " &
      "another account can replace it"
  ""

proc windowsConfigEntryRefusal*(file, dir: PathAcl; me: string): string =
  ## The reason a file Nim reads for a profile compile on Windows -- the
  ## profile module or a configuration file beside it -- may not be used, or
  ## "" when it may: `recipeConfigEntryRefusal`'s rule, read from owners and
  ## DACLs (`repro_core/windows_acl`). `me` is this process's user SID.
  ##
  ## * The file, or the junction or symbolic link in its place, must be
  ##   this user's or an administrator's (SYSTEM, Administrators,
  ##   TrustedInstaller). Anyone else wrote it.
  ## * Its DACL must not let another principal change its bytes.
  ## * Its directory must be this user's or an administrator's, and its DACL
  ##   must not let another principal take it over or remove what is in it.
  ##   Creating entries there is allowed -- `%PROGRAMDATA%` lets every user
  ##   create files -- because a file another account creates is that
  ##   account's, and refused by the first rule.
  ##
  ## Pure, so the rule is tested on every platform.
  if file.ownerSid notin AdminSids and file.ownerSid != me:
    return "it belongs to another account (" & file.ownerSid & ")"
  if not file.hasDacl:
    return "it has no DACL, which lets every account change it"
  let grant = foreignGrant(file.aces, ContentWriteRights, me)
  if grant.len > 0:
    return "it is writable by other accounts: " & grant
  let dirWhy = untrustedReason(dir.ownerSid, dir.hasDacl, dir.aces, me)
  if dirWhy.len > 0:
    return "its directory can be changed by other accounts: " & dirWhy
  ""

proc profileDirectoryRefusal*(dir: PathAcl; me: string): string =
  ## The reason the directory holding a profile module may not be compiled
  ## from on Windows, or "" when it may. Nim resolves an import from the
  ## importing module's own directory first, so an account that can create
  ## an entry there can place a module the profile imports, and the compile
  ## runs it with this user's privileges. The directory must therefore be
  ## this user's or an administrator's, have a DACL, and let no other
  ## principal create, change or take over its entries
  ## (`ContentWriteRights` covers FILE_ADD_FILE and FILE_ADD_SUBDIRECTORY,
  ## which share their bits with FILE_WRITE_DATA and FILE_APPEND_DATA).
  ## A junction or symbolic link in the directory's place is refused: what
  ## it names is not examined. Pure, so the rule is tested on every
  ## platform.
  if dir.reparsePoint:
    return "it is a junction or symbolic link"
  if dir.ownerSid notin AdminSids and dir.ownerSid != me:
    return "it belongs to another account (" & dir.ownerSid & ")"
  if not dir.hasDacl:
    return "it has no DACL, which lets every account create files in it"
  let grant = foreignGrant(dir.aces, ContentWriteRights, me)
  if grant.len > 0:
    return "other accounts can create or change files in it: " & grant
  ""

proc requireTrustedProfileFilesAcls*(modulePath: string;
                                     reader: PathAclReader; me: string;
                                     judgeDirectory = true) =
  ## Refuse a profile compile on Windows when the profile module
  ## `modulePath`, or a configuration file Nim evaluates in its directory
  ## (`recipeConfigProjectFiles`), was written or can be changed by an
  ## account other than `me` or an administrator
  ## (`windowsConfigEntryRefusal`). Raises `RecipeConfigurationRefusedError`
  ## naming the file and the reason.
  ##
  ## With `judgeDirectory` the profile's directory is judged first
  ## (`profileDirectoryRefusal`): an account that can create entries in it
  ## can place a module the profile imports. The caller sets it for a
  ## compile that runs elevated, which every machine-scope compile does
  ## (System-Profile-And-Infra-Apply.md SPIA-AREQ5); a user's own compile
  ## runs with that user's rights and keeps its profile where the user
  ## chooses (SPIA-AREQ3). The files above the profile's directory are not read
  ## by a profile compile (`--skipParentCfg`), so they are not examined
  ## here. `reader` is
  ## `readPathAcl` in production; a test passes stand-in facts. A junction
  ## or symbolic link is judged as itself: what it names is not examined.
  let profileDir = parentDir(absolutePath(modulePath))
  let dirWhy =
    if judgeDirectory: profileDirectoryRefusal(reader(profileDir), me)
    else: ""
  if dirWhy.len > 0:
    raise newException(RecipeConfigurationRefusedError,
      "refusing to compile the profile " & absolutePath(modulePath) &
      ": Nim reads modules the profile imports from " & profileDir &
      " first, with this user's privileges, and " & dirWhy & "; keep " &
      "the profile in a directory only you and administrators can " &
      "change, and build again")
  var paths = @[absolutePath(modulePath)]
  for path in recipeConfigProjectFiles(modulePath):
    paths.add(path)
  for path in paths:
    let facts = reader(path)
    if not facts.exists or (facts.directory and not facts.reparsePoint):
      continue
    let why = windowsConfigEntryRefusal(facts, reader(parentDir(path)), me)
    if why.len > 0:
      raise newException(RecipeConfigurationRefusedError,
        "refusing to compile the profile " & absolutePath(modulePath) &
        ": Nim would read " & path & " with this user's privileges, and " &
        why & "; remove that file if it is not yours, or keep the profile " &
        "in a directory only you and administrators can change, and build " &
        "again")

proc recipeConfigInsideStoreObject*(path, storeDir: string): bool =
  ## Whether the resolved `path` lies inside a Nix store object: below an
  ## entry of `storeDir`, not directly in it. A store object is immutable
  ## once registered and written only by the Nix daemon, so its files are
  ## trusted whatever owner they show -- inside the Nix build sandbox, root
  ## is not mapped into the user namespace and every store object shows the
  ## overflow uid (65534) instead. The Nim compiler that would evaluate the
  ## file is itself a store object, so trusting the store adds no account to
  ## those the compile already trusts. A file directly in `storeDir` is not
  ## a store object's content: the build users can create one there, so it
  ## is held to the rule like any other.
  let store = storeDir.strip(leading = false, chars = {DirSep, AltSep})
  if store.len == 0 or not path.startsWith(store & DirSep):
    return false
  let rest = path[store.len + 1 .. ^1]
  let slash = rest.find({DirSep, AltSep})
  slash > 0 and slash < rest.len - 1

when defined(posix):
  proc isOwnPrivateGroup*(gid: Gid): bool =
    ## Whether `gid` is this user's private group: the primary group of the
    ## effective user, named as the user is. That is the per-user group
    ## convention (`USERGROUPS_ENAB` in login.defs(5)), under which the
    ## default umask is 002 and a group-writable directory is writable by
    ## this user alone. A shared group such as `users` is not one.
    let pw = getpwuid(geteuid())
    if pw == nil or pw.pw_gid != gid:
      return false
    let gr = getgrgid(gid)
    gr != nil and $gr.gr_name == $pw.pw_name

  proc modeSpelling(mode: int): string = "0" & toOct(mode and 0o7777, 4)

proc requireTrustedRecipeConfiguration*(modulePath: string;
                                        compiled = "recipe") =
  ## Refuse a compile whose main module is `modulePath` when Nim would
  ## evaluate a configuration file -- above the recipe's directory
  ## (`recipeConfigAncestorDirs`) or in it (`recipeConfigProjectFiles`) --
  ## that another account wrote or can replace (`recipeConfigEntryRefusal`).
  ## Raises `RecipeConfigurationRefusedError` naming the file, its owner and
  ## its mode, and the directory's when that is the reason. Nothing is repaired
  ## or removed: the file is someone else's, or someone else may be using it.
  ##
  ## A symbolic link in a configuration file's place is followed, as Nim
  ## follows it: the link must itself be this user's or root's, and the file
  ## it finally resolves to, and that file's directory, are held to the same
  ## rule. Further links on the way to that file are not examined: a link
  ## this user made into a place another account controls is a trust this
  ## user chose to extend.
  ##
  ## A file inside a Nix store object is admitted without examining its
  ## owner or mode (`recipeConfigInsideStoreObject`).
  ##
  ## Called immediately before each such compile starts, not atomically with
  ## Nim's read. A file another account creates after this check, in a
  ## directory it can write (a sticky one such as `/tmp`, or one whose
  ## existing files the rule would refuse), is not seen; and a directory
  ## that holds no configuration file is not examined at all. The spec
  ## states that limit.
  ##
  ## `compiled` names the kind of module in the refusal ("recipe",
  ## "profile"), so the message says which compile was refused.
  ##
  ## POSIX only. On Windows ownership is an ACL: a profile compile checks
  ## the profile and its directory's configuration files by their owners
  ## and DACLs (`requireTrustedProfileFilesAcls`); for a recipe compile the
  ## per-user profile and the checkout's own ACLs are what bound who can
  ## write there.
  when defined(posix):
    let me = int(geteuid())
    proc refuse(path, why: string; owner, mode: int; extra = "") =
      raise newException(RecipeConfigurationRefusedError,
        "refusing to compile the " & compiled & " " &
        absolutePath(modulePath) &
        ": Nim would evaluate the configuration file " & path &
        " with this user's privileges, and " & why & " (owned by uid " &
        $owner & ", mode " & modeSpelling(mode) & ")" & extra &
        "; remove that file if it is not yours, or move the project out " &
        "from under its directory, and build again")
    proc inspect(path: string; st: var Stat; follow: bool): bool =
      ## false when the entry does not exist (or cannot be reached, in which
      ## case Nim cannot open it either).
      let rc = if follow: stat(path.cstring, st) else: lstat(path.cstring, st)
      if rc == 0:
        return true
      let err = errno
      if err in [ENOENT, ENOTDIR, EACCES, ELOOP]:
        return false
      raiseOSError(osLastError(),
        "cannot inspect the recipe configuration file " & path)
    proc checkEntry(path, dir: string; st: Stat) =
      var dirSt: Stat
      if stat(dir.cstring, dirSt) != 0:
        raiseOSError(osLastError(),
          "cannot inspect the directory of the recipe configuration file " &
          path)
      let why = recipeConfigEntryRefusal(int(st.st_uid),
        int(st.st_mode) and 0o7777, isOwnPrivateGroup(st.st_gid),
        int(dirSt.st_uid), int(dirSt.st_mode) and 0o7777,
        isOwnPrivateGroup(dirSt.st_gid), me)
      if why.len > 0:
        refuse(path, why, int(st.st_uid), int(st.st_mode),
          if why.startsWith("its directory"):
            "; the directory " & dir & " is owned by uid " & $dirSt.st_uid &
              ", mode " & modeSpelling(int(dirSt.st_mode))
          else: "")
    let store = nixStoreDir()
    for path in recipeConfigCandidateFiles(modulePath):
      let dir = parentDir(path)
      var st: Stat
      if not inspect(path, st, follow = false):
        continue
      if S_ISLNK(st.st_mode):
        if recipeConfigInsideStoreObject(path, store):
          # The link is part of a store object; what it names is not
          # necessarily, and is examined below.
          var target: Stat
          if not inspect(path, target, follow = true) or
              S_ISDIR(target.st_mode):
            continue
          let resolved = expandFilename(path)
          if not recipeConfigInsideStoreObject(resolved, store):
            checkEntry(resolved, parentDir(resolved), target)
          continue
        let linkOwner = int(st.st_uid)
        if linkOwner != me and linkOwner != 0:
          refuse(path, "it is a symbolic link another account owns",
            linkOwner, int(st.st_mode))
        # The link sits in `dir`, which must not let another account
        # replace it either.
        var dirSt: Stat
        if stat(dir.cstring, dirSt) != 0:
          raiseOSError(osLastError(),
            "cannot inspect the directory of the recipe configuration " &
            "file " & path)
        let dirWhy = recipeConfigEntryRefusal(linkOwner, 0, false,
          int(dirSt.st_uid), int(dirSt.st_mode) and 0o7777,
          isOwnPrivateGroup(dirSt.st_gid), me)
        if dirWhy.len > 0:
          refuse(path, dirWhy, linkOwner, int(st.st_mode),
            "; the directory " & dir & " is owned by uid " &
              $dirSt.st_uid & ", mode " & modeSpelling(int(dirSt.st_mode)))
        var target: Stat
        if not inspect(path, target, follow = true):
          continue
        if S_ISDIR(target.st_mode):
          continue
        let resolved = expandFilename(path)
        if not recipeConfigInsideStoreObject(resolved, store):
          checkEntry(resolved, parentDir(resolved), target)
        continue
      # A directory in a configuration file's place is not read by Nim.
      if S_ISDIR(st.st_mode):
        continue
      if not recipeConfigInsideStoreObject(path, store):
        checkEntry(path, dir, st)
  else:
    discard modulePath
    discard compiled
