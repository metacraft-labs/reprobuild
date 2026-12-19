## Shell fragments shared by source-fetch action emitters.

import std/[os, strutils]
import blake3

const
  CurlFetchRetryArgs* =
    "--retry 5 --retry-delay 2 --retry-max-time 300 --retry-all-errors " &
    "--connect-timeout 30 --max-time 300"

  CurlFetchTransportArgs* =
    "--proto =https,http --proto-redir =https,http --max-redirs 5"
    ## SEC-866 (Sandbox-And-Monitoring.md, "What a hatched shell fetch edge
    ## runs"): a fetch reaches http(s) only, also across redirects, and
    ## follows at most five.

  GitFetchEnv* = "-u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_CONFIG " &
    "-u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE " &
    "-u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES " &
    "-u GIT_TEMPLATE_DIR -u GIT_NAMESPACE -u GIT_REPLACE_REF_BASE " &
    "-u GIT_SHALLOW_FILE -u GIT_PROXY_COMMAND -u GIT_SSL_NO_VERIFY " &
    "-u GIT_SSH -u GIT_SSH_VARIANT -u GIT_EXTERNAL_DIFF " &
    "GIT_NO_REPLACE_OBJECTS=1 " &
    "HOME=/dev/null XDG_CONFIG_HOME=/dev/null " &
    "GIT_ALLOW_PROTOCOL=https:http GIT_TERMINAL_PROMPT=0 " &
    "GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null " &
    "GIT_SSH_COMMAND=false GIT_ASKPASS=false SSH_ASKPASS=false " &
    "GIT_HTTP_LOW_SPEED_LIMIT=1000 GIT_HTTP_LOW_SPEED_TIME=60"
    ## The arguments `env` gets before every git a fetch edge runs: http(s)
    ## only, no prompt, and none of the operator's configuration -- no
    ## system or global file, no `GIT_CONFIG_PARAMETERS`/`GIT_CONFIG_COUNT`
    ## passed in, and a HOME with no `.netrc` (credential helpers,
    ## `insteadOf` rewrites) -- nor ssh identity; and none of the variables
    ## that point git at another repository, object store, template, proxy
    ## or a disabled TLS check. A deny-list, not `env -i`: an empty
    ## environment also drops what git needs on Windows (`SYSTEMROOT`, the
    ## MSYS paths). A transfer slower than
    ## 1000 bytes/s for 60 s is abandoned. A git source over ssh needs a
    ## credential approved for it, which this engine does not yet resolve,
    ## so ssh is refused (stricter than the spec allows).

type
  FetchValueError* = object of ValueError
    ## A recipe value a fetch edge refuses (SEC-866): raised when the edge
    ## is registered, naming the field, before any script exists.

proc shellQuote*(value: string): string =
  ## `value` as one single-quoted shell word: nothing in it is expanded,
  ## and each `'` is written `'\''` (SEC-866). The only way a recipe value
  ## enters a fetch script.
  "'" & value.replace("'", "'\\''") & "'"

proc fetchPathText(path: string): string =
  ## `path` as a fetch script spells it: Windows separators made `/` for the
  ## MSYS shell; unchanged on POSIX.
  when defined(windows):
    result = path.replace("\\", "/")
  else:
    result = path

proc shellQuotePath*(path: string): string =
  ## A path as one single-quoted word. On Windows its separators are made
  ## `/` for the MSYS shell; on POSIX a backslash is an ordinary file-name
  ## character and is kept, or the edge would act on a different path.
  result = shellQuote(fetchPathText(path))

proc refuseFetchValue(field, value, why: string) {.noreturn.} =
  var shown = value
  if shown.len > 120: shown = shown[0 ..< 120] & "…"
  raise newException(FetchValueError,
    "fetch " & field & " refused (" & why & "): " & escape(shown))

proc hasControlOrSpace(value: string): bool =
  for ch in value:
    if ord(ch) < 0x21 or ord(ch) == 0x7f: return true
  false

proc isHex(value: string): bool =
  if value.len == 0: return false
  for ch in value:
    if ch notin {'0' .. '9', 'a' .. 'f', 'A' .. 'F'}: return false
  true

