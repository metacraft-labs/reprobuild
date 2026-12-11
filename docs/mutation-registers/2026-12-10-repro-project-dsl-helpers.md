# Mutation register — `repro_project_dsl` helper surface (2026-12-10)

**What is under test.** The `libs/repro_project_dsl` procedures that state a
rule in their doc comments and can be checked without compiling a recipe:
version ordering and the skew record (`engine_recipe_skew`), the completion
producer (`completion_files`), selector module names (`selector_names`), the
fetch shell fragments (`shell_fetch`), the source cache identity
(`source_cache_identity`), the target triple mapping (`target_platform`), the
canonical work key and env passthrough registration (`runtime_core`), the
gitlink path and pinned sibling name rules (`types`), and the install mirror's
target root (`install_mirror_resolver`).

**Why this file exists in the repository.** A mutation summary is a claim
about what a suite can detect. Every leg below can be re-measured from this
file alone: the target file, the exact text replaced, the replacement, the test
source that must go red, and the case that goes red.

**How to re-measure one leg.** From the repository root, in the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (a literal string replace, not a regex)
nim c --out:/tmp/leg-bin <test source>                  # add -d:<define> where repro_tests.nim lists one
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restoration is **by file copy against a hash recorded first**, never by
re-editing. Every leg below was restored that way and the hash compared.

All targets are under `libs/repro_project_dsl/src/repro_project_dsl/`; all
test sources under `libs/repro_project_dsl/tests/`. In the replacement
columns `⏎` stands for a newline followed by the original indentation.

## Method and scope

