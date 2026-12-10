# Mutation register — `repro_standard_provider`

**What is under test.** The public behaviour of the standard provider's
convention library, measured where it is smallest and most shared: the
convention registry (`convention.nim`), the `uses:` hint scan
(`project_intro.nim`), the Mode B crude fallback (`crude.nim`), the emit
cache (`conventions/emit_cache.nim`), the Cargo `[workspace]` reader
(`conventions/cargo_workspace_toml.nim`) and Go's embed resolution
(`conventions/go_embed.nim`). Each claim a leg below checks is one the
module's own doc comments make; no leg is about how a result is computed.

**Result.** 52 mutants. Before the tests this register adds: **18 killed,
34 survived** (34.6 %). After: **50 killed, 2 survived** (96.2 %); both
survivors are equivalent (one only on this host; see the table), so every
non-equivalent mutant is killed.

**How to re-measure one leg.** From the repository root, inside
`nix develop`:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, which must find the
# text exactly once; not a regex)
nim c -d:reproProviderMode --out:/tmp/leg-bin libs/repro_standard_provider/tests/<binary>.nim
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restoration is **by file copy against a hash recorded first**, never by
re-editing. In the tables, `⏎` is a newline, and every `replace` text starts
at the indentation it has in the source (a Markdown renderer may trim the
leading spaces of a code span; the source does not). A leg ran its
section's binaries in the order listed and stopped at the first one that
went red; a leg that survived ran all of them. The after column names the
cases that went red, in the section's first binary unless it names
another. `test_project_intro_uses_hint` and
`test_cargo_workspace_toml` are added by this change, so the **before** pass
of the P and W legs ran only the binaries after them.

All legs were measured on **2026-12-10**: the before pass against `agents`
at `2075be954`, the after pass (all 52 legs again, not only the survivors)
against the three test commits this register describes, ending at
`ea0986b`. The measured trees are identified by their `libs/` tree, which
holds every source and test a leg touches or runs: `133c7a36` before (the
same at `721b015`, the commit those three sit on) and `2521aba1` after
(`git rev-parse ea0986b:libs`). Every leg restored to its recorded hash.

The binaries need the sibling checkouts `config.nims` names, the `reprobuild-examples` checkout for their fixtures, and
`build/lib/librepro_monitor_shim.so` (built as `scripts/run_tests.sh`
builds it) for the emit-cache and Go cases that drive a real toolchain.
With `cargo` resolved through a rustup proxy the Rust convention binaries
fail before any case runs, so the measurement put the toolchain's own
`bin/` first on `PATH`.

---

## The legs

### `convention.nim` — the registry

**target** `libs/repro_standard_provider/src/repro_standard_provider/convention.nim`

**binaries, in order:** `test_convention_registry_dispatch`

| leg | replace | with | before (`2075be954`) | after (`ea0986b`): red case |
|---|---|---|---|---|
| R1 | `  for convention in reg.conventions:⏎    if convention.recognize == nil:` | `  for i in countdown(reg.conventions.high, 0):⏎    let convention = reg.conventions[i]⏎    if convention.recognize == nil:` | survived | `of two matching conventions the one registered first wins` |
| R2 | `    if convention.recognize == nil:⏎      continue` | `    if convention.recognize == nil:⏎      return none(LanguageConvention)` | survived | `a convention without a recognize proc is passed over, not fatal` |
| R3 | `  reg.conventions.add(convention)` | `  discard convention` | killed (`test_convention_registry_dispatch`) | `first matching convention wins and emitFragment runs`; `non-matching convention is skipped in favour of the next match`; `addDefaultConvention populates the module-level registry`; `of two matching conventions the one registered first wins`; `a convention without a recognize proc is passed over, not fatal` |
| R4 | `else: "rcsD"` | `else: "rcs"` | survived | **host-equivalent**: see "Equivalent mutants" (binaries: `test_c_cpp_make_convention`, `test_ada_direct_convention`, `test_pascal_direct_convention`) |
| R5 | `  registerConvention(defaultConventionRegistry, convention)` | `  discard convention` | killed (`test_convention_registry_dispatch`) | `addDefaultConvention populates the module-level registry` |

### `project_intro.nim` — `readUsesHint`

**target** `libs/repro_standard_provider/src/repro_standard_provider/project_intro.nim`

**binaries, in order:** `test_project_intro_uses_hint`, `test_convention_registry_dispatch`, `test_project_file_alias`