proc validateFetchUrl*(url: string; field = "url") =
  ## An http(s) URL that can be neither shell text nor an option (SEC-866).
  ## A vendored `file:./` source is not a URL here: see
  ## `vendoredFilePath`.
  if url.len == 0: refuseFetchValue(field, url, "empty")
  if url[0] == '-': refuseFetchValue(field, url, "starts with '-'")
  if url.hasControlOrSpace:
    refuseFetchValue(field, url, "contains whitespace or a control character")
  let lower = url.toLowerAscii()
  var rest = ""
  if lower.startsWith("https://"): rest = url[8 .. ^1]
  elif lower.startsWith("http://"): rest = url[7 .. ^1]
  elif lower.startsWith("ssh://") or lower.startsWith("git+ssh://"):
    refuseFetchValue(field, url,
      "ssh needs a credential approved for the source, which is not configured")
  else:
    refuseFetchValue(field, url, "the scheme must be https or http")
  if rest.len == 0 or rest[0] in {'/', '@', ':'}:
    refuseFetchValue(field, url, "no host")

proc validateHttpsUrl*(url: string; field = "url") =
  ## ``validateFetchUrl``, and https only: a fetch whose integrity does not
  ## rest on a full content digest (a git ref used without an object id, a
  ## cargo git dependency pinned only by its commit) must not travel over
  ## plain http (SEC-866). A digest-pinned fetch may use http: the digest,
  ## not the transport, fixes its bytes.
  validateFetchUrl(url, field)
  if not url.toLowerAscii().startsWith("https://"):
    refuseFetchValue(field, url,
      "must be https: nothing but the transport protects what it fetches")

proc validateDigestHex*(hex: string; field = "digest") =
  ## A SHA-256 or BLAKE3-256 digest: exactly 64 hexadecimal digits.
  if hex.len != 64 or not hex.isHex:
    refuseFetchValue(field, hex, "not 64 hexadecimal digits")

proc isFullObjectId*(value: string): bool =
  ## A full git object id: 40 (SHA-1) or 64 (SHA-256) hexadecimal digits.
  (value.len == 40 or value.len == 64) and value.isHex

proc validateGitRef*(name: string; field = "git ref") =
  ## A ref used only as a fetch hint: `git check-ref-format` rules over a
  ## restricted charset, never an option (SEC-866).
  if name.len == 0: refuseFetchValue(field, name, "empty")
  if name[0] == '-': refuseFetchValue(field, name, "starts with '-'")
  for ch in name:
    if ch notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '.', '_', '/', '-'}:
      refuseFetchValue(field, name, "a character outside [A-Za-z0-9._/-]")
  if ".." in name or "@{" in name or "//" in name:
    refuseFetchValue(field, name, "contains '..', '@{' or '//'")
  if name[0] == '/' or name.endsWith("/") or name.endsWith(".") or
      name.endsWith(".lock"):
    refuseFetchValue(field, name, "starts with '/' or ends with '/', '.' or '.lock'")
  for component in name.split('/'):
    if component.len > 0 and component[0] == '.':
      refuseFetchValue(field, name, "a component starts with '.'")

proc validateGitPin*(objectId, refHint: string) =
  ## A git source's pin: a full object id is mandatory; a ref is only a
  ## hint of where to fetch (SEC-866). A ref alone is accepted here and
  ## fails its edge, which names the id the ref resolves to now.
  if objectId.len > 0 and not objectId.isFullObjectId:
    refuseFetchValue("git revision", objectId,
      "not a full object id (40 or 64 hexadecimal digits)")
  if refHint.len > 0: validateGitRef(refHint)
  if objectId.len == 0 and refHint.len == 0:
    refuseFetchValue("git revision", "", "missing")

proc validateRelativePath*(path: string; field = "path") =
  ## A path a recipe gives inside its tree: relative, normalised, no `..`,
  ## never an option (SEC-866).
  if path.len == 0: return
  if path[0] in {'/', '\\', '-'}:
    refuseFetchValue(field, path, "absolute, or starts with '-'")
  if path.len >= 2 and path[1] == ':':
    refuseFetchValue(field, path, "absolute")
  if path.hasControlOrSpace:
    refuseFetchValue(field, path, "contains whitespace or a control character")
  for component in path.replace('\\', '/').split('/'):
    if component in ["", ".", ".."]:
      refuseFetchValue(field, path, "not normalised (empty, '.' or '..' component)")

