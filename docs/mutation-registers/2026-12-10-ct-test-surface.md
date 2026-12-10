# Mutation register — `libs/ct_test_surface`

**What is under test.** The module that locates CodeTracer's `ct test`
catalog surface (`$CT_TEST`, then `ct-test` on `PATH`, then `ct`), spawns its
`test discover`, reads the `DiscoverResponse` document out of the output, and
rebuilds the `TestItem.id` the surface gives each case
(`libs/ct_test_surface/README.md`). This pass measures what the module's own
tests can detect in `libs/ct_test_surface/src/ct_test_surface.nim`.

**Result.** 64 mutants. Before this change the module's tests killed **14**
(21.9 %) and 50 survived; with it they kill **61** (95.3 %) and 3 survive.
Two of the three are **equivalent** (M18, M64), so of the 62 mutants that can
change behaviour the tests now kill 61 (98.4 %; before, 14 of 62, 22.6 %).
The last survivor, **M14**, changes behaviour that no document promises
either way, and is left as an open question rather than pinned.

| | mutants | killed | survived | equivalent among survivors |
|---|---|---|---|---|
| before (`2075be9`) | 64 | 14 | 50 | 2 (M18, M64) |
| after | 64 | 61 | 3 | 2 (M18, M64) |

**Bug found, not fixed here.** `catalogItems` and `counts` iterate
`document{"catalogs"}`, each catalog's `items` and `diagnostics`, and the
response's `diagnostics` without checking that the key exists. std/json's `{}`
returns nil for a missing key and the `items` iterator then dereferences it,
so a JSON object without one of those arrays (for example `{}`, or
`{"catalogs": []}` passed to `counts`) ends the process with SIGSEGV
instead of reading as empty. The guard both procs have for a nil or
non-object document does not cover it (`ct_test_surface.nim` lines 291 and
293 in `catalogItems`; 324, 326, 332 and 334 in `counts`, at `2075be9`).
No test for it is committed, because it would be red.

**How to re-measure one leg.** From the repository root, inside the dev
shell:

```
cp libs/ct_test_surface/src/ct_test_surface.nim /tmp/leg.bak
sha256sum libs/ct_test_surface/src/ct_test_surface.nim      # record first
# apply the replacement below (python3 str.replace, exactly one occurrence)
nim c --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                                # the named case must FAIL
cp /tmp/leg.bak libs/ct_test_surface/src/ct_test_surface.nim
sha256sum libs/ct_test_surface/src/ct_test_surface.nim      # must match the first hash
```

Restoration is by file copy against the hash recorded first, never by
re-editing. The pass that produced this file ran every leg that way and
asserted the hash after each one.

Binaries:

| short name | test source | nim flags |
|---|---|---|
| `LOCATOR` | `libs/ct_test_surface/tests/t_ct_test_surface_locator.nim` | (none) |
| `READING` | `libs/ct_test_surface/tests/t_ct_test_surface_discover_reading.nim` | (none) |

A leg is **killed** when either binary exits non-zero. Both binaries were
built and run for every leg. "Before" is the tree at `2075be9` (`LOCATOR`
with its 9 original cases; `READING` did not exist); "after" is `263822438`,
the same production source with this change's tests (17 + 13 cases). The
production file's SHA-256 before every leg and after every restore was
`65754de6a2bfc06ac4fa11cd412ea292a7db9a843c1c597f04151cb235130a36`.

A case named "(require aborted the run)" failed a `require`, which stops the
binary; the case is the one enclosing the failed check.

Measured on **2026-12-10**.

---

## M01 — the description drops the `$` of `$CT_TEST`

* **area** `lookupOrderDescription`
* **replace** `"$" & CtTestSurfaceEnvVar & ", then "`
* **with** `CtTestSurfaceEnvVar & ", then "`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `the lookup order description names every step in order`; `the lookup order description is the sentence an operator reads`
* **disposition** killed by the existing suite.