| leg | replace | with | before (`2075be954`) | after (`ea0986b`): red case |
|---|---|---|---|---|
| P1 | `  if idx < 0: line⏎  else: line[0 ..< idx]` | `  if true: line⏎  else: line[0 ..< idx]` | survived | `inline identifier, with its trailing comment dropped` |
| P2 | `  if trimmed.startsWith("["):⏎    trimmed = trimmed[1 .. ^1]` | `  if false:⏎    trimmed = trimmed[1 .. ^1]` | survived | `inline list in brackets` |
| P3 | `      if payload.len == 0:⏎        inBlock = true` | `      if payload.len == 0:⏎        inBlock = false` | survived | `block form: a bare uses: line opens a block of indented entries`; `a blank line ends the block`; `an unindented line ends the block` |
| P4 | `        inBlock = false⏎      continue` | `        discard⏎      continue` | survived | `a blank line ends the block` |
| P5 | `      if not leadingSpace:⏎        inBlock = false` | `      if false:⏎        inBlock = false` | survived | `an unindented line ends the block` |
| P6 | `  for raw in trimmed.split({',', ' ', '\t'}):` | `  for raw in trimmed.split({','}):` | survived | `whitespace separates entries as a comma does` |
| P7 | `      let payload = stripped[5 .. ^1].strip()` | `      let payload = stripped[4 .. ^1].strip()` | survived | `inline identifier, with its trailing comment dropped`; `inline list in brackets`; `whitespace separates entries as a comma does`; `block form: a bare uses: line opens a block of indented entries`; `a blank line ends the block`; `an unindented line ends the block`; `the canonical repro.nim is read as the legacy name is` |

### `crude.nim` — the Mode B fallback

**target** `libs/repro_standard_provider/src/repro_standard_provider/crude.nim`

**binaries, in order:** `test_crude_fallback`, `test_rust_convention_mode_b_workspace_build`, `test_rust_convention_mode_b_test_target`, `test_python_convention`

| leg | replace | with | before (`2075be954`) | after (`ea0986b`): red case |
|---|---|---|---|---|
| C1 | `  rel[segment.len] == '/'` | `  true` | survived | `an excluded directory prunes itself, not a sibling sharing its prefix` |
| C2 | `    if normDir.len == 0:⏎      continue` | `    if normDir.len == 0:⏎      return true` | survived | `an empty output-dir entry prunes nothing` |
| C3 | `(pattern[j] == '?' or pattern[j] == name[i])` | `(pattern[j] == name[i])` | survived | `glob forms: basename, ?, path with /, and a leading **/` |
| C4 | `  if patterns.len == 0:⏎    return true` | `  if patterns.len == 0:⏎    return false` | survived | `an empty glob list means every file` |
| C5 | `    if pattern.startsWith("**/"):⏎      pattern = pattern[3 .. ^1]` | `    if false:⏎      pattern = pattern[3 .. ^1]` | survived | `glob forms: basename, ?, path with /, and a leading **/` |
| C6 | `      if fnmatchSimple(rel, pattern):` | `      if fnmatchSimple(rel.extractFilename, pattern):` | survived | `glob forms: basename, ?, path with /, and a leading **/` |
| C7 | `  for outDir in outputDirs:⏎    excludes.add(outDir)` | `  for outDir in outputDirs:⏎    discard outDir` | survived | `an excluded directory prunes itself, not a sibling sharing its prefix`; `outputs are anchored at the root; tool caches are pruned, not declared` |
| C8 | `  result.sort(system.cmp[string])` | `  discard` | survived | `an excluded directory prunes itself, not a sibling sharing its prefix`; `inputs come back sorted, whatever order the walk yields` |
| C9 | `{'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}` | `{'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_'}` | survived | `action ids keep - _ . and replace anything else` |
| C10 | `    sanitized = "package"` | `    sanitized = ""` | survived | `action ids keep - _ . and replace anything else` |
| C11 | `    if testArgvSeq.len > 0 and testStampPath.len == 0:` | `    if false:` | survived | `a test command without a stamp path is refused` |
| C12 | `    if nativeBuildArgv.len == 0:` | `    if false:` | survived | `an empty native build command is refused` |
| C13 | `        if isAbsolute(o):` | `        if not isAbsolute(o):` | killed (`test_python_convention`) | `outputs are anchored at the root; tool caches are pruned, not declared` |
| C14 | `      @outputDirs & @toolCacheDirs, inputGlob)` | `      @outputDirs, inputGlob)` | survived | `outputs are anchored at the root; tool caches are pruned, not declared` |
| C15 | `      if testArgvSeq.len > 0:⏎        registerCrudeTestTarget` | `      if false:⏎        registerCrudeTestTarget` | killed (`test_rust_convention_mode_b_test_target`) | `a test command becomes a run action after the build, and its stamp` |
| C16 | `    "node_modules",⏎` | *(deleted)* | survived | `an excluded directory prunes itself, not a sibling sharing its prefix` |
| C17 | `    deps = deps,⏎` | *(deleted)* | killed (`test_rust_convention_mode_b_test_target`) | `a test command becomes a run action after the build, and its stamp` |