const
  ShellFetchNetworkEscapeHatch* = "downloads a pinned archive and " &
    "verifies it against its SHA-256 before anything reads it"
    ## The network escape hatch every shell fetch edge declares
    ## (``buildAction(networkEscapeHatch = ...)``): its script takes a
    ## source named by a pinned digest with ``curl`` (or ``git``) and checks
    ## the digest before anything reads the bytes, so what it brings in is
    ## fixed whichever server answered. The edge stays ``netDenied``; the
    ## hatch is what lets it run outside the run-time confinement of
    ## ``netDenied``, keyed apart from an unhatched edge and reported on
    ## every run.

  ShellFetchGitNetworkEscapeHatch* = "fetches a git source pinned by its " &
    "object id and verifies its archive against its SHA-256"
    ## The hatch of a fetch edge for a git source. git parses what the
    ## server sends before either check, so it does not claim "before
    ## anything reads it" (Sandbox-And-Monitoring.md, "What is pinned").

  CargoVendorGitNetworkEscapeHatch* = "downloads pinned crate archives, " &
    "verifying each against its SHA-256 before anything reads it, and " &
    "fetches git sources pinned by their object ids"
    ## The hatch of a cargo vendor edge whose plan has git sources.

proc shellFetchGitNetworkEscapeHatch*(hashTool = "sha256sum"): string =
  ## ``ShellFetchGitNetworkEscapeHatch`` naming the digest ``hashTool``
  ## checks.
  if hashTool == "b3sum":
    ShellFetchGitNetworkEscapeHatch.replace("SHA-256", "BLAKE3")
  else:
    ShellFetchGitNetworkEscapeHatch

proc shellFetchNetworkEscapeHatch*(hashTool = "sha256sum";
                                   cargoGit = false): string =
  ## The hatch for a fetch edge that checks its digest with ``hashTool``
  ## (``sha256sum``, or ``b3sum`` for a ``fetch:`` block pinned by a BLAKE3
  ## digest), so the justification names the digest the script checks.
  ## ``cargoGit``: a cargo vendor edge whose plan has git sources, which
  ## does not claim a check before anything reads them.
  if cargoGit:
    CargoVendorGitNetworkEscapeHatch
  elif hashTool == "b3sum":
    ShellFetchNetworkEscapeHatch.replace("SHA-256", "BLAKE3")
  else:
    ShellFetchNetworkEscapeHatch

proc archiveDecompressorTool(archiveUrl: string): string =
  var normalized = archiveUrl.toLowerAscii()
  for marker in ['?', '#']:
    let markerPos = normalized.find(marker)
    if markerPos >= 0:
      normalized.setLen(markerPos)
  if normalized.endsWith(".tar.xz") or normalized.endsWith(".txz") or
      normalized.endsWith(".tar.lzma"):
    return "xz"
  # A crates.io `.crate` is a gzipped tarball under another name
  # (https://doc.rust-lang.org/cargo/reference/registry-web-api.html);
  # without it here the extraction ran with no gzip on PATH.
  if normalized.endsWith(".tar.gz") or normalized.endsWith(".tgz") or
      normalized.endsWith(".crate"):
    return "gzip"
  if normalized.endsWith(".tar.bz2") or normalized.endsWith(".tbz2") or
      normalized.endsWith(".tbz"):
    return "bzip2"
  if normalized.endsWith(".tar.zst") or normalized.endsWith(".tzst"):
    return "zstd"

proc isCommitId*(revision: string): bool =
  ## A full 40-hex SHA-1 object id (the only revision spelling that is not
  ## a ref); a ``fetch:`` block's ``gitRevision`` may be this or a tag /
  ## branch name, and the two are fetched differently (``git clone
  ## --branch`` cannot name a commit).
  if revision.len != 40: return false
  for ch in revision:
    if ch notin {'0' .. '9', 'a' .. 'f', 'A' .. 'F'}: return false
  true

