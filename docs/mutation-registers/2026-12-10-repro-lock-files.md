# Mutation register — `libs/repro_lock_files` (named lock files)

**What is under test.** The library that owns the lock-file NAME and
everything that follows from it: the run-time and compile-time registries of
declared names and their diagnostics (`declarations.nim`, `ct_registry.nim`),
the `--lock` binding grammar and the invocation's active bindings
(`binding.nim`), how a designation travels down a closure (`propagation.nim`),
and the link closure, co-linking check and split report (`diamond.nim`).

**What was measured.** A hand-rolled pass: one small mutation at a time,
applied by exact string replacement to one source file, the library's whole
test directory compiled into ONE binary and run under `timeout`, the case
names that went red recorded, and the source restored by file copy and checked
against the hash recorded before the mutation. Every leg below is reproducible
from this file: the target, the exact text replaced, the exact replacement,
and the case that must go red.

**How to re-measure one leg.** From the repository root, inside the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 string replace, not a regex)
nim c --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

The pass itself compiled all `libs/repro_lock_files/tests/t_*.nim` modules
into one scratch binary (a file of `import` lines under `build/`, never
committed), because one compile per mutant instead of one per suite binary kept a
pass under forty minutes. Each test module also compiles and runs on its own, which is
how the suite runs it.

Targets, relative to `libs/repro_lock_files/src/repro_lock_files/`:
`declarations.nim` (D), `binding.nim` (B), `propagation.nim` (P),
`diamond.nim` (M), `ct_registry.nim` (C).

Case names are unique within the library: `grep -rn "<case name>"
libs/repro_lock_files/tests/` finds the module to compile for a leg. The
modules this register added are `t_lock_file_registry_and_diagnostics`,
`t_compile_time_lock_file_registry`, `t_lock_flag_parsing_edges`,
`t_designation_propagation_rules` and
`t_link_closure_and_colinking_details`; it also added cases to
`t_declarations_are_emitted_eagerly` and `t_doc_comment_attachment_rules`.

## Result

Measured on **2026-12-10**. The base is `agents` at `2075be954`; the after
column is this branch's tests on the same, unchanged source. 125 mutants were
written; one (M12) does not compile under either suite and is excluded, which
leaves **124**.

| | killed | survived | of which equivalent | of which a bug | kill rate | kill rate, equivalents excluded |
|---|---|---|---|---|---|---|
| before | 42 | 82 | 3 | 1 | 33.9 % (42/124) | 34.7 % (42/121) |
| after | 120 | 4 | 3 | 1 | 96.8 % (120/124) | 99.2 % (120/121) |

Every mutant was restored by file copy and its hash checked against the one
recorded before the mutation; the harness asserts it, and none failed.

Three kinds of kill need a word, because "killed" alone would over-claim:

* **P06 and M09** remove a cycle guard. The cases that catch them
  (`a dependency cycle terminates…` in each module) do not go red: the
  binary dies inside them, P06 by exhausting a 4 GiB address-space cap,
  M09 at the call-depth limit. A non-terminating walk has no other
  observable outcome, and the harness capped memory so that it could not
  take the machine with it.
* **C01** is a compile-time property. Its kill is the test module failing
  to compile, with the registry's own `duplicate lock file declaration`
  error at the module's top-level re-declaration of `default`.
* **D14 and D15** were left standing by the after pass and killed by two
  cases added to `t_doc_comment_attachment_rules.nim` afterwards. Those two
  legs were re-measured alone, with the same harness.

## The survivors

* **P09 — equivalent.** `addTo` keeps a value out of a list that already
  has it, and the closure walk's `seen` set never enqueues one (package,
  lock file) pair twice, so the guard is never exercised.
* **M07 — equivalent.** `resolveMultiVersion` maps a convention policy of
  `mvUnset` to `mvForbidden`; no convention in the table, nor
  `rustLinksConvention`, carries `mvUnset`.
* **C05 — equivalent.** Re-declaring a name at compile time updates its
  `path`, and no compile-time macro reads a path back: the names, the
  descriptions and the in-scope listing are all it exposes.