## M02 — the description's PATH steps lose their `then`

* **area** `lookupOrderDescription`
* **replace** `.join(", then ")`
* **with** `.join(", ")`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `the lookup order description is the sentence an operator reads`
* **disposition** killed by `the lookup order description is the sentence an operator reads`.

## M03 — `ct` is tried before `ct-test`

* **area** `CtTestSurfaceCandidates`
* **replace** `CtTestSurfaceCandidates* = ["ct-test", "ct"]`
* **with** `CtTestSurfaceCandidates* = ["ct", "ct-test"]`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `PATH resolution prefers ct-test over ct`; `ct is accepted when ct-test is absent`; `a CT_TEST that names no file does not resolve to it`; `the lookup order description names every step in order`; `a CT_TEST that names a directory does not resolve to it`; `a PATH resolution records the PATH it searched`; `the lookup order description is the sentence an operator reads`
* **disposition** killed by the existing suite.

## M04 — a `$CT_TEST` naming nothing still resolves

* **area** `locate/env`
* **replace** `if fromEnv.len > 0 and fileExists(fromEnv):`
* **with** `if fromEnv.len > 0:`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `a CT_TEST that names no file does not resolve to it`; `a CT_TEST that names a directory does not resolve to it`
* **disposition** killed by the existing suite.

## M05 — `and` becomes `or` in the `$CT_TEST` check

* **area** `locate/env`
* **replace** `if fromEnv.len > 0 and fileExists(fromEnv):`
* **with** `if fromEnv.len > 0 or fileExists(fromEnv):`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `a CT_TEST that names no file does not resolve to it`; `a CT_TEST that names a directory does not resolve to it`
* **disposition** killed by the existing suite.

## M06 — a `$CT_TEST` naming a directory resolves

* **area** `locate/env`
* **replace** `if fromEnv.len > 0 and fileExists(fromEnv):`
* **with** `if fromEnv.len > 0 and (fileExists(fromEnv) or dirExists(fromEnv)):`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `a CT_TEST that names a directory does not resolve to it`
* **disposition** killed by `a CT_TEST that names a directory does not resolve to it`.

## M07 — a relative `$CT_TEST` is recorded as given

* **area** `locate/env`
* **replace** `binary: absolutePath(fromEnv),`
* **with** `binary: fromEnv,`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `a relative CT_TEST is recorded as the absolute path it names`
* **disposition** killed by `a relative CT_TEST is recorded as the absolute path it names`.

## M08 — a `$CT_TEST` resolution is labelled as a PATH one

* **area** `locate/env`
* **replace** `origin: ctsoEnvironment))`
* **with** `origin: ctsoPathCtTest))`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `CT_TEST outranks both PATH candidates`; `a relative CT_TEST is recorded as the absolute path it names`; `a CT_TEST resolution records no search path, because none ran`
* **disposition** killed by the existing suite.

## M09 — a `$CT_TEST` resolution records a search path

* **area** `locate/env`
* **replace** `origin: ctsoEnvironment))`
* **with** `origin: ctsoEnvironment, searchPath: getEnv("PATH")))`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `a CT_TEST resolution records no search path, because none ran`
* **disposition** killed by `a CT_TEST resolution records no search path, because none ran`.

## M10 — a PATH resolution records no search path

* **area** `locate/path`
* **replace** `searchPath: searchPath))`
* **with** `searchPath: ""))`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `a PATH resolution records the PATH it searched`
* **disposition** killed by `a PATH resolution records the PATH it searched`.

## M11 — every PATH hit is labelled `ct-test`

* **area** `locate/path`
* **replace** `origin: if idx == 0: ctsoPathCtTest else: ctsoPathCt,`
* **with** `origin: ctsoPathCtTest,`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `ct is accepted when ct-test is absent`; `a PATH resolution records the PATH it searched`
* **disposition** killed by the existing suite.