proc gitArchiveFetchScript*(url, objectId, refHint, tarball: string): string =
  ## The shell that acquires a git source as a tarball (SEC-866): the
  ## object id is the pin; a ref is only a hint of where to fetch. git runs
  ## with `GitFetchEnv` (http(s) only, none of the operator's configuration
  ## or identity), every value is one single-quoted word after `--` where
  ## git takes one, and the fetched commit must be the pinned object id
  ## before `git archive` writes the (uncompressed) tarball. Its working
  ## directory is removed on every path, a refusal included. A pin with a
  ## ref and no object id resolves the ref read-only (`git ls-remote`),
  ## fetches no objects, and fails naming the id it resolves to now, so the
  ## author can pin it. The tarball's digest is checked by the caller like
  ## any download (`appendVerifiedDownload`'s check half).
  validateFetchUrl(url, "git url")
  validateGitPin(objectId, refHint)
  let qUrl = shellQuote(url)
  let qTar = shellQuotePath(tarball)
  let qWork = shellQuotePath(tarball & ".git")
  let qPart = shellQuotePath(tarball & ".part")
  let git = "env " & GitFetchEnv & " git"
  if objectId.len == 0:
    let qRef = shellQuote(refHint)
    # The first line's object id, by parameter expansion (no `cut`/`head`
    # tools): everything before the first tab.
    return "repro_resolved=$(" & git & " ls-remote -- " & qUrl & " " & qRef &
      ") || repro_resolved=; " &
      "repro_resolved=\"${repro_resolved%%[[:space:]]*}\"; " &
      "echo \"repro: the git pin names " &
      "only a ref; pin its object id: ${repro_resolved:-<unresolved>}\" >&2; exit 1; "
  let qId = shellQuote(objectId.toLowerAscii())   # as rev-parse prints it
  result = "if [ ! -f " & qTar & " ]; then "
  result.add("rm -rf " & qWork & " " & qPart & "; ")
  result.add(git & " init -q -- " & qWork & "; ")
  # `remote add` takes no `--`; the name is fixed and the URL validated
  # (`validateFetchUrl`: never starts with '-').
  result.add(git & " -C " & qWork & " remote add origin " & qUrl & "; ")
  let fetchWhat = if refHint.len > 0: shellQuote(refHint) else: qId
  result.add("if ! " & git & " -C " & qWork & " fetch -q --depth 1 -- origin " &
    fetchWhat & "; then rm -rf " & qWork & "; exit 1; fi; ")
  result.add("repro_got=$(" & git & " -C " & qWork &
    " rev-parse --verify -q 'FETCH_HEAD^{commit}'); ")
  result.add("if [ \"$repro_got\" != " & qId & " ]; then rm -rf " & qWork &
    "; echo \"repro: the git source resolved to $repro_got, not the pinned " &
    "object id\" >&2; exit 1; fi; ")
  result.add("if " & git & " -C " & qWork & " archive --format=tar -o " & qPart &
    " " & qId & "; then mv -f " & qPart & " " & qTar & "; else rm -f " & qPart &
    "; rm -rf " & qWork & "; exit 1; fi; ")
  result.add("rm -rf " & qWork & "; fi; ")

proc shellFetchToolIdentityRefs*(hashTools: openArray[string];
                                 copiesDataFile = false;
                                 archiveUrl = ""): seq[string] =
  ## Keep the execution profile aligned with every external command emitted
  ## by ``appendCurlDownload`` and ``appendTarExtraction``.
  result = @["sh", "rm", "mkdir", "curl", "mv"]
  for tool in hashTools:
    if tool.len > 0 and tool notin result:
      result.add(tool)
  if copiesDataFile:
    result.add("cp")
  else:
    result.add("tar")
    let decompressor = archiveDecompressorTool(archiveUrl)
    if decompressor.len > 0:
      result.add(decompressor)

proc shellFetchRuntimeEnv*(): seq[(string, string)] =
  ## Acquisition tools must use their own runtimes, not the fetched product's
  ## dependency libraries. Explicit action overrides survive auxiliary-path
  ## projection without changing PATH, linker inputs, or monitor injection.
  when defined(macosx):
    @[("LD_LIBRARY_PATH", ""), ("DYLD_LIBRARY_PATH", "")]
  elif defined(posix):
    @[("LD_LIBRARY_PATH", "")]
  else:
    @[]

