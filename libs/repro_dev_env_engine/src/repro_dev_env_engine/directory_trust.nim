## Directory trust for dev-env activation.
##
## An allow record binds a project root to a digest of its *recipe closure*:
## the project file, the local Nim modules it imports or includes (found
## textually, transitively, below the project root), the dev-env lock slice
## and the develop-overrides file. Pulling or checking out a change to any of
## them makes the root untrusted again until `repro allow` is re-run, the way
## direnv blocks a changed `.envrc`.
##
## Both the full `repro dev-env export` and the prompt-time fast path call
## `directoryTrustState`, and so must every other implicit activation (LSP,
## MCP): see Shell-Direnv-Hook.md §"Directory Trust Gate". A process that
## outlives the command that started it, such as the user daemon, calls
## `directoryTrustIn` with the records directory it took at its start.
##
## Record file `$XDG_CONFIG_HOME/repro/allow/<blake3(root)>`:
##   line 1: normalized absolute project root
##   line 2: `recipe=<blake3 hex of the closure>`
## A record without line 2 (written by an older `repro allow`) is stale and
## does not trust anything.
import std/[os, strutils, algorithm, sets]
when defined(posix):
  import std/posix
import blake3
import ./cache_key

type DirectoryTrust* = enum
  dtTrusted        ## record exists and its closure digest matches
  dtUntrusted      ## no usable record for this root
  dtRecipeChanged  ## recorded, but the recipe closure differs now

const RecipeKey = "recipe="

proc hexDigest(data: string): string =
  blake3.digest(data).toHex()

proc readRegularFile(path: string): tuple[found: bool; content: string] =
  ## The content of the regular file at ``path`` (symlinks followed);
  ## ``found`` is false when nothing is there. Anything else that is there, a
  ## directory or a named pipe, raises ``IOError``, and so does a file that
  ## cannot be read. Never waits: a named pipe nobody writes to would block a
  ## plain open for ever, and shell hooks run this at every prompt.
  when defined(posix):
    let fd = posix.open(cstring(path), O_RDONLY or O_NONBLOCK or O_CLOEXEC)
    if fd < 0:
      let code = errno
      if code == ENOENT or code == ENOTDIR:
        return
      raise newException(IOError, "cannot open " & path & ": " &
        $strerror(code))
    defer: discard posix.close(fd)
    # Judged on what was opened, so nothing can be swapped in between.
    var info: posix.Stat
    if fstat(fd, info) != 0 or not S_ISREG(info.st_mode):
      raise newException(IOError, path & " is not a regular file")
    result.found = true
    var chunk = newString(64 * 1024)
    while true:
      let got = posix.read(fd, addr chunk[0], chunk.len)
      if got == 0:
        break
      if got < 0:
        let code = errno
        if code == EINTR:
          continue
        raise newException(IOError, "cannot read " & path & ": " &
          $strerror(code))
      result.content.add(chunk[0 ..< got])
  else:
    if not fileExists(path):
      if dirExists(path):
        raise newException(IOError, path & " is not a regular file")
      return
    result = (true, readFile(path))

proc filePart(path: string): string =
  ## The bytes of ``cache_key.fileFingerprintPart``, which records earlier
  ## releases wrote depend on, but strict about what it reads.
  if path.len == 0:
    return ""
  let file = readRegularFile(path)
  path & "\n" & (if file.found: file.content else: "<missing>")

proc allowRecordsDir*(): string =
  ## Where this process's user keeps the allow records.
  getConfigDir() / "repro" / "allow"

proc allowRecordPathIn(recordsDir, projectRoot: string): string =
  recordsDir / hexDigest(projectRoot)

proc allowRecordPath*(projectRoot: string): string =
  allowRecordPathIn(allowRecordsDir(), projectRoot)

proc joinStatements(source: string): string =
  ## Fold multi-line import statements onto one line, so a hostile module
  ## cannot hide behind `import\n  a,\n  b` or a trailing comma. Folds a line
  ## ending in `,` / `[` / bare `import|include|from` into its successor.
  var cur = ""
  var joining = false
  for raw in source.splitLines:
    let line = raw.strip()
    if joining:
      cur.add(" " & line)
    else:
      cur = line
    joining = cur.endsWith(",") or cur.endsWith("[") or
      cur in ["import", "include", "from"]
    if not joining:
      result.add(cur & "\n")
  if joining: result.add(cur & "\n")

proc localImportCandidates(source: string): seq[string] =
  ## Module paths named by `import`/`include`/`from ... import` statements,
  ## over-approximated: every name is later kept only if it resolves to a file
  ## under the project root, so extra names cost nothing.
  for rawLine in joinStatements(source).splitLines:
    let line = rawLine.strip()
    var rest = ""
    if line.startsWith("import ") or line.startsWith("include "):
      rest = line.split(' ', maxsplit = 1)[1]
    elif line.startsWith("from "):
      rest = line.split(' ', maxsplit = 1)[1].split(" import ")[0]
    else:
      continue
    let hash = rest.find('#')
    if hash >= 0: rest = rest[0 ..< hash]
    # `import a/[b, c]` and `import a, b as c`: flatten brackets and commas.
    var expanded: seq[string]
    let br = rest.find("/[")
    if br >= 0:
      let prefix = rest[0 ..< br]
      for part in rest[br + 2 .. ^1].split({',', ']'}):
        if part.strip().len > 0: expanded.add(prefix & "/" & part.strip())
    else:
      for part in rest.split(','):
        expanded.add(part.strip().split(" as ")[0].split(" except ")[0]
          .strip().strip(chars = {'"'}))
    for e in expanded:
      if e.len > 0: result.add(e)