## M12 — an empty `findExe` answer counts as found

* **area** `locate/path`
* **replace** `if found.len > 0:`
* **with** `if found.len >= 0:`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `an empty PATH with no CT_TEST resolves to nothing at all`; `ct is accepted when ct-test is absent`; `a PATH resolution records the PATH it searched`
* **disposition** killed by the existing suite.

## M13 — the lookup grows a repository-local tail

* **area** `locate/none`
* **replace**
  ```
    none(CtTestSurface)
  ```
* **with**
  ```
    some(CtTestSurface(binary: "build/bin/repro_test_runner"))
  ```
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `an empty PATH with no CT_TEST resolves to nothing at all`
* **disposition** killed by the existing suite.

## M14 — a symlinked PATH hit is recorded as the link, not its target

* **area** `locate/path`
* **replace** `let found = findExe(candidate)`
* **with** `let found = findExe(candidate, followSymlinks = false)`
* **before** survived · **after** survived
* **disposition** **survives, left open.** The README and the doc comment say `binary` is "the resolved executable path" without saying whether a symlink is resolved; the evidence artifact hashes the file's content, which is the same either way. Not killed, because no document promises either spelling.

## M15 — a one-character `$CT_TEST` is ignored

* **area** `locate/env`
* **replace** `if fromEnv.len > 0 and fileExists(fromEnv):`
* **with** `if fromEnv.len > 1 and fileExists(fromEnv):`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `a relative CT_TEST is recorded as the absolute path it names (require aborted the run)`
* **disposition** killed by `a relative CT_TEST is recorded as the absolute path it names` (its override is the one-character name `c`).

## M16 — the recorded search path is always empty

* **area** `locate/path`
* **replace** `let searchPath = getEnv("PATH")`
* **with** `let searchPath = ""`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `a PATH resolution records the PATH it searched`
* **disposition** killed by `a PATH resolution records the PATH it searched`.

## M17 — the document opens at any line starting with `{`

* **area** `extract/open`
* **replace** `      if line == "{":`
* **with** `      if line.startsWith("{"):`
* **before** survived · **after** killed
* **red after**
  * READING: `the document is read out of a stream that also carries log lines (require aborted the run)`
* **disposition** killed by `the document is read out of a stream that also carries log lines`.

## M18 — the document closes at any line starting with `}`

* **area** `extract/close`
* **replace** `    elif line == "}":`
* **with** `    elif line.startsWith("}"):`
* **before** survived · **after** survived
* **disposition** **equivalent.** Inside a pretty-printed object every line but the last is indented, so the first column-0 line after the opening `{` that starts with `}` is the closing line itself; the two conditions differ only when that line carries trailing text, and then both leave `document` nil (the body fails to decode, or no close is found).

## M19 — the document closes at the LAST `}` line

* **area** `extract/close`
* **replace**
  ```
        endIdx = i
        break
  ```
* **with**
  ```
        endIdx = i
  ```
* **before** survived · **after** killed
* **red after**
  * READING: `the document is read out of a stream that also carries log lines (require aborted the run)`
* **disposition** killed by `the document is read out of a stream that also carries log lines`.

## M20 — an unclosed document is decoded instead of reported absent

* **area** `extract/guard`
* **replace** `if startIdx < 0 or endIdx < 0:`
* **with** `if startIdx < 0:`
* **before** survived · **after** killed
* **red after**
  * READING: `a document cut off before its closing brace is reported as absent`
* **disposition** killed by `a document cut off before its closing brace is reported as absent`.

## M21 — no document yields an empty object and no error

* **area** `extract/none`
* **replace** `return (nil, "no pretty-printed JSON object found on stdout")`
* **with** `return (newJObject(), "")`
* **before** survived · **after** killed
* **red after**
  * READING: `a crash written to stderr is kept, not turned into an empty catalog`; `a program that prints nothing yields no document and says so`; `a document cut off before its closing brace is reported as absent`
