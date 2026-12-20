## The vendored-closure acquisition step for from-source Rust recipes.
##
## Sibling of `shell_fetch`, and here for the same reason: two libraries
## above this one both need it and neither can see the other. The
## `from-source-cargo` CONVENTION (in `repro_standard_provider`) emits this
## action so its sentinel orders after a usable tree; the `cargo_package`
## CONSTRUCTOR (in `repro_dsl_stdlib`) emits it so the compile orders after
## the same stamp. Those two libraries are siblings, so the shared emitter
## has to sit below both.
##
## ## Why a second acquisition step exists at all
##
## The `.crate` tarball a recipe fetches contains the package and nothing
## else. `cargo build --offline` needs every transitive dependency already
## on disk, so a from-source Rust recipe that stops at the source fetch is a
## recipe that cannot build without the network — the property the whole
## from-source tier exists to have.
##
## ## Why a committed manifest rather than a lockfile read
##
## The closure could be derived from the `Cargo.lock` inside the fetched
## source, but not at emission time: graph emission happens before the fetch
## action has run, so at that point the lockfile does not exist. Deriving it
## later, at build time, would make the largest input to the build invisible
## to review and to the action fingerprint until the build was already
## running.
##
## So the recipe commits the closure beside itself, generated from an
## upstream lockfile by `repro_core/cargo_lock`. This emitter reads that file
## at emission time, which is what lets its content reach the action's
## fingerprint: move a pinned dependency and the action re-runs.
##
## ## Shape of the emitted action
##
## One action, not one per crate. A closure of three to five hundred crates
## would otherwise be as many graph nodes whose only purpose is to land files
## in one directory — and on Windows the argv that would carry them exceeds
## what `CreateProcess` accepts long before that. The script is a fixed loop
## over the manifest:
##
##   1. `curl` the crate into a cache path keyed by `<name>-<version>`,
##      skipping the download when it is already there;
##   2. verify it against the manifest's SHA-256, which came from the
##      lockfile and is the only thing the download is checked against;
##   3. unpack it into `<vendor>/<name>-<version>` — the directory name cargo
##      expects, and also the top-level directory inside the `.crate`
##      tarball, so no strip is needed;
##   4. write the `.cargo-checksum.json` cargo requires beside it.
##
## Then the `.cargo/config.toml` that redirects both crates.io spellings to
## the vendored directory, and the stamp.
##
## The loop reads the manifest from disk rather than carrying it in the
## script, so the script stays a few hundred bytes whatever the closure's
## size.
##
## Like `shell_fetch`'s consumers, the action is non-cacheable: it reaches
## the network and has no monitorable file-dependency evidence. Its stamp is
## what short-circuits the work on a second run.

import std/[os, sequtils, strutils]

import repro_core/cargo_lock
import repro_core/paths
import repro_project_dsl

export cargo_lock

# Imported by CONSUMERS rather than re-exported from ``repro_project_dsl``
# itself. The emitter returns a ``BuildActionDef`` and calls
# ``buildAction`` / ``inlineExecCall``, so it sits above the DSL's own type
# and runtime modules; pulling it into the package module would make the
# package module depend on something that depends on the package module.

proc cargoVendorActionId*(packageName: string): string =
  ## Stable per-package action id, so a constructor and a convention that
  ## both emit this step name the SAME action and the engine coalesces them
  ## instead of running the closure twice.
  var sanitized = ""
  for ch in packageName:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}:
      sanitized.add(ch)
    else:
      sanitized.add('_')
  if sanitized.len == 0:
    sanitized = "x"
  "cargo-vendor-" & sanitized

proc readVendorManifest*(projectRoot: string): seq[VendorEntry] =
  ## Read and validate the committed manifest.
  ##
  ## Raises when it is absent or malformed rather than emitting an action
  ## that would fail later: a from-source Rust recipe without a pinned
  ## closure is not a recipe that builds offline, and saying so at emission
  ## time names the file that is missing.
  let path = cargoVendorManifestPath(projectRoot)
  if not fileExists(extendedPath(path)):
    raise newException(CargoLockError,
      "from-source-cargo: no " & CargoVendorManifestName & " beside the " &
      "recipe at " & projectRoot & ". The dependency closure has to be " &
      "pinned before the package can build offline; generate it from the " &
      "upstream Cargo.lock.")
  let text =
    try:
      readFile(extendedPath(path))
    except CatchableError as err:
      raise newException(CargoLockError,
        "from-source-cargo: cannot read " & path & ": " & err.msg)
  parseVendorManifest(text)