proc resolveLocalModule(baseDir, projectRoot, name: string): string =
  for dir in [baseDir, projectRoot]:
    for cand in [dir / name, dir / (name & ".nim")]:
      if fileExists(cand) and cand.endsWith(".nim"):
        let norm = os.normalizedPath(absolutePath(cand))
        # Files outside the root are not part of what a checkout can change.
        if norm.startsWith(projectRoot & DirSep): return norm
  ""

proc quotedOrPathTokens(source: string): seq[string] =
  ## Every path-shaped token in the file. A superset of the import statements
  ## (also catches `staticRead`/`include` forms the line scanner misses);
  ## tokens that do not resolve to a local file are discarded by the caller.
  var tok = ""
  for ch in source & "\n":
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '_', '.', '/', '-'}:
      tok.add ch
    else:
      if tok.len > 1: result.add tok
      tok = ""

proc recipeClosureFiles*(projectRoot: string): seq[string] =
  ## Sorted absolute paths of the recipe's local source files.
  var seen = initHashSet[string]()
  var work: seq[string]
  let pf = canonicalProjectFilePath(projectRoot)
  if pf.len > 0: work.add(pf)
  while work.len > 0:
    let f = work.pop()
    if f in seen: continue
    seen.incl f
    var src = ""
    try: src = readRegularFile(f).content
    except CatchableError: continue
    for name in localImportCandidates(src) & quotedOrPathTokens(src):
      let m = resolveLocalModule(parentDir(f), projectRoot, name)
      if m.len > 0 and m notin seen: work.add(m)
  # Compiler configuration next to the recipe runs code at compile time too.
  for cfg in ["config.nims", "nim.cfg", "repro.nims", "reprobuild.nims"]:
    if fileExists(projectRoot / cfg): seen.incl(projectRoot / cfg)
  for f in seen: result.add(f)
  result.sort()

proc recipeClosureDigest*(projectRoot: string): string =
  ## Hex BLAKE3 over the closure's relative paths and contents. Contents are
  ## length-prefixed so file boundaries cannot be shifted. Raises when the
  ## dev-env lock or the develop-overrides file is there but is no regular
  ## file that can be read: such a project can be neither allowed nor checked.
  var buf = ""
  for f in recipeClosureFiles(projectRoot):
    let rel = relativePath(f, projectRoot)
    let body =
      try: readRegularFile(f).content
      except CatchableError: "<unreadable>"
    buf.add("file\n" & rel & "\n" & $body.len & "\n" & body & "\n")
  buf.add("lock\n" & filePart(projectRoot / ".repro" / "dev-env.lock") &
    "\n")
  buf.add("overrides\n" &
    filePart(developOverridesMetadataPath(projectRoot)) & "\n")
  hexDigest(buf)

proc writeAllowRecord*(projectRoot: string) =
  let path = allowRecordPath(projectRoot)
  createDir(parentDir(path))
  writeFile(path, projectRoot & "\n" & RecipeKey &
    recipeClosureDigest(projectRoot) & "\n")

proc directoryTrustIn*(recordsDir, projectRoot: string):
    tuple[state: DirectoryTrust; recipe: string] =
  ## Whether the records in ``recordsDir`` allow the project at
  ## ``projectRoot`` as it is now, and the digest of the recipe closure that
  ## was judged. ``recipe`` is empty when there is no usable record: nothing
  ## of the project is read then. Reads no environment variable. Raises as
  ## ``recipeClosureDigest`` does.
  let path = allowRecordPathIn(recordsDir, projectRoot)
  if not fileExists(path): return (dtUntrusted, "")
  var lines: seq[string]
  try: lines = readFile(path).splitLines()
  except CatchableError: return (dtUntrusted, "")
  if lines.len < 2 or lines[0].strip() != projectRoot or
      not lines[1].startsWith(RecipeKey):
    return (dtUntrusted, "")
  let recipe = recipeClosureDigest(projectRoot)
  if lines[1][RecipeKey.len .. ^1].strip() == recipe:
    (dtTrusted, recipe)
  else:
    (dtRecipeChanged, recipe)

proc directoryTrustState*(projectRoot: string): DirectoryTrust =
  directoryTrustIn(allowRecordsDir(), projectRoot).state

proc implicitActivationAllowed*(projectRoot: string): bool =
  ## Whether a command nobody typed, such as one a shell hook runs, may act
  ## on the project at ``projectRoot``: the user allowed it as it is now, or
  ## the environment (CI, tests) allows every project.
  getEnv("REPRO_DEV_ENV_AUTO_ALLOW") == "1" or
    directoryTrustState(projectRoot) == dtTrusted