* **disposition** killed by `a program that prints nothing yields no document and says so` and the crash case.

## M22 — a decode failure is reported with an empty message

* **area** `extract/decode`
* **replace** `(nil, "could not decode the JSON object on stdout: " & err.msg)`
* **with** `(nil, "")`
* **before** survived · **after** killed
* **red after**
  * READING: `an undecodable document is reported, not dropped`
* **disposition** killed by `an undecodable document is reported, not dropped`.

## M23 — the opening `{` line is left out of the body

* **area** `extract/range`
* **replace** `lines[startIdx .. endIdx]`
* **with** `lines[startIdx + 1 .. endIdx]`
* **before** survived · **after** killed
* **red after**
  * READING: `the document is read out of a stream that also carries log lines (require aborted the run)`
* **disposition** killed by the stream and argv cases.

## M24 — the `discover` verb is dropped

* **area** `runDiscover/argv`
* **replace** `let argv = @["test", "discover"] & args`
* **with** `let argv = @["test"] & args`
* **before** survived · **after** killed
* **red after**
  * READING: `` discoverFile spawns `test discover --workspace --file --json` ``; `discoverWorkspace passes no --scope unless one is given`; `discoverWorkspace passes a given scope through`
* **disposition** killed by the three argv cases.

## M25 — the recorded command loses its binary

* **area** `runDiscover/command`
* **replace** `result.command = @[surface.binary] & argv`
* **with** `result.command = argv`
* **before** survived · **after** killed
* **red after**
  * READING: `` discoverFile spawns `test discover --workspace --file --json` ``; `discoverWorkspace passes no --scope unless one is given`
* **disposition** killed by the `discoverFile` and default-scope argv cases.

## M26 — the exit code is always 0

* **area** `runDiscover/exit`
* **replace** `result.exitCode = code`
* **with** `result.exitCode = 0`
* **before** survived · **after** killed
* **red after**
  * READING: `the exit code is the program's own, kept beside the document`; `a crash written to stderr is kept, not turned into an empty catalog`
* **disposition** killed by `the exit code is the program's own, kept beside the document` and the crash case.

## M27 — stderr is not merged into the captured output

* **area** `runDiscover/stderr`
* **replace** `options = {poStdErrToStdOut})`
* **with** `options = {})`
* **before** survived · **after** killed
* **red after**
  * READING: `a crash written to stderr is kept, not turned into an empty catalog`
* **disposition** killed by `a crash written to stderr is kept, not turned into an empty catalog`.

## M28 — captured lines lose their newlines

* **area** `runDiscover/newline`
* **replace**
  ```
        collected.add("\n")
  ```
* **with**
  ```
        discard
  ```
* **before** survived · **after** killed
* **red after**
  * READING: `the document is read out of a stream that also carries log lines (require aborted the run)`
* **disposition** killed by every READING case that reads a document.

## M29 — `rawStdout` is not kept

* **area** `runDiscover/stdout`
* **replace** `result.rawStdout = collected`
* **with** `result.rawStdout = ""`
* **before** survived · **after** killed
* **red after**
  * READING: `the document is read out of a stream that also carries log lines`; `a crash written to stderr is kept, not turned into an empty catalog`
* **disposition** killed by the stream and crash cases.

## M30 — `discoverFile` drops `--file`

* **area** `discoverFile`
* **replace** `"--file", file,`
* **with** `file,`
* **before** survived · **after** killed
* **red after**
  * READING: `` discoverFile spawns `test discover --workspace --file --json` ``
* **disposition** killed by the `discoverFile` argv case.

## M31 — `discoverFile` drops `--json`

* **area** `discoverFile`
* **replace**
  ```
  "--file", file,
                           "--json"])
  ```
* **with** `"--file", file])`
* **before** survived · **after** killed
* **red after**
  * READING: `` discoverFile spawns `test discover --workspace --file --json` ``