### `conventions/emit_cache.nim`

**target** `libs/repro_standard_provider/src/repro_standard_provider/conventions/emit_cache.nim`

**binaries, in order:** `test_emit_cache_m18`, `test_emit_cache_m29`, `test_rust_convention_emit_cache_inputs`

| leg | replace | with | before (`2075be954`) | after (`ea0986b`): red case |
|---|---|---|---|---|
| E1 | `    if exitCode == 0 and output.len > 0:` | `    if output.len > 0:` | killed (`test_emit_cache_m29`) | `test_emit_cache_m29`: `missing tool returns the sentinel` |
| E2 | `    result.add(arg)⏎    result.add('\0')` | `    discard arg` | survived | `test_emit_cache_m29`: `the probe cache keeps one slot per (tool, args), not per tool` |
| E3 | `  toolVersionCache[key] = captured` | `  discard key` | killed (`test_emit_cache_m29`) | `test_emit_cache_m29`: `version change invalidates the cache` |
| E4 | `      removeFile(extendedPath(path))` | `      discard path` | survived | `removeEmitCacheFingerprint leaves no sidecar and says so` |
| E5 | `  for output in requiredOutputs:⏎    if not fileExists(extendedPath(output)):⏎      return false` | `  for output in requiredOutputs:⏎    discard output` | killed (`test_emit_cache_m18`) | `emitCacheIsUsable round-trip` |
| E6 | `  fileEntries.sort(proc(a, b: tuple[path: string; digest: string]): int =⏎    cmp(a.path, b.path))` | `  discard` | killed (`test_emit_cache_m18`) | `fingerprint stable across file-set reordering` |
| E7 | `  if cached.len == 0 or cached != currentFingerprint:` | `  if cached != currentFingerprint:` | survived | **equivalent**: see "Equivalent mutants" |
| E8 | `      fileEntries.add((path: key, digest: fileContentDigest(input.value)))` | `      fileEntries.add((path: key, digest: ""))` | killed (`test_emit_cache_m18`) | `fingerprint sensitive to file-content change` |
| E9 | `    writeFile(extendedPath(path), fingerprint)` | `    discard fingerprint` | killed (`test_emit_cache_m18`) | `emitCacheIsUsable round-trip`; `removeEmitCacheFingerprint leaves no sidecar and says so`; `second emit re-uses cached nimcache manifest without re-running nim c` |
| E10 | `"tool-version:" & extractFilename(toolExe)` | `"tool-version:" & toolExe` | survived | `test_emit_cache_m29`: `the version label names the tool by basename, not by its path` |

### `conventions/cargo_workspace_toml.nim`

**target** `libs/repro_standard_provider/src/repro_standard_provider/conventions/cargo_workspace_toml.nim`

**binaries, in order:** `test_cargo_workspace_toml`, `test_rust_convention_emit_cache_inputs`, `test_rust_convention_mode_b_workspace_build`

| leg | replace | with | before (`2075be954`) | after (`ea0986b`): red case |
|---|---|---|---|---|
| W1 | `  if members.kind != TomlKind.Array:⏎    return CargoWorkspaceMembers(ok: false, hasWorkspace: true)` | `  if members.kind != TomlKind.Array:⏎    return CargoWorkspaceMembers(ok: true, hasWorkspace: true)` | survived | `members that is not an array is refused` |
| W2 | `    if member.isNil or member.kind != TomlKind.String:⏎      return CargoWorkspaceMembers(ok: false, hasWorkspace: true)` | `    if member.isNil or member.kind != TomlKind.String:⏎      continue` | survived | `a member that is not a string is refused` |
| W3 | `is no table Cargo accepts.⏎    return CargoWorkspaceMembers(ok: false, hasWorkspace: true)` | `is no table Cargo accepts.⏎    return CargoWorkspaceMembers(ok: true, hasWorkspace: true)` | survived | `a workspace key that is not a table is refused` |
| W4 | `    return CargoWorkspaceMembers(ok: true, hasWorkspace: false)` | `    return CargoWorkspaceMembers(ok: true, hasWorkspace: true)` | survived | `a package manifest has no workspace` |
| W5 | `    return CargoWorkspaceMembers(ok: false)⏎` | `    return CargoWorkspaceMembers(ok: true)⏎` | survived | `a manifest that is not TOML is refused` |