proc appendNoLinkGuard*(script: var string; projectRoot: string;
                        paths: openArray[string]) =
  ## SEC-866 (Sandbox-And-Monitoring.md, "Every path a fetch edge
  ## changes"; hardened in Phase B): before an
  ## unconfined fetch edge creates, removes or renames anything, EVERY
  ## existing component of each of ``paths`` below ``projectRoot`` -- not only
  ## the final one -- must not be a symbolic link; a link anywhere on the path
  ## fails the edge. The project root itself is the caller's and may be one.
  let root = fetchPathText(projectRoot.normalizedPath)
  var checked: seq[string]
  for path in paths:
    let p = fetchPathText(path.normalizedPath)
    if p == root:
      continue
    if not p.startsWith(root & "/"):
      raise newException(FetchValueError, "a fetch edge's path " & p &
        " is not under its project root " & root &
        ", so the no-link check cannot place it")
    var at = root
    for component in p[root.len + 1 .. ^1].split('/'):
      if component.len == 0 or component == ".":
        continue
      at = at & "/" & component
      if at notin checked:
        checked.add at
  for at in checked:
    script.add("if [ -L " & shellQuotePath(at) & " ]; then echo " &
      shellQuote("repro: refused: " & at & " is a symbolic link; a fetch " &
        "edge creates, removes and renames under the project root only " &
        "through real directories") & " >&2; exit 1; fi; ")

proc appendCurlDownload*(script: var string; destination, url: string) =
  ## Download `url` into `destination & ".part"` (a sibling temporary file)
  ## with http(s) only (`CurlFetchTransportArgs`), the URL one quoted word
  ## passed with `--url`, never as text or an option (SEC-866). The caller
  ## verifies the partial file and renames it (`appendVerifiedDownload`).
  validateFetchUrl(url)
  let qPartial = shellQuotePath(destination & ".part")
  script.add("rm -f " & qPartial & "; ")
  # `-q` first: no `~/.curlrc` (or `$CURL_HOME`) option applies.
  script.add("if ! curl -q -fsSL " & CurlFetchRetryArgs & " " &
    CurlFetchTransportArgs & " -o " & qPartial & " --url " & shellQuote(url) &
    " || [ ! -s " & qPartial & " ]; then rm -f " & qPartial &
    "; echo 'repro: the download failed' >&2; exit 1; fi; ")

proc hashCheckCommand(hashTool, hashHex, path: string): string =
  ## `hashTool -c` over one line naming `path`: exit 0 only on a match.
  ## `sha256sum -c --strict --status`; `b3sum` has no `--status` (it is a
  ## usage error, exit 2), so `b3sum -c --quiet`, which prints only a
  ## mismatch.
  let flags = if hashTool == "b3sum": " -c --quiet -" else: " -c --strict --status -"
  "printf '%s  %s\\n' " & shellQuote(hashHex) & " " & shellQuotePath(path) &
    " | " & hashTool & flags

proc appendVerifiedDownload*(script: var string; destination, url, hashHex: string;
                             hashTool = "sha256sum") =
  ## SEC-866: nothing unverified is left where it would be used. A file
  ## already at `destination` is verified again, and deleted (failing the
  ## edge) when it no longer matches. Otherwise the download goes to a
  ## temporary name, is verified there, and only then renamed into place;
  ## a mismatch deletes it and fails the edge.
  validateDigestHex(hashHex)
  let qDest = shellQuotePath(destination)
  let qPartial = shellQuotePath(destination & ".part")
  script.add("if [ -f " & qDest & " ]; then if ! " &
    hashCheckCommand(hashTool, hashHex, destination) & "; then rm -f " & qDest &
    "; echo 'repro: a stored source failed its digest check; removed' >&2; " &
    "exit 1; fi; else ")
  script.appendCurlDownload(destination, url)
  script.add("if " & hashCheckCommand(hashTool, hashHex, destination & ".part") &
    "; then mv -f " & qPartial & " " & qDest & "; else rm -f " & qPartial &
    "; echo 'repro: the download failed its digest check; removed' >&2; " &
    "exit 1; fi; fi; ")

proc appendVerifiedTarball*(script: var string; tarball, hashHex: string;
                            hashTool = "sha256sum") =
  ## The check half alone, for a tarball another step wrote (a git
  ## archive): verified, or deleted and the edge failed.
  validateDigestHex(hashHex)
  script.add("if ! " & hashCheckCommand(hashTool, hashHex, tarball) &
    "; then rm -f " & shellQuotePath(tarball) &
    "; echo 'repro: the source failed its digest check; removed' >&2; " &
    "exit 1; fi; ")