* **disposition** killed by the `discoverFile` argv case.

## M32 — `--scope` is passed even when empty

* **area** `discoverWorkspace`
* **replace** `if scope.len > 0:`
* **with** `if scope.len >= 0:`
* **before** survived · **after** killed
* **red after**
  * READING: `discoverWorkspace passes no --scope unless one is given`
* **disposition** killed by `discoverWorkspace passes no --scope unless one is given`.

## M33 — a given scope is dropped

* **area** `discoverWorkspace`
* **replace** `args.add(@["--scope", scope])`
* **with** `discard`
* **before** survived · **after** killed
* **red after**
  * READING: `discoverWorkspace passes a given scope through`
* **disposition** killed by `discoverWorkspace passes a given scope through`.

## M34 — `discoverWorkspace` drops `--json`

* **area** `discoverWorkspace`
* **replace** `var args = @["--workspace", workspaceRoot, "--json"]`
* **with** `var args = @["--workspace", workspaceRoot]`
* **before** survived · **after** killed
* **red after**
  * READING: `discoverWorkspace passes no --scope unless one is given`; `discoverWorkspace passes a given scope through`
* **disposition** killed by the two `discoverWorkspace` argv cases.

## M35 — `--workspace` and its value swap places

* **area** `discoverWorkspace`
* **replace** `var args = @["--workspace", workspaceRoot, "--json"]`
* **with** `var args = @[workspaceRoot, "--workspace", "--json"]`
* **before** survived · **after** killed
* **red after**
  * READING: `discoverWorkspace passes no --scope unless one is given`; `discoverWorkspace passes a given scope through`
* **disposition** killed by the two `discoverWorkspace` argv cases.

## M36 — `catalogItems` reads a non-object document

* **area** `catalogItems/guard`
* **replace**
  ```
    result = @[]
    if outcome.document == nil or outcome.document.kind != JObject:
  ```
* **with**
  ```
    result = @[]
    if outcome.document == nil:
  ```
* **before** survived · **after** killed
* **red after**
  * READING: the binary died on signal 11 without naming a failed case
* **disposition** killed by `no document, or one that is not an object, reads as empty` (the mutant crashes on the array document).

## M37 — the item/catalog `providerId` fallback is inverted

* **area** `catalogItems/providerId`
* **replace** `if item{"providerId"}.isNil: provider{"id"}.getStr()`
* **with** `if not item{"providerId"}.isNil: provider{"id"}.getStr()`
* **before** survived · **after** killed
* **red after**
  * READING: `an item without a providerId takes its catalog's provider`
* **disposition** killed by `an item without a providerId takes its catalog's provider`.

## M38 — `startLine` is read from `startColumn`

* **area** `catalogItems/range`
* **replace** `startLine: item{"range"}{"startLine"}.getInt(),`
* **with** `startLine: item{"range"}{"startColumn"}.getInt(),`
* **before** survived · **after** killed
* **red after**
  * READING: `catalogItems flattens every catalog and keeps every field`
* **disposition** killed by `catalogItems flattens every catalog and keeps every field`.

## M39 — `name` is read from `id`

* **area** `catalogItems/name`
* **replace** `name: item{"name"}.getStr(),`
* **with** `name: item{"id"}.getStr(),`
* **before** survived · **after** killed
* **red after**
  * READING: `catalogItems flattens every catalog and keeps every field`
* **disposition** killed by `catalogItems flattens every catalog and keeps every field`.

## M40 — `selector` is read from `name`

* **area** `catalogItems/selector`
* **replace** `selector: item{"selector"}.getStr(),`
* **with** `selector: item{"name"}.getStr(),`
* **before** survived · **after** killed
* **red after**
  * READING: `catalogItems flattens every catalog and keeps every field`
* **disposition** killed by `catalogItems flattens every catalog and keeps every field`.