A hand-rolled pass (the repository has no mutation tool): one replacement at a
time, each compiled against the test sources that reach the mutated procedure
(found by name over the module's tests), each test binary run under
`timeout 600`, the first red source ending the leg. A **killed** leg has a
failing case; a **stillborn** leg made a test source fail to compile; a
**survived** leg left every reached source green. Killed legs were not re-run
after the new cases were added: the cases that killed them are unchanged.

Measured on 2026-12-10 against `agents` at `2075be954` (before) and the same
tree plus the cases below (after). The reached test sources were green on the
unmutated tree both times.

## Result

| | mutants | killed | stillborn | survived | equivalent |
|---|---|---|---|---|---|
| before | 51 | 17 | 1 | 33 | — |
| after | 51 | 46 | 1 | 4 | 4 |

Kill rate (killed + stillborn over non-equivalent mutants): **18/47 (38%)
before, 47/47 (100%) after**; over all 51 mutants, 35% and 92%.

## Equivalent mutants

| id | target | replace | with | why it is equivalent |
|---|---|---|---|---|
| ERS5 | `engine_recipe_skew.nim` (`parseEngineRecipeSkew`) | `if eq <= 0:⏎continue⏎let value = line[eq + 1 .. ^1]` | `if eq < 0:⏎continue⏎let value = line[eq + 1 .. ^1]` | a line `=x` then has the empty key, which the `case` sends to `else: discard`, as `continue` did |
| CF3 | `completion_files.nim` (`writeCompletionFiles`) | `if entryList.len > 0 and fileExists(entryList):` | `if fileExists(entryList):` | `fileExists("")` is false, so the empty list path takes the default branch either way |
| SN3 | `selector_names.nim` (`selectorModuleName`) | `if ch.isUpperAscii() and previousWasWord and` | `if ch.isUpperAscii() and` | whenever `previousWasWord` is false the result is empty or ends in `_`, which the remaining guard already refuses |
| SF6 | `shell_fetch.nim` (`projectAnchorOf`) | `if i > 0: s[0 ..< i] else: ""` | `if i >= 0: s[0 ..< i] else: ""` | at `i == 0` the slice `s[0 ..< 0]` is the same `""` |

## Legs killed by the existing cases

| id | target | replace | with | red source: case |
|---|---|---|---|---|
| ERS1 | `engine_recipe_skew.nim` | `if core.startsWith("v"): core = core[1 .. ^1]` | `if false: core = core[1 .. ^1]` | `t_engine_recipe_skew.nim`: versions are ordered semantically |
| ERS4 | `engine_recipe_skew.nim` | `if not order.comparable or order.order <= 0:` | `if not order.comparable or order.order < 0:` | `t_engine_recipe_skew.nim`: only a newer reprobuild tree is a skew |
| ERS9 | `engine_recipe_skew.nim` | `if result.len == 0 and fileExists(root / ReprobuildNimbleFile):` | `if false:` | `t_engine_recipe_skew.nim`: a tree states its version in the version module, then the nimble |
| CF2 | `completion_files.nim` | `if key in seen:` | `if false:` | `t_completion_files.nim`: usage errors exit 2; a bad name or list exits 1 and writes nothing |
| CF5 | `completion_files.nim` | `if kind.getStr() == "runtime":⏎return DescribeCompletionEntry` | `if kind.getStr() == "runtime":⏎return DefaultCompletionEntry` | `t_completion_files.nim`: the entry word follows the list's complete entry |
| SN1 | `selector_names.nim` | `for i in 1 ..< word.len:⏎if word[i] != '_':` | `for i in 1 ..< word.len:⏎if true:` | stillborn: `dsl_port/t_dsl_package_name_that_is_a_nim_keyword.nim` no longer compiles (a keyword-named package now emits a keyword identifier) |
| SN4 | `selector_names.nim` | `for i in 1 ..< identifier.len:⏎if identifier[i] != '_':` | `for i in 1 ..< identifier.len:⏎if true:` | `dsl_port/t_dsl_package_names_sharing_an_identifier_are_refused.nim`: two modules imported by one recipe are refused, naming both |
| SF5 | `shell_fetch.nim` | `if copiesDataFile:⏎result.add("cp")` | `if copiesDataFile:⏎discard` | `dsl_port/t_dsl_fetch_action_emission.nim`: registered data file lowers to a copy action |
| SC1 | `source_cache_identity.nim` | `if full.len >= 32: full[0 ..< 32] else: full` | `full` | `t_source_cache_identity_refuses_an_empty_provider_revision.nim`: a real root still yields a real identity that tracks the recipe |
| SC2 | `source_cache_identity.nim` | `if body.len == 0:⏎return ""⏎let full` | `let full` | `t_source_cache_identity_refuses_an_empty_provider_revision.nim`: an empty recipe file is refused too |
| SC3 | `source_cache_identity.nim` | `if triple.len == 0: publicInterfaceTriple()⏎else: consumerPlatformForTarget(triple)` | `publicInterfaceTriple()` | `t_source_cache_identity_target.nim`: a cross build's identity is keyed for the appliance |
| TP3 | `target_platform.nim` | `of "linux": result.abi = "gnu"` | `of "linux": result.abi = ""` | `t_source_cache_identity_target.nim`: the triple contributes cpu and os; abi and libc are the consumer's |
| RC3 | `runtime_core.nim` | `if name.len > 0 and name notin buildActionRegistry[i].envPassthrough:` | `if name notin buildActionRegistry[i].envPassthrough:` | `t_env_passthrough_codec.nim`: registration appends in order, deduplicated, empty names skipped |
| RC4 | `runtime_core.nim` | `if cmpIgnoreCase(name, "PATH") == 0:` (in `appendRegisteredActionEnvPassthrough`) | `if name == "PATH":` | `t_env_passthrough_codec.nim`: PATH is refused: its class belongs to the tool references |
| RC6 | `runtime_core.nim` | `result = role & "-" & digest[0 ..< 16]` | `result = role & "-" & digest[0 ..< 15]` | `t_canonical_work_key.nim`: two checkouts of one repository compute the same key |
| TY4 | `types.nim` | `if name in [".", ".."]:⏎return "'"` | `if name in [".."]:⏎return "'"` | `t_dsl_pinned_siblings.nim`: pinnedSiblingNameProblem refuses what is not a repository name |
| IM3 | `install_mirror_resolver.nim` | `finally:⏎installMirrorTargetOverride = saved` | `finally:⏎discard saved` | `t_install_mirror_target_root.nim`: a native-side read under a cross build reads the native root |
| IM4 | `install_mirror_resolver.nim` | `if triple.len == 0: LegacyInstallSubpath⏎else: LegacyInstallSubpath & InstallMirrorTargetSeparator & triple` | `LegacyInstallSubpath & InstallMirrorTargetSeparator & triple` | `t_install_mirror_target_root.nim`: a native build keeps the legacy root, byte for byte |

## Legs that survived the existing cases, and the case that kills each now

Each was measured red against the named case after it was added, and the
named source was green on the unmutated tree.

| id | target | replace | with | red source: case |
|---|---|---|---|---|
| ERS2 | `engine_recipe_skew.nim` | `if plus >= 0: core = core[0 ..< plus]` | `if false: core = core[0 ..< plus]` | `t_engine_recipe_skew.nim`: build metadata is ignored; two pre-releases are ordered by their text |
| ERS3 | `engine_recipe_skew.nim` | `result.order = cmp(x.prerelease, y.prerelease)` | `result.order = cmp(y.prerelease, x.prerelease)` | `t_engine_recipe_skew.nim`: build metadata is ignored; two pre-releases are ordered by their text |
| ERS6 | `engine_recipe_skew.nim` | `result.found = result.skew.siblingVersion.len > 0 and⏎result.skew.engineVersion.len > 0` | `result.found = true` | `t_engine_recipe_skew.nim`: a record line that does not name both versions is not a skew |
| ERS7 | `engine_recipe_skew.nim` | `line[0 ..< line.find('=')].strip() == "version"` | `true` | `t_engine_recipe_skew.nim`: the nimble's version is its `version` key, not a key that starts so |
| ERS8 | `engine_recipe_skew.nim` | `if x.prerelease.len == 0:⏎result.order = 1` | `if x.prerelease.len == 0:⏎result.order = -1` | `t_engine_recipe_skew.nim`: build metadata is ignored; two pre-releases are ordered by their text |
| CF1 | `completion_files.nim` | `program.len > 0 and program notin [".", ".."] and` | `program.len > 0 and program notin [".."] and` | `t_completion_files.nim`: `.` and a name holding NUL are not program names |
| CF4 | `completion_files.nim` | `if program.len == 0 or outDir.len == 0:` | `if outDir.len == 0:` | `t_completion_files.nim`: an empty --program is a usage error even when --out-dir is given |
| CF6 | `completion_files.nim` | `not program.contains({'/', '\\', '\0'})` | `not program.contains({'/', '\\'})` | `t_completion_files.nim`: `.` and a name holding NUL are not program names |
| SN2 | `selector_names.nim` | `elif result[0].isDigit() or isNimKeyword(result):` | `elif isNimKeyword(result):` | `dsl_port/t_dsl_package_name_that_is_a_nim_keyword.nim`: a leading digit is escaped; a name with no letter or digit is `package` |
| SN5 | `selector_names.nim` | `if result.len == 0:⏎result = "package"` | `if result.len == 0:⏎result = "pkg"` | `dsl_port/t_dsl_package_name_that_is_a_nim_keyword.nim`: a leading digit is escaped; a name with no letter or digit is `package` |
| SF1 | `shell_fetch.nim` | `if revision.len != 40: return false` | `if revision.len < 40: return false` | `dsl_port/t_dsl_fetch_action_emission.nim`: a commit id is exactly 40 hex digits, in either case |
| SF2 | `shell_fetch.nim` | `for marker in ['?', '#']:` | `for marker in ['?']:` | `dsl_port/t_dsl_fetch_action_emission.nim`: the decompressor follows the archive suffix, not its query or fragment |
| SF3 | `shell_fetch.nim` | `if tool.len > 0 and tool notin result:` | `if tool notin result:` | `dsl_port/t_dsl_fetch_action_emission.nim`: a data file is copied, not extracted; hash tools are listed once |
| SF4 | `shell_fetch.nim` | `normalized.endsWith(".crate"):` | `normalized.endsWith(".crate.gz"):` | `dsl_port/t_dsl_fetch_action_emission.nim`: the decompressor follows the archive suffix, not its query or fragment |
| SF7 | `shell_fetch.nim` | `normalized.endsWith(".tar.zst") or normalized.endsWith(".tzst")` | `normalized.endsWith(".tar.zst")` | `dsl_port/t_dsl_fetch_action_emission.nim`: the decompressor follows the archive suffix, not its query or fragment |
| TP1 | `target_platform.nim` | `of "i386", "i586", "i686", "x86": "i686"` | `of "i386", "i586", "i686": "i686"` | `t_source_cache_identity_target.nim`: each CPU family spelling maps to its family |
| TP2 | `target_platform.nim` | `of "darwin", "macos", "macosx": return "darwin"` | `of "darwin", "macosx": return "darwin"` | `t_source_cache_identity_target.nim`: the OS is found wherever the triple puts it, in any case |
| TP4 | `target_platform.nim` | `of "riscv64": "riscv64"` | (line deleted) | `t_source_cache_identity_target.nim`: each CPU family spelling maps to its family |
| TP5 | `target_platform.nim` | `for part in triple.toLowerAscii().split('-'):` | `for part in triple.split('-'):` | `t_source_cache_identity_target.nim`: the OS is found wherever the triple puts it, in any case |
| RC1 | `runtime_core.nim` | `if key.len == 0 or key.len > 80 or key[0] == '-':` | `if key.len == 0 or key.len > 200 or key[0] == '-':` | `t_canonical_work_key.nim`: a key is at most 80 bytes and does not start with `-` |
| RC2 | `runtime_core.nim` | `if key.len == 0 or key.len > 80 or key[0] == '-':` | `if key.len == 0 or key.len > 80:` | `t_canonical_work_key.nim`: a key is at most 80 bytes and does not start with `-` |
| RC5 | `runtime_core.nim` | `if dirExists(dir / ".git") or fileExists(dir / ".git"):⏎let rel = relativePath(start, dir)` | `if dirExists(dir / ".git"):⏎let rel = relativePath(start, dir)` | `t_canonical_work_key.nim`: a `.git` FILE (a worktree or submodule) marks the repository root |
| TY1 | `types.nim` | `if part == ".git":⏎return "names Git metadata"` | `if false:⏎return "names Git metadata"` | `t_library_source_gitlinks.nim`: Git metadata, a control character and a bare drive are refused |
| TY2 | `types.nim` | `if ch == '\0' or ord(ch) < 0x20:` | `if ch == '\0':` | `t_library_source_gitlinks.nim`: Git metadata, a control character and a bare drive are refused |
| TY3 | `types.nim` | `if path.len >= 2 and path[1] == ':':` | `if path.len > 2 and path[1] == ':':` | `t_library_source_gitlinks.nim`: Git metadata, a control character and a bare drive are refused |
| TY5 | `types.nim` | `if c in {'<', '>', '=', '!', '~', '^', ',', ';', ':', '@'}:` | `if c in {'<', '>', '=', '~', '^', ',', ';', ':', '@'}:` | `t_dsl_pinned_siblings.nim`: a negation, and whitespace only `strip` sees, are refused |
| TY6 | `types.nim` | `if name != name.strip():⏎return` | `if false:⏎return` | `t_dsl_pinned_siblings.nim`: a negation, and whitespace only `strip` sees, are refused |
| IM1 | `install_mirror_resolver.nim` | `if value.len > 0 and value.toLowerAscii() != "native" and⏎not isHostTriple(value):` | `if value.len > 0 and value.toLowerAscii() != "native":` | `t_install_mirror_target_root.nim`: a triple naming the build host, and `native` in any case, are native |
| IM2 | `install_mirror_resolver.nim` | `if value.len > 0 and value.toLowerAscii() != "native" and` | `if value.len > 0 and value != "native" and` | `t_install_mirror_target_root.nim`: a triple naming the build host, and `native` in any case, are native |

## What this pass does not measure

* The macro layers (`macros_a`, `macros_b`, `dsl_port_runtime`) and the
  provider (`runtime_provider`) were not mutated: their behaviour is reached
  through recipe compiles, and a leg there needs the integration suites.
* Each leg ran the test sources that name the mutated procedure, not the
  whole module suite, so a leg recorded as surviving before could in
  principle have been killed by a source that reaches it indirectly. None of
  the after-pass verdicts depends on that: every one names its red case.