* **B08 — not pinned, because the current behaviour is itself wrong.**
  `--lock =locks/x.lock` (an `=` with no name in front of it) splits into
  an empty name list, binds nothing and raises nothing. The module promises
  the opposite for a name that is not declared: an error, "not a silent
  no-op", because a quietly ignored `--lock` "would produce a green build
  of the wrong thing". The mutant (`eq <= 0`) binds `default` to
  `=locks/x.lock` instead, which is no better. A test that pins either
  behaviour would pin a defect, so there is none; the case is left for a
  fix that makes an empty name list an error.

## Legs

`⏎` marks a line break in the replaced or replacing text; runs of spaces
are collapsed. `existing:` names the first case of the base suite that went
red; `**new:**` names the first case of this branch's tests that did.

| id | target | replace | with | before | after | red case / disposition |
|---|---|---|---|---|---|---|
| D01 | declarations | `if d.ownerPackage.len == 0 or d.ownerPackage == ownerPackage: ⏎ return i` | `if true: ⏎ return i` | survived | killed | **new:** a private name is declared for its owner and for nobody else |
| D02 | declarations | `findLockFile(name, ownerPackage) >= 0` | `findLockFile(name, ownerPackage) > 0` | killed | killed | existing: NLF-CLI-3: `--lock <path>` still binds default |
| D03 | declarations | `if d.sourceFile.len > 0: ⏎ d.sourceFile & ":" & $d.sourceLine ⏎ elif d.predeclared: ⏎ "stdlib, predeclared"` | `if d.predeclared: ⏎ "stdlib, predeclared" ⏎ elif d.sourceFile.len > 0: ⏎ d.sourceFile & ":" & $d.sourceLine` | survived | killed | **new:** re-declaring with a description reports the workspace's site |
| D04 | declarations | `d.sourceFile & ":" & $d.sourceLine ⏎ elif` | `d.sourceFile & ":" & $d.sourceColumn ⏎ elif` | killed | killed | existing: NLF-CLI-2: and the descriptions are in the listing it prints |
| D05 | declarations | `if not declared[existing].predeclared:` | `if false:` | survived | killed | **new:** a second workspace declaration is an error naming the first site |
| D06 | declarations | `declared[existing].path = path` | `discard` | survived | killed | **new:** re-declaring a well-known name rewrites the document too |
| D07 | declarations | `if description.len > 0: ⏎ declared[existing].description = description` | `if true: ⏎ declared[existing].description = description` | survived | killed | **new:** re-declaring a well-known name with a path only keeps its description |
| D08 | declarations | `emitLockFileDeclarationsIfRequested() ⏎ return name` | `return name` | survived | killed | **new:** re-declaring a well-known name rewrites the document too |
| D09 | declarations | `ownerPackage: ownerPackage)) ⏎ emitLockFileDeclarationsIfRequested()` | `ownerPackage: ownerPackage))` | killed | killed | existing: declaring a lock file writes the document immediately |
| D10 | declarations | `sourceColumn: sourceColumn, ownerPackage: ownerPackage)) ⏎ emitLockFileDeclarationsIfRequested() ⏎ name` | `sourceColumn: sourceColumn)) ⏎ emitLockFileDeclarationsIfRequested() ⏎ name` | survived | killed | **new:** a private name is declared for its owner and for nobody else |
| D11 | declarations | `if body.len > 0 and body[0] == ' ':` | `if false:` | killed | killed | existing: a single leading line attaches |
| D12 | declarations | `collected.reverse()` | `discard` | killed | killed | existing: multiple consecutive lines CONCATENATE, newline-joined and in order |
| D13 | declarations | `result.line = firstIdx + 1` | `result.line = declLineIndex + 1` | killed | killed | existing: a single leading line attaches |
| D14 | declarations | `result.column = lines[firstIdx].find('#') + 1` | `result.column = 0` | survived | killed | **new:** the position is the first `##` line's, with ITS column |
| D15 | declarations | `if not stripped.startsWith("##"):` | `if not stripped.startsWith("#"):` | survived | killed | **new:** a plain `#` comment is not a doc comment, and it breaks the run |
| D16 | declarations | `let cost = if a[i - 1] == b[j - 1]: 0 else: 1` | `let cost = if a[i - 1] == b[j - 1]: 0 else: 2` | survived | killed | **new:** a typo exactly at the bound is still suggested |
| D17 | declarations | `let bound = max(1, typo.len div 3)` | `let bound = max(1, typo.len div 2)` | survived | killed | **new:** a typo past the bound is not suggested |
| D18 | declarations | `if bestScore <= bound: best else: ""` | `if bestScore < bound: best else: ""` | survived | killed | **new:** a typo exactly at the bound is still suggested |
| D19 | declarations | `if d.ownerPackage.len > 0 and d.ownerPackage != ownerPackage: continue ⏎ let score` | `let score` | survived | killed | **new:** another package's private name is neither listed nor suggested |
| D20 | declarations | `(score == bestScore and d.name < best)` | `(score == bestScore and d.name > best)` | survived | killed | **new:** equally close candidates resolve alphabetically, whatever their order |
| D21 | declarations | `editDistance(typo.toLowerAscii(), d.name.toLowerAscii())` | `editDistance(typo, d.name)` | survived | killed | **new:** a suggestion ignores the typo's letter case |
| D22 | declarations | `if d.ownerPackage.len > 0 and d.ownerPackage != ownerPackage: continue ⏎ visible.add(d)` | `visible.add(d)` | survived | killed | **new:** another package's private name is neither listed nor suggested |
| D23 | declarations | `var line = " " & d.name & spaces(width - d.name.len) &` | `var line = " " & d.name &` | survived | killed | **new:** the in-scope listing aligns the origins under the longest name |
| D24 | declarations | `if firstLine.len > 0: ⏎ line.add(` | `if false: ⏎ line.add(` | killed | killed | existing: NLF-CLI-2: and the descriptions are in the listing it prints |
| D25 | declarations | `if sourceFile.len > 0: ⏎ result.add(" " & sourceFile` | `if false: ⏎ result.add(" " & sourceFile` | survived | killed | **new:** the diagnostic quotes the site as file(line, column) with a caret |
| D26 | declarations | `$sourceLine & ", " & ⏎ $sourceColumn` | `$sourceColumn & ", " & ⏎ $sourceLine` | survived | killed | **new:** the diagnostic quotes the site as file(line, column) with a caret |
| D27 | declarations | `if suggestion.len > 0: ⏎ result.add("\n did you mean` | `if false: ⏎ result.add("\n did you mean` | survived | killed | **new:** the owner sees its private name listed and suggested |
| D28 | declarations | `for line in inScopeListingLinesIn(decls, ownerPackage):` | `for line in inScopeListingLinesIn(decls):` | survived | killed | **new:** the owner sees its private name listed and suggested |
| D29 | declarations | `if d.path.len > 0: ⏎ result.add(" path: "` | `if false: ⏎ result.add(" path: "` | survived | killed | **new:** the listing prints the committed path and every description line |
| D30 | declarations | `if stripped.len > 0: ⏎ result.add(" " & stripped` | `if true: ⏎ result.add(" " & stripped` | survived | killed | **new:** the listing prints the committed path and every description line |
| D31 | declarations | `result.add(d.name & spaces(width - d.name.len) & " ("` | `result.add(d.name & " ("` | survived | killed | **new:** the listing aligns the origins under the longest name |
| D32 | declarations | `designationStack.setLen(designationStack.len - 1)` | `discard` | survived | killed | **new:** the narrowest rung wins and popping restores the outer one |
| D33 | declarations | `else: designationStack[^1].name` | `else: designationStack[0].name` | survived | killed | **new:** the narrowest rung wins and popping restores the outer one |
| D34 | declarations | `if name.len > 0: name else: DefaultLockFileName` | `if name.len > 0: name else: ""` | survived | killed | **new:** nothing designated is `""`, and its effective name is `default` |
| D35 | declarations | `if bindings.hasKey(name): ⏎ return bindings[name]` | `if false: ⏎ return bindings[name]` | killed | killed | existing: NLF-CLI-1: one file, several names, one set of actions |
| D36 | declarations | `if idx >= 0 and declared[idx].path.len > 0:` | `if false:` | killed | killed | existing: a declaration's committed path outranks the default fallback |
| D37 | declarations | `resolveLockFilePath(DefaultLockFileName, bindings)` | `""` | killed | killed | existing: a declared but unbound name falls back to default (§5.3) |
| D38 | declarations | `if name == DefaultLockFileName: ⏎ return ""` | `if name == DefaultLockFileName: ⏎ return "repro.lock"` | killed | killed | existing: and it resolves even when `default` itself is unbound |
| D39 | declarations | `if d.packageName == packageName and d.artifactName.len == 0:` | `if d.packageName == packageName:` | survived | killed | **new:** an artifact designation outranks its package's default |
| D40 | declarations | `if d.packageName == packageName and d.artifactName == artifactName and` | `if false and d.packageName == packageName and d.artifactName == artifactName and` | survived | killed | **new:** an artifact designation outranks its package's default |
| D41 | declarations | `lockFileName: lockFileName, sourceFile: sourceFile, ⏎ sourceLine: sourceLine))` | `lockFileName: lockFileName, sourceFile: sourceFile, ⏎ sourceLine: 0))` | survived | killed | **new:** a designation keeps its source site, and a reset drops it |
| D42 | declarations | `designations.setLen(0)` | `discard` | survived | killed | **new:** a designation keeps its source site, and a reset drops it |
| D43 | declarations | `d.description.replace("\\", "\\\\").replace("\n", "\\n")` | `d.description.replace("\n", "\\n")` | survived | killed | **new:** positions, backslashes and the predeclared mark round-trip |
| D44 | declarations | `predeclared: parts[2].len == 0))` | `predeclared: false))` | survived | killed | **new:** positions, backslashes and the predeclared mark round-trip |
| D45 | declarations | `of 'n': description.add('\n')` | `of 'n': description.add('n')` | killed | killed | existing: a multi-line description round-trips |
| D46 | declarations | `line = parseInt(parts[3]) ⏎ column = parseInt(parts[4])` | `line = parseInt(parts[4]) ⏎ column = parseInt(parts[3])` | survived | killed | **new:** positions, backslashes and the predeclared mark round-trip |
| D47 | declarations | `writeFile(path, renderLockFileDeclarations(declared))` | `writeFile(path, renderLockFileDeclarations(predeclaredLockFiles()))` | killed | killed | existing: the document carries the declaration and the well-known set |
| D48 | declarations | `declared = predeclaredLockFiles()` | `discard` | killed | killed | existing: NLF-CLI-2: binding an undeclared name is an error |
| D49 | declarations | `if designationStack.len > 0: ⏎ designationStack.setLen` | `if true: ⏎ designationStack.setLen` | survived | killed | **new:** popping an empty stack is harmless |
| D50 | declarations | `designationStack.setLen(0)` | `discard` | survived | killed | **new:** a reset empties the stack |
| B01 | binding | `result.sort()` | `discard` | survived | killed | **new:** bound names are reported sorted |
| B02 | binding | `if not isDeclaredLockFile(name):` | `if false:` | killed | killed | existing: NLF-CLI-2: binding an undeclared name is an error |
| B03 | binding | `if suggestion.len > 0: ⏎ msg.add(` | `if false: ⏎ msg.add(` | killed | killed | existing: NLF-CLI-2: binding an undeclared name is an error |
| B04 | binding | `msg.add(line & "\n")` | `discard line` | killed | killed | existing: NLF-CLI-2: and the descriptions are in the listing it prints |
| B05 | binding | `if b.byName.hasKey(name):` | `if false:` | killed | killed | existing: NLF-CLI-4: two bindings for default is an error, not last-wins |
| B06 | binding | `" first: " & b.byName[name]` | `" first: " & path` | killed | killed | existing: NLF-CLI-4: two bindings for default is an error, not last-wins |
| B07 | binding | `b.order.add(name)` | `discard` | killed | killed | existing: NLF-CLI-1: one file, several names, one set of actions |
| B08 | binding | `if eq < 0:` | `if eq <= 0:` | survived | survived | **bug, not pinned:** `--lock =<path>` (an empty name list) binds NOTHING and raises nothing under the original; the mutant binds `default` to `=<path>`. Neither is the promised behaviour (see below) |
| B09 | binding | `let path = value[eq + 1 .. ^1]` | `let path = value[eq .. ^1]` | killed | killed | existing: NLF-CLI-1: one file, several names, one set of actions |
| B10 | binding | `let name = raw.strip()` | `let name = raw` | survived | killed | **new:** padded names in the list are trimmed |
| B11 | binding | `if name.len == 0: continue ⏎` | `` | survived | killed | **new:** empty entries in the list are skipped |
| B12 | binding | `let eq = value.find('=')` | `let eq = value.rfind('=')` | survived | killed | **new:** the split is on the FIRST `=`, so a path may contain `=` |
| B13 | binding | `activeBindings = initLockBindings() ⏎ activeBindingsInit = true ⏎ ⏎ proc setActive` | `discard ⏎ ⏎ proc setActive` | survived | killed | **new:** a reset returns every name to `default`'s lock |
| B14 | binding | `activeBindings = b ⏎` | `discard b ⏎` | survived | killed | **new:** recorded bindings are what the build path resolves through |
| B15 | binding | `activeLockBindings().resolvedPathFor(name)` | `initLockBindings().resolvedPathFor(name)` | survived | killed | **new:** recorded bindings are what the build path resolves through |
| B16 | binding | `resolveLockFilePath(name, b.byName)` | `resolveLockFilePath(DefaultLockFileName, b.byName)` | killed | killed | existing: NLF-CLI-1: one file, several names, one set of actions |
| P01 | propagation | `if depPin.len > 0: ⏎ return depPin` | `if false: ⏎ return depPin` | survived | killed | **new:** a pin at the dependency's declaration wins over the list split |
| P02 | propagation | `if dep.platform == dpNative:` | `if dep.platform == dpRuntime:` | survived | killed | **new:** a `nativeBuildDeps:` edge resolves under `hostTools` |
| P03 | propagation | `return HostToolsLockFileName` | `return consumerLock` | survived | killed | **new:** a `nativeBuildDeps:` edge resolves under `hostTools` |
| P04 | propagation | `if rootPin.len > 0: rootPin ⏎ elif r.lockFile.len > 0: r.lockFile` | `if r.lockFile.len > 0: r.lockFile ⏎ elif rootPin.len > 0: rootPin` | survived | killed | **new:** a pinned root package is built under its pin, whatever designated it |
| P05 | propagation | `else: DefaultLockFileName ⏎ enqueue` | `else: "" ⏎ enqueue` | killed | killed | existing: the co-linking error fires |
| P06 | propagation | `if key in seen: return ⏎` | `` | survived | killed (crash) | **new:** a dependency cycle terminates, each package once per lock file (the binary runs out of memory in that case under a 4 GiB cap) |
| P07 | propagation | `result.packagesByLockFile.sortValues()` | `discard` | survived | killed | **new:** each lock file's packages are reported sorted |
| P08 | propagation | `result.lockFilesByPackage.addTo(pkg, lock)` | `discard` | killed | killed | existing: the co-linking error fires |
| P09 | propagation | `if value notin t[key]: ⏎ t[key].add(value)` | `if true: ⏎ t[key].add(value)` | survived | survived | **equivalent:** the walk's `seen` set never enqueues one (package, lock file) pair twice, so `addTo` is never handed a duplicate |
| P10 | propagation | `r.lockFilesByPackage[packageName].len` | `1` | killed | killed | existing: the two consumers really are under two different lock files |
| P11 | propagation | `result.add(k) ⏎ result.sort()` | `result.add(k)` | survived | killed | **new:** the lock files in use are reported sorted |
| P12 | propagation | `enqueue(dep.name, childLockFile(lock, dep, depPin))` | `enqueue(dep.name, childLockFile(lock, dep, ""))` | survived | killed | **new:** a dependency pinned in its own declaration keeps its pin |
| P13 | propagation | `result.lockFilesByPackage.sortValues()` | `discard` | survived | killed | **new:** a library reached under two lock files is instantiated twice |
| M01 | diamond | `of "ts": "typescript"` | `of "ts": "ts"` | killed | killed | existing: node-style JavaScript and TypeScript still inherit `allowed` |
| M02 | diamond | `let l = language.strip().toLowerAscii()` | `let l = language` | killed | killed | existing: common spellings reach the named convention, not the catch-all |
| M03 | diamond | `policy: mvForbidden, ⏎ rationale: ⏎ "no language convention` | `policy: mvAllowed, ⏎ rationale: ⏎ "no language convention` | killed | killed | existing: a language nobody has characterised inherits `forbidden`, and says so |
| M04 | diamond | `language: if key.len > 0: key else: "(unspecified)",` | `language: key,` | survived | killed | **new:** an empty language is `(unspecified)` and forbidden |
| M05 | diamond | `return MultiVersionResolution(policy: lib.declared, inherited: false)` | `return MultiVersionResolution(policy: lib.declared, inherited: true)` | killed | killed | existing: a library that DECLARED the same answer is not marked inherited |
| M06 | diamond | `lib.cargoLinks.strip().len > 0:` | `lib.cargoLinks.len > 0:` | killed | killed | existing: the `links` key is read whatever the spelling of Rust and the padding |
| M07 | diamond | `policy: (if convention.policy == mvUnset: mvForbidden ⏎ else: convention.policy),` | `policy: convention.policy,` | survived | survived | **equivalent:** no language convention (nor `rustLinksConvention`) carries `mvUnset`, so the guard never fires |
| M08 | diamond | `if dep.platform != dpTarget: continue` | `if dep.platform == dpNative: continue` | survived | killed | **new:** runtime and native dependencies are not in the link closure |
| M09 | diamond | `if key in onPath: continue ⏎` | `` | survived | killed (crash) | **new:** a dependency cycle terminates (the binary exceeds the call-depth limit in that case) |
| M10 | diamond | `if rootPin.len > 0: rootPin ⏎ elif r.lockFile.len > 0: r.lockFile` | `if r.lockFile.len > 0: r.lockFile ⏎ elif rootPin.len > 0: rootPin` | survived | killed | **new:** a pinned root package's closure is under its pin |
| M11 | diamond | `let childPath = path & @[dep.name]` | `let childPath = @[pkg, dep.name]` | killed | killed | existing: the error is identical in SHAPE to NLF-DIA-2's |
| M12 | diamond | `constraint: dep.constraint, demander: pkg))` | `constraint: dep.constraint, demander: r.package))` | compile-error | compile-error | invalid: does not compile (the closure cannot capture the loop variable `r`); excluded from the counts |
| M13 | diamond | `if i.version.len == 0: continue ⏎ if i.version in seen: continue` | `if i.version in seen: continue` | survived | killed | **new:** an instance with no known version is not a second version |
| M14 | diamond | `if versions.len < 2: continue` | `if versions.len <= 2: continue` | killed | killed | existing: the co-linking error fires |
| M15 | diamond | `if resolution.policy == mvAllowed: continue` | `if false: continue` | killed | killed | existing: a language whose runtime keeps versions apart inherits `allowed` |
| M16 | diamond | `(if resolution.inherited or decl.sourceFile.len == 0: ""` | `(if decl.sourceFile.len == 0: ""` | survived | killed | **new:** an inherited policy cites no declaration site |
| M17 | diamond | `if i == instance.path.high:` | `if false:` | killed | killed | existing: a Python package at two versions in one environment is refused |
| M18 | diamond | `elif i < instance.pathVersions.len and instance.pathVersions[i].len > 0:` | `elif false:` | killed | killed | existing: a Python package at two versions in one environment is refused |
| M19 | diamond | `if ranges.len == 1:` | `if false:` | survived | killed | **new:** one distinct range, however many demanders wrote it |
| M20 | diamond | `(if ranges.len == 2: "both " else: "all of ")` | `"both "` | survived | killed | **new:** three ranges are `all of` |
| M21 | diamond | `if i.constraint in seen: continue ⏎` | `` | survived | killed | **new:** one distinct range, however many demanders wrote it |
| M22 | diamond | `if conflict.declSite.len > 0:` | `if false:` | killed | killed | existing: the diagnostic cites the declaration's file:line |
| M23 | diamond | `if inst.lockFile.len > 0 and inst.lockFile notin report.lockFiles:` | `if inst.lockFile notin report.lockFiles:` | survived | killed | **new:** an unknown version and an empty lock-file name are ignored |
| M24 | diamond | `entry.constraints.sort()` | `discard` | survived | killed | **new:** versions, constraints and lock files are sorted |
| M25 | diamond | `if report.versions.len < 2: continue` | `if report.versions.len < 1: continue` | killed | killed | existing: and nothing is reported as split |
| M26 | diamond | `if inst.version.len == 0: continue ⏎ if not byLibrary` | `if not byLibrary` | survived | killed | **new:** an unknown version and an empty lock-file name are ignored |
| M27 | diamond | `if report.constraints.len > 0:` | `if true:` | survived | killed | **new:** the count is the number of versions, and no constraint, no line |
| M28 | diamond | `$report.versions.len & " instances\n"` | `"2 instances\n"` | survived | killed | **new:** the count is the number of versions, and no constraint, no line |
| M29 | diamond | `if i.version == v and v notin taken:` | `if i.version == v:` | survived | killed | **new:** one representative per version, the first path, in version order |
| M30 | diamond | `LanguageMultiVersionConvention(language: "clojure", ⏎ policy: mvForbidden,` | `LanguageMultiVersionConvention(language: "clojure", ⏎ policy: mvAllowed,` | killed | killed | existing: the resolution of each one-version-per-name runtime is `forbidden` |
| M31 | diamond | `LanguageMultiVersionConvention(language: "rust", ⏎ policy: mvForbidden,` | `LanguageMultiVersionConvention(language: "rust", ⏎ policy: mvAllowed,` | killed | killed | existing: a Rust crate with a Cargo `links` key is refused |
| M32 | diamond | `deps.add(PropDep(name: d.name, platform: d.platform))` | `deps.add(PropDep(name: d.name, platform: dpTarget))` | survived | killed | **new:** the propagation view keeps each edge's list and the pin |
| M33 | diamond | `result.add(PropPackage(name: p.name, pinnedLockFile: p.pinnedLockFile,` | `result.add(PropPackage(name: p.name, pinnedLockFile: "",` | survived | killed | **new:** the propagation view keeps each edge's list and the pin |
| M34 | diamond | `pinnedLockFile = ""; language = "c";` | `pinnedLockFile = ""; language = "";` | survived | killed | **new:** a package's default language is C |
| M35 | diamond | `hops.join(" -> ")` | `hops.join(" -> ")` | killed | killed | existing: the error is identical in SHAPE to NLF-DIA-2's |
| M36 | diamond | `entry.lockFiles.sort()` | `discard` | survived | killed | **new:** versions, constraints and lock files are sorted |
| M37 | diamond | `entry.versions.sort()` | `discard` | survived | killed | **new:** versions, constraints and lock files are sorted |
| M38 | diamond | `result.sort() ⏎ ⏎ proc renderPath` | `⏎ proc renderPath` | survived | killed | **new:** one representative per version, the first path, in version order |
| M39 | diamond | `of "py", "python3", "cpython": "python"` | `of "py", "cpython": "python"` | killed | killed | existing: common spellings reach the named convention, not the catch-all |
| M41 | diamond | `if conflict.resolution.inherited:` | `if not conflict.resolution.inherited:` | killed | killed | existing: the error says the default was inherited, and does not claim a declaration |
| C01 | ct_registry | `d.ownerPackage == ownerPackage and not d.predeclared:` | `d.ownerPackage == ownerPackage:` | survived | compile-error | **new:** `t_compile_time_lock_file_registry` stops compiling, with ``duplicate lock file declaration `default` `` at its top-level re-declaration of `default` |
| C02 | ct_registry | `if description.len > 0: ⏎ declaredCT[i].description` | `if true: ⏎ declaredCT[i].description` | survived | killed | **new:** re-declaring a well-known name keeps its description |
| C03 | ct_registry | `if d.ownerPackage.len == 0 or d.ownerPackage == ownerPackage: ⏎ return newStmtList()` | `if true: ⏎ return newStmtList()` | survived | killed | **new:** a private name satisfies its owner and nobody else |
| C04 | ct_registry | `return newLit(d.description)` | `return newLit(d.description.splitLines()[0])` | survived | killed | **new:** the captured description is the whole text, every line |
| C05 | ct_registry | `declaredCT[i].path = path` | `discard` | survived | survived | **equivalent:** no compile-time macro exposes a declaration's `path` (only names, descriptions and the in-scope listing, which prints no path) |
| C06 | ct_registry | `if d.name != name: continue ⏎ if d.ownerPackage` | `if d.ownerPackage` | survived | killed | **new:** an undeclared name is a compile error |