## M41 — only the first catalog is read

* **area** `catalogItems/flatten`
* **replace**
  ```
    for catalog in outcome.document{"catalogs"}:
      let provider
  ```
* **with**
  ```
    for catalog in outcome.document{"catalogs"}.elems[0 .. 0]:
      let provider
  ```
* **before** survived · **after** killed
* **red after**
  * READING: `catalogItems flattens every catalog and keeps every field (require aborted the run)`
* **disposition** killed by the two `catalogItems` cases.

## M42 — a `case` item is counted as a suite

* **area** `counts/case`
* **replace** `of "case": inc result.caseItems`
* **with** `of "case": inc result.suiteItems`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M43 — an unrecognised kind is counted as a case

* **area** `counts/other`
* **replace** `else: inc result.otherItems`
* **with** `else: inc result.caseItems`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M44 — catalogs are not counted

* **area** `counts/catalogs`
* **replace** `inc result.catalogs`
* **with** `discard`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M45 — items are not counted

* **area** `counts/items`
* **replace** `inc result.items`
* **with** `discard`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M46 — catalog-level diagnostics are not counted

* **area** `counts/catalogDiag`
* **replace**
  ```
      for diagnostic in catalog{"diagnostics"}:
        countDiagnostic(result, diagnostic)
  ```
* **with** `    discard`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M47 — response-level diagnostics are not counted

* **area** `counts/topDiag`
* **replace**
  ```
    for diagnostic in outcome.document{"diagnostics"}:
      countDiagnostic(result, diagnostic)
  ```
* **with** `  discard`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M48 — a warning is counted as `other`

* **area** `counts/warning`
* **replace** `of "warning": inc counts.warningDiagnostics`
* **with** `of "warning": inc counts.otherDiagnostics`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M49 — an unrecognised severity is counted as an error

* **area** `counts/otherDiag`
* **replace** `else: inc counts.otherDiagnostics`
* **with** `else: inc counts.errorDiagnostics`
* **before** survived · **after** killed
* **red after**
  * READING: `counts keeps item kinds and diagnostic severities apart`
* **disposition** killed by `counts keeps item kinds and diagnostic severities apart`.

## M50 — `counts` reads a missing or non-object document

* **area** `counts/guard`
* **replace**
  ```
      return

    proc countDiagnostic
  ```
* **with**
  ```
      discard

    proc countDiagnostic
  ```
* **before** survived · **after** killed
* **red after**
  * READING: the binary died on signal 11 without naming a failed case
* **disposition** killed by `no document, or one that is not an object, reads as empty` (the mutant crashes on the nil document).

## M51 — the selector is not stripped

* **area** `normalize/strip`
* **replace** `result = raw.strip().toLowerAscii()`
* **with** `result = raw.toLowerAscii()`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `the identity mapping strips the selector's ends and collapses runs`
* **disposition** killed by `the identity mapping strips the selector's ends and collapses runs`.

## M52 — case is not folded

* **area** `normalize/lower`
* **replace** `result = raw.strip().toLowerAscii()`
* **with** `result = raw.strip()`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `the identity mapping folds case and blanks the way the surface does`; `the identity mapping strips the selector's ends and collapses runs`; `a tab in a case name is a blank like any other`
* **disposition** killed by `the identity mapping folds case and blanks the way the surface does`.

## M53 — backslashes are not turned into `/`

* **area** `normalize/backslash`
* **replace** `result = result.replace("\\", "/")`
* **with** `discard`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `backslash-separated paths normalise to the provider's spelling`
* **disposition** killed by the existing suite.

## M54 — spaces are not turned into `-`

* **area** `normalize/space`
* **replace** `result = result.replace(" ", "-")`
* **with** `discard`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `the identity mapping folds case and blanks the way the surface does`; `the identity mapping strips the selector's ends and collapses runs`; `a tab in a case name is a blank like any other`
* **disposition** killed by the two real-surface identity cases.

