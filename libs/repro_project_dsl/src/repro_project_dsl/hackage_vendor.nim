## The Hackage-closure vendor action -- the Haskell sibling of
## `cargo_vendor` and `npm_vendor`.
##
## A from-source Haskell recipe commits `hackage-vendor.manifest` beside
## itself (format and rationale in `repro_core/hackage_closure`). This action
## turns it into a `file+noindex` package repository and the private cabal
## configuration that names it, so the build runs `cabal build` against
## exactly the pinned closure:
##
##   1. every file is downloaded into a cache keyed by its file name (a
##      package id plus `.tar.gz` or `.cabal`, unique by construction),
##      skipping one already there;
##   2. verified against the manifest's SHA-256 on every run, so a cache
##      entry corrupted in place is caught;
##   3. copied into a freshly emptied repository directory -- rebuilt from
##      scratch, because a file left by a previous closure would still be
##      visible to cabal's solver;
##   4. the private `CABAL_DIR/config` is written, naming that repository and
##      no other. With no Hackage repository configured there is no index
##      to resolve against and nothing to download from, which is what keeps
##      the build offline (cabal's own `--offline` refuses to unpack from a
##      `file+noindex` repository, so it cannot be used for this).
##
## Like the other vendor steps it is one action over the whole manifest (the
## script loops over the file rather than carrying it, so it stays small
## whatever the closure's size), it is non-cacheable because it reaches the
## network, and its stamp is what orders the build after it.
##
## Shared by the `from-source-cabal` convention and the `cabal_package`
## constructor, which sit in libraries that cannot see each other; both emit
## it under the same action id so the engine coalesces them.

import std/[os, strutils]

import repro_core/hackage_closure
import repro_core/paths
import repro_project_dsl
import repro_project_dsl/shell_fetch

export hackage_closure

proc hackageVendorActionId*(packageName: string): string =
  var sanitized = ""
  for ch in packageName:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}:
      sanitized.add(ch)
    else:
      sanitized.add('_')
  if sanitized.len == 0:
    sanitized = "x"
  "hackage-vendor-" & sanitized

proc readHackageVendorManifest*(projectRoot: string): seq[HackageVendorEntry] =
  ## Read and validate the committed manifest, refusing by name when it is
  ## absent: a from-source Haskell recipe without a pinned closure is one
  ## that builds only where a warm cabal store happens to exist.
  let path = hackageVendorManifestPath(projectRoot)
  if not fileExists(extendedPath(path)):
    raise newException(HackageClosureError,
      "from-source-cabal: no " & HackageVendorManifestName & " beside the " &
      "recipe at " & projectRoot & ". The Hackage dependency closure has " &
      "to be pinned before the package can build offline; generate it " &
      "from a cabal plan.json (reprobuild-packages " &
      "tools/hackage_closure_manifest.nim).")
  let text =
    try:
      readFile(extendedPath(path))
    except CatchableError as err:
      raise newException(HackageClosureError,
        "from-source-cabal: cannot read " & path & ": " & err.msg)
  parseHackageVendorManifest(text)