const ShellNoLinkFunction* = """repro_nolink() { repro_nl_r=$1; repro_nl_p=$2; case "$repro_nl_p" in "$repro_nl_r"/*) ;; *) echo "repro: refused: $repro_nl_p is not under $repro_nl_r" >&2; exit 1;; esac; repro_nl_rest=${repro_nl_p#"$repro_nl_r"/}; repro_nl_at=$repro_nl_r; while [ -n "$repro_nl_rest" ]; do repro_nl_c=${repro_nl_rest%%/*}; case "$repro_nl_rest" in */*) repro_nl_rest=${repro_nl_rest#*/};; *) repro_nl_rest=;; esac; case "$repro_nl_c" in ''|.) continue;; esac; repro_nl_at=$repro_nl_at/$repro_nl_c; if [ -L "$repro_nl_at" ]; then echo "repro: refused: $repro_nl_at is a symbolic link; a fetch edge writes only through real directories" >&2; exit 1; fi; done; }; """
  ## `repro_nolink ROOT PATH`: the run-time form of `appendNoLinkGuard`, for
  ## a path known only when the script runs (a vendored crate's directory).
  ## Every component of PATH below ROOT, the last included, must not be a
  ## symbolic link, and PATH must lie under ROOT. ROOT itself is the
  ## caller's and is checked by the static guard.

const ShellQuoteFunction* = """repro_sq() { repro_sq_s=$1; repro_sq_o=; while :; do case "$repro_sq_s" in *\'*) repro_sq_o="$repro_sq_o${repro_sq_s%%\'*}'\\''"; repro_sq_s=${repro_sq_s#*\'};; *) break;; esac; done; printf "'%s%s'" "$repro_sq_o" "$repro_sq_s"; }; """
  ## `repro_sq VALUE`: VALUE as one single-quoted shell word, for a script
  ## that writes another script from values it learns at run time. Only
  ## shell builtins, so it adds no tool to an edge.

proc noLinkCheck*(root, quotedPath: string): string =
  ## A `repro_nolink` call: `root` is a path the static guard already checks
  ## and `quotedPath` the shell spelling of a path under it (a single-quoted
  ## prefix followed by a double-quoted run-time part).
  "repro_nolink " & shellQuotePath(root) & " " & quotedPath & "; "

const ShellFetchGuardPrelude* =
  "repro_url_ok() { case \"$1\" in https://*|http://*) ;; *) return 1;; esac; " &
  "case \"$1\" in *[[:space:]]*|*[[:cntrl:]]*) return 1;; esac; return 0; }; " &
  "repro_https_ok() { case \"$1\" in https://*) ;; *) return 1;; esac; " &
  "repro_url_ok \"$1\"; }; " &
  "repro_rel_ok() { case \"$1\" in ''|/*|-*|..|../*|*/..|*/../*|*//*) " &
  "return 1;; esac; case \"$1\" in *[[:space:]]*|*[[:cntrl:]]*) return 1;; " &
  "esac; return 0; }; " &
  "repro_sha256_ok() { case \"$1\" in ''|*[!0-9a-fA-F]*) return 1;; esac; " &
  "[ ${#1} -eq 64 ]; }; " &
  "repro_oid_ok() { case \"$1\" in ''|*[!0-9a-fA-F]*) return 1;; esac; " &
  "[ ${#1} -eq 64 ] || [ ${#1} -eq 40 ]; }; " &
  "repro_refuse() { echo \"repro: a manifest value refused: $1\" >&2; exit 1; }; " &
  ShellNoLinkFunction & ShellQuoteFunction
  ## Shell guards for values a script reads at run time from a manifest
  ## (a vendor edge's lockfile-derived lines), the run-time half of
  ## SEC-866's validation: `repro_url_ok` (http(s), no whitespace),
  ## `repro_rel_ok` (relative, no `..` component, not starting with `-` or
  ## `/`), `repro_sha256_ok` (exactly 64 hexadecimal digits: a SHA-256 field
  ## takes nothing shorter) and `repro_oid_ok` (a git object id, 40 or 64
  ## hexadecimal digits). Each value is
  ## checked before it is used, and only ever used as one quoted word.