const CargoPruneCheck* = """set -eu; repro_root=$1; shift; case "$repro_root" in /?*) ;; *) echo "repro: refused: no crate directory to prune below" >&2; exit 1;; esac; for repro_p do repro_d=${repro_p%/*}; repro_c=$(cd -P -- "$repro_d" && pwd -P && printf x) || { echo "repro: refused: cannot resolve $repro_d" >&2; exit 1; }; repro_c=${repro_c%?x}; case "$repro_c" in "$repro_root"/*) ;; *) echo "repro: refused: $repro_d is not strictly below the crate's vendor directory" >&2; exit 1;; esac; done"""
  ## The inner script of SEC-975's first pass. It refuses to run without an
  ## absolute crate directory. Then every candidate's directory,
  ## taken from the argument itself (never from command output, so a name's
  ## trailing newline stays), canonicalised and required to lie strictly
  ## below the crate's canonical vendor directory.

const CargoPruneRemove* = """set -eu; repro_root=$1; shift; case "$repro_root" in /?*) ;; *) echo "repro: refused: no crate directory to prune below" >&2; exit 1;; esac; for repro_p do repro_d=${repro_p%/*}; [ -d "$repro_d" ] || [ -L "$repro_d" ] || continue; repro_c=$(cd -P -- "$repro_d" && pwd -P && printf x) || { echo "repro: refused: cannot resolve $repro_d" >&2; exit 1; }; repro_c=${repro_c%?x}; case "$repro_c" in "$repro_root"/*) rm -rf -- "$repro_c";; *) echo "repro: refused: $repro_d is not strictly below the crate's vendor directory" >&2; exit 1;; esac; done"""
  ## The second pass: the same check again, then the removal of the
  ## canonical path. A candidate whose directory is already gone was inside
  ## one this pass removed (the first pass checked it), so it is skipped.

proc cargoNestedPruneScript*(crateDirWord: string): string =
  ## Removes a vendored git crate's nested sub-projects (SEC-975).
  ## `crateDirWord` is the crate's vendor directory as one shell word. Each
  ## path reaches the check as one argument (`find -exec ... {} +`), never
  ## as a line. A link anywhere in the crate, or a candidate that does not
  ## resolve strictly below the crate's directory, fails the edge in the
  ## first pass, before anything is removed.
  result = "repro_vd=" & crateDirWord & "; "
  result.add("if [ -n \"$(find \"$repro_vd\" -type l -print -quit)\" ]; then " &
    "echo \"repro: refused: a symbolic link in the vendored crate $repro_vd\" >&2; " &
    "exit 1; fi; ")
  result.add("repro_vdc=$(cd -P -- \"$repro_vd\" && pwd -P && printf x); " &
    "repro_vdc=${repro_vdc%?x}; ")
  result.add("find \"$repro_vd\" -mindepth 2 -depth -name Cargo.toml -exec sh -c " &
    shellQuote(CargoPruneCheck) & " sh \"$repro_vdc\" {} +; ")
  result.add("find \"$repro_vd\" -mindepth 2 -depth -name Cargo.toml -exec sh -c " &
    shellQuote(CargoPruneRemove) & " sh \"$repro_vdc\" {} +; ")