proc emitHackageVendorAction*(projectRoot, packageName: string;
                              plan: openArray[HackageVendorEntry];
                              fetchActionId, fetchStamp: string):
                                BuildActionDef =
  ## The single action that materialises the repository and the private
  ## cabal configuration.
  let repoDir = hackageVendorRepoDir(projectRoot)
  let cacheDir = hackageVendorCacheDir(projectRoot)
  let cabalDir = hackageCabalDir(projectRoot)
  let stamp = hackageVendorStampPath(projectRoot)
  let manifest = hackageVendorManifestPath(projectRoot)
  createDir(extendedPath(hackageVendorRoot(projectRoot)))
  # SEC-866: the closure's values are checked when the edge is emitted;
  # the script checks them again as it reads the manifest.
  for entry in plan:
    validateFetchUrl(entry.url, "hackage url")
    validateDigestHex(entry.sha256, "hackage sha256")
    validateRelativePath(entry.fileName, "hackage file name")
    if '/' in entry.fileName or '\\' in entry.fileName:
      raise newException(FetchValueError,
        "hackage file name refused (not one path component): " &
        escape(entry.fileName))


  var script = "set -e; " & ShellFetchGuardPrelude
  # SEC-866: no symbolic link on any path this edge changes.
  script.appendNoLinkGuard(projectRoot,
    [cacheDir, repoDir, cabalDir, cabalDir / "config", stamp])
  script.add("mkdir -p " & shellQuotePath(cacheDir) & "; ")
  script.add("rm -rf " & shellQuotePath(repoDir) & "; ")
  script.add("mkdir -p " & shellQuotePath(repoDir) & " " & shellQuotePath(cabalDir) & "; ")
  # One whitespace-separated triple per line; the header and comments start
  # with `#`.
  script.add("while read -r repro_name repro_sha repro_url; do ")
  script.add("case \"$repro_name\" in ''|'#'*) continue;; esac; ")
  script.add("repro_url_ok \"$repro_url\" || repro_refuse \"hackage url\"; ")
  script.add("repro_sha256_ok \"$repro_sha\" || repro_refuse \"hackage sha256\"; ")
  script.add("repro_rel_ok \"$repro_name\" || repro_refuse \"hackage name\"; ")
  script.add("case \"$repro_name\" in */*) repro_refuse \"hackage name\";; esac; ")
  script.add("repro_cached=" & shellQuotePath(cacheDir) & "\"/$repro_name\"; ")
  # Known only at run time: checked before `[ -f ]` follows it, with the
  # copy's destination in the local repository (SEC-866).
  script.add(noLinkCheck(cacheDir, "\"$repro_cached\"") &
    noLinkCheck(cacheDir, "\"$repro_cached.part\"") &
    noLinkCheck(repoDir, shellQuotePath(repoDir) & "\"/$repro_name\""))
  # Verified before it is renamed into the cache, and on every run; a
  # mismatch deletes it (SEC-866).
  script.add("if [ -f \"$repro_cached\" ]; then " &
    "printf '%s  %s\\n' \"$repro_sha\" \"$repro_cached\" | " &
    "sha256sum -c --strict --status - || { rm -f \"$repro_cached\"; " &
    "repro_refuse \"cached archive failed its digest\"; }; else ")
  script.add("rm -f \"$repro_cached.part\"; ")
  script.add("curl -q -fsSL " & CurlFetchRetryArgs & " " & CurlFetchTransportArgs &
    " -o \"$repro_cached.part\" --url \"$repro_url\" || " &
    "{ rm -f \"$repro_cached.part\"; repro_refuse \"hackage download\"; }; ")
  script.add("printf '%s  %s\\n' \"$repro_sha\" \"$repro_cached.part\" | " &
    "sha256sum -c --strict --status - || { rm -f \"$repro_cached.part\"; " &
    "repro_refuse \"archive failed its digest\"; }; ")
  script.add("mv -f \"$repro_cached.part\" \"$repro_cached\"; fi; ")
  script.add("cp -f \"$repro_cached\" " & shellQuotePath(repoDir) & "\"/$repro_name\"; ")
  script.add("done < " & shellQuotePath(manifest) & "; ")
  # Written verbatim through `printf '%s'` (SEC-866).
  var configText = ""
  for line in hackageCabalConfig(repoDir).splitLines():
    if line.len > 0:
      configText.add(line & "\n")
  script.add("printf '%s' " & shellQuote(configText) & " > " &
    shellQuotePath(cabalDir / "config") & "; ")
  script.appendVerifiedFetchStamp(stamp)

  var inputs: seq[string] = @[manifest]
  if fetchStamp.len > 0:
    inputs.insert(fetchStamp, 0)
  buildAction(
    id = hackageVendorActionId(packageName),
    call = inlineExecCall(@["sh", "-c", script], projectRoot),
    deps = if fetchActionId.len > 0: @[fetchActionId] else: @[],
    inputs = inputs,
    outputs = @[stamp],
    pool = "fetch",
    cacheable = false,
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "hackage-vendor.repository",
    env = shellFetchRuntimeEnv(),
    networkEscapeHatch = shellFetchNetworkEscapeHatch(),
    stdlibFetchHatch = true,
    toolIdentityRefs = @["sh", "rm", "mkdir", "curl", "mv", "sha256sum",
      "printf", "cp"])