proc appendVendoredCopy*(script: var string; projectRoot, relPath,
                         destination, hashHex: string;
                         hashTool = "sha256sum") =
  ## A vendored ``file:./<relPath>`` source (SEC-866, Phase A): copied from
  ## inside the project root, never through ``curl``, and verified like a
  ## download. The path is validated (relative, normalised, no ``..``) and
  ## the final component may not be a symbolic link; ``cp -P`` does not
  ## dereference. Hardened in Phase B (see SEC-866).
  validateRelativePath(relPath, "url (file:./ path)")
  validateDigestHex(hashHex)
  let qSrc = shellQuotePath(projectRoot / relPath)
  let qDest = shellQuotePath(destination)
  let qPartial = shellQuotePath(destination & ".part")
  script.add("rm -f " & qPartial & "; ")
  script.add("if [ ! -f " & qSrc & " ] || [ -L " & qSrc & " ]; then " &
    "echo 'repro: a vendored source must be a regular file, not a link' >&2; " &
    "exit 1; fi; ")
  script.add("cp -P -- " & qSrc & " " & qPartial & "; ")
  script.add("if " & hashCheckCommand(hashTool, hashHex, destination & ".part") &
    "; then mv -f " & qPartial & " " & qDest & "; else rm -f " & qPartial &
    "; echo 'repro: the vendored source failed its digest check; removed' >&2; " &
    "exit 1; fi; ")

proc appendTarExtraction*(script: var string; archive, destination: string;
                          stripComponents: int) =
  ## Extract a verified source archive into an existing staging directory.
  ## Windows tar implementations may materialize symlinks as target files;
  ## retrying after the other members exist resolves forward references.
  let forceLocal = when defined(windows): "--force-local " else: ""
  let command = "tar " & forceLocal & "-xf " & shellQuotePath(archive) &
    " -C " & shellQuotePath(destination) & " --strip-components=" &
    $max(0, stripComponents)
  when defined(windows):
    script.add("if ! " & command & "; then " & command & "; fi; ")
  else:
    script.add(command & "; ")

proc projectAnchorOf*(pathUnderRepro: string): string =
  ## The project root a `<project>/.repro/...` path lives under, or "".
  let s = pathUnderRepro.replace('\\', '/')
  let i = s.find("/.repro/")
  if i > 0: s[0 ..< i] else: ""

proc withoutProjectPath*(text, anchor: string): string =
  ## `text` with every spelling of `anchor` — either separator, and on
  ## Windows any case — replaced by `<project>`.
  ##
  ## For hashing a program into an up-to-date token. The token binds WHAT the
  ## program does; where the checkout happens to be is not part of that, and a
  ## token that hashed it made the action's static description differ between
  ## two checkouts of the same recipe — so no portable record could ever be
  ## shared between them (Cache-Scope P3.4). Text that merely names a path
  ## is rewritten by portable logicalization; a path inside a HASH is not
  ## reachable by it, so it has to be taken out before hashing.
  if anchor.len == 0:
    return text
  result = text
  for spelling in [anchor.replace('\\', '/'), anchor.replace('/', '\\')]:
    when defined(windows):
      var i = 0
      var built = ""
      let lower = result.toLowerAscii()
      let needle = spelling.toLowerAscii()
      while i < result.len:
        let hit = lower.find(needle, i)
        if hit < 0:
          built.add(result[i .. ^1])
          break
        built.add(result[i ..< hit])
        built.add("<project>")
        i = hit + needle.len
      result = built
    else:
      result = result.replace(spelling, "<project>")

proc appendVerifiedFetchStamp*(script: var string; stamp: string) =
  ## Called only after successful verification and extraction. Bind the whole
  ## acquisition program so changed extraction settings invalidate consumers,
  ## while repeated verification of the same source does not change its mtime.
  ## Fetch actions remain noncacheable: the stamp is not evidence that a
  ## previously extracted tree still exists or that acquisition was monitored.
  ##
  ## The program is hashed with the project's own path taken out
  ## (`withoutProjectPath`), so two checkouts of one recipe agree on it.
  let token = "repro-source-fetch-v1:" & blake3.toHex(blake3.digest(
    withoutProjectPath(script, projectAnchorOf(stamp))))
  let qStamp = shellQuotePath(stamp)
  script.add("if [ -f " & qStamp & " ] && { " &
    "IFS= read -r repro_fetch_stamp && " &
    "[ \"$repro_fetch_stamp\" = " & shellQuote(token) & " ] && " &
    "! IFS= read -r repro_fetch_extra && [ -z \"$repro_fetch_extra\" ]; " &
    "} < " & qStamp & "; then :; else " &
    "printf '%s\\n' " & shellQuote(token) & " > " & qStamp & "; fi")