### `conventions/go_embed.nim`

**target** `libs/repro_standard_provider/src/repro_standard_provider/conventions/go_embed.nim`

**binaries, in order:** `test_go_convention`

| leg | replace | with | before (`2075be954`) | after (`ea0986b`): red case |
|---|---|---|---|---|
| G1 | `        return '/' notin name` | `        return true` | killed (`test_go_convention`) | `goPathMatch agrees with Go's path.Match test table` |
| G2 | `          if element in VcsDirNames:⏎            ok = false` | `          if false:⏎            ok = false` | killed (`test_go_convention`) | `embedFilesOfPattern applies cmd/go's directory-walk exclusions` |
| G3 | `    all = true` | `    all = false` | killed (`test_go_convention`) | `embedFilesOfPattern applies cmd/go's directory-walk exclusions`; `emitFragment: embedcfg matches the document go build -n writes` |
| G4 | `    if files.len == 0:` | `    if false:` | killed (`test_go_convention`) | `renderEmbedcfg refuses a pattern that matches none of EmbedFiles` |
| G5 | `  if globParts.len != pathParts.len:` | `  if globParts.len > pathParts.len:` | killed (`test_go_convention`) | `embedFilesOfPattern applies cmd/go's directory-walk exclusions`; `emitFragment: embedcfg matches the document go build -n writes` |
| G6 | `  sortedPatterns.sort(system.cmp[string])` | `  discard` | survived | `renderEmbedcfg is byte-stable whatever order the patterns come in` |
| G7 | `        if s[0] == '/':⏎          failed = true` | `        if false:⏎          failed = true` | killed (`test_go_convention`) | `goPathMatch agrees with Go's path.Match test table` |
| G8 | `      if matched == negated:` | `      if matched != negated:` | killed (`test_go_convention`) | `goPathMatch agrees with Go's path.Match test table` |

---

## Equivalent mutants

* **E7** — `emitCacheIsUsable` without its `cached.len == 0` test. A missing
  or unreadable sidecar reads as `""`, and no fingerprint the module computes
  is empty, so `cached != currentFingerprint` already makes it a miss. Only a
  caller passing an empty fingerprint of its own could tell the two apart;
  the one convention whose key can be empty (Rust, when its inputs are not
  usable) checks `fingerprint.len > 0` before it calls.
* **R4** — `DeterministicArModifiers` without `D`. Its documented effect is
  that an archive is a function of its members' bytes and names alone. The
  existing convention tests compare the emitted `ar` argv against the
  constant itself, so they cannot see the constant change; a behaviour test
  would archive the same member twice with different timestamps and compare
  bytes. On this host that test passes with the mutant too: every `ar`
  present (GNU Binutils 2.42 from the base system, 2.46 from the dev shell,
  and the clang wrapper's) was built with deterministic archives as its
  default, which the comment on the constant says the engine-provisioned
  toolchain is not. The leg stays open until it can be run against such an
  `ar`.

## A defect the pass found (not fixed here)

`readCargoWorkspaceMembers` documents `ok = false` "when the manifest cannot
be read". For a manifest path that does not exist it raises a `Defect`
instead. `readCargoManifestToml` calls
`Toml.decode(readFile(extendedPath(manifestPath)), TomlValueRef)`, and
`decode` is a template that expands its `input` argument inside
`tomlDecodeImpl`'s `try: … except IOError: raise (ref Defect)()` (that arm
exists because a memory input cannot raise `IOError`). So `readFile`'s
`IOError` is turned into a `Defect`, which the caller's
`except CatchableError` does not catch. The case that shows it — a
nonexistent `Cargo.toml` must read as `not ok` — is left out of
`test_cargo_workspace_toml.nim` because it cannot be committed green; reading
the file before `decode` is the fix.