## M55 — tabs are not turned into `-`

* **area** `normalize/tab`
* **replace** `result = result.replace("\t", "-")`
* **with** `discard`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `a tab in a case name is a blank like any other`
* **disposition** killed by `a tab in a case name is a blank like any other`.

## M56 — `--` is collapsed once instead of to a fixed point

* **area** `normalize/collapse`
* **replace** `while "--" in result:`
* **with** `if "--" in result:`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `the identity mapping strips the selector's ends and collapses runs`
* **disposition** killed by `the identity mapping strips the selector's ends and collapses runs` (a run of four blanks).

## M57 — `--` is never collapsed

* **area** `normalize/collapse`
* **replace** `    result = result.replace("--", "-")`
* **with** `    discard`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `(the binary hung: killed by the 30 s timeout)`
* **disposition** killed, by a hang: with the replacement gone the `while` never ends on a name containing `--`, so the LOCATOR binary is stopped by the runner's 30 s timeout. A non-terminating identity function is observable, so this counts as killed.

## M58 — a suiteless case loses its leading `::`

* **area** `selector/nosuite`
* **replace** `if suite.len == 0: "::" & name`
* **with** `if suite.len == 0: name`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `a case declared outside any suite keeps the provider's empty head`
* **disposition** killed by the existing suite.

## M59 — suite and case are joined by `:`

* **area** `selector/sep`
* **replace** `else: suite & "::" & name`
* **with** `else: suite & ":" & name`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `the identity mapping reproduces a real ct test item id`; `the identity mapping folds case and blanks the way the surface does`; `the identity mapping strips the selector's ends and collapses runs`
* **disposition** killed by the existing suite.

## M60 — the file component is not normalised

* **area** `itemId/file`
* **replace** `normalizeIdComponent(relativeFile)].join("/")`
* **with** `relativeFile].join("/")`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `backslash-separated paths normalise to the provider's spelling`
* **disposition** killed by the existing suite.

## M61 — the selector component is not normalised

* **area** `itemId/selector`
* **replace** `normalizeIdComponent(ctTestSelectorFor(suite, name))`
* **with** `ctTestSelectorFor(suite, name)`
* **before** survived · **after** killed
* **red after**
  * LOCATOR: `the identity mapping folds case and blanks the way the surface does`; `the identity mapping strips the selector's ends and collapses runs`; `a tab in a case name is a blank like any other`
* **disposition** killed by `the identity mapping folds case and blanks the way the surface does`.

## M62 — the framework constant changes

* **area** `itemId/framework`
* **replace** `CtTestNimUnittestFramework* = "std/unittest"`
* **with** `CtTestNimUnittestFramework* = "std-unittest"`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `the identity mapping reproduces a real ct test item id`; `a case declared outside any suite keeps the provider's empty head`; `the identity mapping folds case and blanks the way the surface does`; `the identity mapping strips the selector's ends and collapses runs`
* **disposition** killed by the existing suite.

## M63 — the path and selector are joined by `:`

* **area** `itemId/join`
* **replace** `normalizeIdComponent(relativeFile)].join("/") & "::"`
* **with** `normalizeIdComponent(relativeFile)].join("/") & ":"`
* **before** killed · **after** killed
* **red after**
  * LOCATOR: `the identity mapping reproduces a real ct test item id`; `a case declared outside any suite keeps the provider's empty head`; `the identity mapping folds case and blanks the way the surface does`; `the identity mapping strips the selector's ends and collapses runs`
* **disposition** killed by the existing suite.

## M64 — the empty-suite branch is never taken

* **area** `selector/nosuite`
* **replace** `if suite.len == 0: "::" & name`
* **with** `if suite.len < 0: "::" & name`
* **before** survived · **after** survived
* **disposition** **equivalent.** With `suite` empty the other branch computes `"" & "::" & name`, which is the same string as `"::" & name`.