proc emitCargoVendorAction*(projectRoot, packageName: string;
                            plan: openArray[VendorEntry];
                            fetchActionId, fetchStamp: string):
                              BuildActionDef =
  ## The single action that materialises the vendored closure.
  ##
  ## Depends on the source fetch: `.cargo/config.toml` is written into the
  ## extracted tree, which does not exist until the source is unpacked.
  let vendorDir = cargoVendorDir(projectRoot)
  let cacheDir = cargoVendorCacheDir(projectRoot)
  let stamp = cargoVendorStampPath(projectRoot)
  let manifest = cargoVendorManifestPath(projectRoot)
  let overridesDir = cargoVendorOverridesDir(projectRoot)
  let configDir = cargoConfigDir(projectRoot)
  createDir(extendedPath(cargoVendorRoot(projectRoot)))
  # `plan` is the manifest's content, read at emission (`readVendorManifest`),
  # and the `.cargo/config.toml` below is baked from it: one
  # `[source."git+…"]` block per git source. So the manifest is an input of
  # the graph evaluation, not only of this action. Unreported, a manifest
  # edit that adds or re-pins a git source reused the cached graph and wrote
  # the OLD config, and cargo went to the network for the new source.
  # Reported here rather than in `readVendorManifest` because the convention
  # reads the manifest before its fragment's input registry is reset; this
  # call runs inside the evaluation on both the constructor and convention
  # paths.
  providerFileInput(manifest)


  # ``sh`` is emitted as a bare token, not as an absolute path found here.
  # Tool resolution belongs to the engine, which satisfies the
  # ``toolIdentityRefs`` below from the store, from the cache, or from a
  # source build. Resolving it at emission time would make the action's
  # argv depend on the PATH of whichever process happened to expand the
  # graph, and would refuse to emit at all on a host that has not yet
  # realized its shell — which is precisely the host this tier exists to
  # serve.
  discard plan.len

  # A literal tab, bound once. Written inline it would be a raw tab in the
  # emitted script where no reader could see it, and `IFS` is the one place
  # in this loop where the difference between a tab and a space decides
  # whether every field parses.
  let tab = "\t"
  # SEC-866: the closure's values are checked when the edge is emitted;
  # the script checks them again as it reads the manifest.
  for entry in plan:
    # A git entry is marked by `gitSource` and carries its URL and commit in
    # `gitUrl` / `gitCommit` (repro_core/cargo_lock); `url` is a crate's.
    if entry.gitSource.len > 0:
      # Pinned by its commit id alone, with no content digest: https only.
      validateHttpsUrl(entry.gitUrl, "cargo git source url")
      if not entry.gitCommit.isFullObjectId:
        raise newException(FetchValueError,
          "cargo git source refused (no full commit id): " &
          escape(entry.gitSource & "#" & entry.gitCommit))
      if entry.gitSubdir.len > 0 and entry.gitSubdir != ".":
        validateRelativePath(entry.gitSubdir, "cargo git subdirectory")
    elif entry.url.len > 0:
      validateFetchUrl(entry.url, "crate url")
    if entry.sha256.len > 0: validateDigestHex(entry.sha256, "crate sha256")
    if entry.directoryName.len > 0:
      validateRelativePath(entry.directoryName, "crate directory")
  let forceLocal = when defined(windows): "--force-local " else: ""

  var script = "set -e; " & ShellFetchGuardPrelude
  # SEC-866: no symbolic link on any path this edge changes.
  script.appendNoLinkGuard(projectRoot,
    [cacheDir, vendorDir, configDir, configDir / "config.toml", stamp])
  script.add("mkdir -p " & shellQuotePath(cacheDir) & "; ")
  # Rebuilt from scratch: a stale crate directory left by a previous closure
  # would still satisfy cargo, and the build would succeed against a
  # dependency the manifest no longer names.
  script.add("rm -rf " & shellQuotePath(vendorDir) & "; ")
  script.add("mkdir -p " & shellQuotePath(vendorDir) & "; ")
  # Four fields are read, not three: a crates.io line fills the first three
  # and leaves the fourth empty, and a git line uses all four with a leading
  # ``git`` marker in the first. Branching on that marker keeps the two
  # kinds in one loop over one manifest.
  script.add("while IFS=\"" & tab & "\" read -r repro_a repro_b repro_c " &
    "repro_d; do ")
  script.add("case \"$repro_a\" in ''|'#'*) continue;; esac; ")
  script.add("if [ \"$repro_a\" = git ]; then ")
  # git line: repro_b=<full lockfile source>, repro_c=<subdir>, repro_d=<dir>.
  # The commit is the fragment after '#'; the URL is between 'git+' and the
  # first '?' (or the '#' when there is no qualifier). The clone is cached by
  # commit — an immutable content address — so several crates from one repo
  # clone it once, and a re-run reuses it.
  script.add("repro_commit=\"${repro_b##*#}\"; ")
  script.add("repro_srckey=\"${repro_b%#*}\"; ")
  script.add("repro_giturl=\"${repro_srckey#git+}\"; ")
  script.add("repro_giturl=\"${repro_giturl%%\\?*}\"; ")
  # SEC-866: every manifest value is checked before use; git runs with
  # the fetch environment (http(s) only, none of the operator's
  # configuration or identity) and takes the URL after `--`.
  script.add("repro_oid_ok \"$repro_commit\" || repro_refuse \"git commit\"; ")
  script.add("repro_https_ok \"$repro_giturl\" || repro_refuse \"git url (https only)\"; ")
  script.add("[ \"$repro_c\" = . ] || repro_rel_ok \"$repro_c\" || " &
    "repro_refuse \"git subdir\"; ")
  script.add("repro_rel_ok \"$repro_d\" || repro_refuse \"crate dir\"; ")
  script.add("repro_gitco=" & shellQuotePath(cacheDir) & "\"/git-$repro_commit\"; ")
  # Paths known only at run time are checked before `[ -d ]` follows them
  # (SEC-866): the cached clone, its temporary name, and the crate's
  # directory in the vendor tree.
  script.add(noLinkCheck(cacheDir, "\"$repro_gitco\"") &
    noLinkCheck(cacheDir, "\"$repro_gitco.part\"") &
    noLinkCheck(vendorDir, shellQuotePath(vendorDir) & "\"/$repro_d\""))
  script.add("if [ ! -d \"$repro_gitco\" ]; then ")
  script.add("rm -rf \"$repro_gitco.part\"; ")
  script.add("env " & GitFetchEnv & " git clone -q --no-checkout -- " &
    "\"$repro_giturl\" \"$repro_gitco.part\"; ")
  script.add("env " & GitFetchEnv & " git -C \"$repro_gitco.part\" " &
    "checkout -q \"$repro_commit\"; ")
  script.add("rm -rf \"$repro_gitco.part/.git\"; ")
  script.add("mv -f \"$repro_gitco.part\" \"$repro_gitco\"; fi; ")
  # Copy the crate subtree out. A '.' subdir is the whole repo (a
  # single-crate repo); anything else is a crate nested in the tree. Either
  # way it lands at ``<vendor>/<name>-<version>``.
  script.add("rm -rf " & shellQuotePath(vendorDir) & "\"/$repro_d\"; ")
  script.add("cp -R \"$repro_gitco/$repro_c\" " & shellQuotePath(vendorDir) & "\"/$repro_d\"; ")
  # A vendored crate is ONE package: exactly one Cargo.toml, at its root.
  # A git subtree carries the crate's own sub-projects too — `examples/*`,
  # `fuzz/`, `benches/` each with their own Cargo.toml — and cargo, reading
  # the vendor directory, tries to parse every one of them. Those
  # sub-manifests routinely inherit fields from the repo's workspace
  # (`something.workspace = true`), which is absent once the crate is
  # vendored standalone, so cargo rejects the whole source and falls back
  # to the network. `cargo vendor` includes only the crate's own packaged
  # files; this removes every nested-Cargo.toml directory to the same end,
  # deepest paths first so a nested sub-project inside a sub-project also
  # goes. (A crates.io `.crate` is already packaged, so this is the git
  # path only.)
  script.add(cargoNestedPruneScript(shellQuotePath(vendorDir) & "\"/$repro_d\""))
  # A committed de-inherited manifest, if this git crate is a workspace
  # member. Its `workspace = true` fields cannot resolve once the crate is
  # vendored standalone — the workspace root is gone — so the generator
  # inlined them from that root and committed the result. Overwrite the
  # crate's own Cargo.toml with it. Absent for a crate that inherits
  # nothing, which is why this is a conditional copy rather than a required
  # one.
  # Each file written into the extracted tree is checked first: a crate
  # directory that came out of the checkout is not trusted to be real
  # (SEC-866).
  script.add("if [ -f " & shellQuotePath(overridesDir) & "\"/$repro_d/Cargo.toml\" ]; " &
    "then " & noLinkCheck(vendorDir, shellQuotePath(vendorDir) &
      "\"/$repro_d/Cargo.toml\"") &
    "cp -f " & shellQuotePath(overridesDir) & "\"/$repro_d/Cargo.toml\" " &
    shellQuotePath(vendorDir) & "\"/$repro_d/Cargo.toml\"; fi; ")
  script.add(noLinkCheck(vendorDir, shellQuotePath(vendorDir) &
    "\"/$repro_d/.cargo-checksum.json\""))
  script.add("printf '{\"files\":{},\"package\":null}' > " &
    shellQuotePath(vendorDir) & "\"/$repro_d/.cargo-checksum.json\"; ")
  script.add("continue; fi; ")
  # crates.io line: repro_a=url, repro_b=sha256, repro_c=<name-version>.
  script.add("repro_url_ok \"$repro_a\" || repro_refuse \"crate url\"; ")
  script.add("repro_sha256_ok \"$repro_b\" || repro_refuse \"crate sha256\"; ")
  script.add("repro_rel_ok \"$repro_c\" || repro_refuse \"crate name\"; ")
  script.add("repro_crate=" & shellQuotePath(cacheDir) & "\"/$repro_c.crate\"; ")
  script.add(noLinkCheck(cacheDir, "\"$repro_crate\"") &
    noLinkCheck(cacheDir, "\"$repro_crate.part\""))
  # Verified on every run, not only after a download: a cache entry
  # corrupted in place is exactly what this check exists to catch. A
  # download is verified BEFORE it is renamed into the cache, and a
  # mismatch deletes it (SEC-866).
  script.add("if [ -f \"$repro_crate\" ]; then " &
    "printf '%s  %s\\n' \"$repro_b\" \"$repro_crate\" | " &
    "sha256sum -c --strict --status - || { rm -f \"$repro_crate\"; " &
    "repro_refuse \"cached crate failed its digest\"; }; else ")
  script.add("rm -f \"$repro_crate.part\"; ")
  script.add("curl -q -fsSL " & CurlFetchRetryArgs & " " & CurlFetchTransportArgs &
    " -o \"$repro_crate.part\" --url \"$repro_a\" || " &
    "{ rm -f \"$repro_crate.part\"; repro_refuse \"crate download\"; }; ")
  script.add("printf '%s  %s\\n' \"$repro_b\" \"$repro_crate.part\" | " &
    "sha256sum -c --strict --status - || { rm -f \"$repro_crate.part\"; " &
    "repro_refuse \"crate failed its digest\"; }; ")
  script.add("mv -f \"$repro_crate.part\" \"$repro_crate\"; fi; ")
  script.add("tar " & forceLocal & "-xf \"$repro_crate\" -C " & shellQuotePath(vendorDir) & "; ")
  script.add(noLinkCheck(vendorDir, shellQuotePath(vendorDir) &
    "\"/$repro_c/.cargo-checksum.json\""))
  script.add("printf '{\"files\":{},\"package\":\"%s\"}' \"$repro_b\" > " &
    shellQuotePath(vendorDir) & "\"/$repro_c/.cargo-checksum.json\"; ")
  script.add("done < " & shellQuotePath(manifest) & "; ")
  script.add("mkdir -p " & shellQuotePath(configDir) & "; ")
  # Written verbatim: one single-quoted word through `printf '%s'`, so no
  # backslash in it is interpreted (SEC-866).
  var configText = ""
  for line in cargoVendorConfig(vendorDir, plan).splitLines():
    configText.add(line & "\n")
  script.add("printf '%s' " & shellQuote(configText) & " > " &
    shellQuotePath(configDir / "config.toml") & "; ")
  script.appendVerifiedFetchStamp(stamp)

  var inputs: seq[string] = @[manifest]
  if fetchStamp.len > 0:
    inputs.insert(fetchStamp, 0)
  buildAction(
    id = cargoVendorActionId(packageName),
    call = inlineExecCall(@["sh", "-c", script], projectRoot),
    deps = if fetchActionId.len > 0: @[fetchActionId] else: @[],
    inputs = inputs,
    outputs = @[stamp],
    pool = "fetch",
    cacheable = false,
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "cargo-vendor.crates-io",
    env = shellFetchRuntimeEnv(),
    networkEscapeHatch = shellFetchNetworkEscapeHatch(
      cargoGit = plan.anyIt(it.gitSource.len > 0)),
    stdlibFetchHatch = true,
    toolIdentityRefs = @["sh", "rm", "mkdir", "curl", "mv", "tar", "gzip",
      "sha256sum", "printf", "git", "env", "cp", "find", "dirname"])
