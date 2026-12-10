# Mutation register — `libs/repro_lock_store`

**What is under test.** `libs/repro_lock_store/src/repro_lock_store.nim`: the
framed lock-record codec, the evidence blob codec, `shasFromBody`, the abstract
`LockStore` defaults, the readability probes, and four of the five backends
(committed-file, git-notes, separate-branch, external-CLI). The git-checkout
backend lives in `repro_cli_support` and is out of scope here.

**The module's tests.** The module has no tests of its own under
`libs/repro_lock_store/`; its behaviour is exercised by the thirteen test
sources that import `repro_lock_store` directly and do not need a built
`repro` binary (binary `EXISTING` below). This change adds four sources under
`libs/repro_lock_store/tests/` (binary `NEW`).

**Result.** 82 mutants. The existing suite killed **16/82
(19.5%)**; 66 survived. With the new cases, **74/82
(90.2%)** are killed when the suite runs as root, and
**77/82 (93.9%)** when it runs as an unprivileged
user (three probes of mode-000 directories cannot be observed by root). 4
survivors are equivalent and 1 is left open, each with its reason in the
table: against the 78 non-equivalent mutants the suite now kills
**98.7%**. No survivor revealed a defect in the module.

Measured on **2026-12-10** against `agents` at `2075be954` (the base of this
change), with the new tests at this change's head.

## How the pass was run

**Textually, one mutant at a time** is how every leg below is defined and how
any one of them is re-measured (next section). Measuring all 82 that way
was not affordable: one rebuild of `EXISTING` costs about thirteen minutes
(`repro_cli_support` alone generates a 47 MB C unit), so the pass used
**mutant schemata** instead. A script built ONE variant of
`repro_lock_store.nim` in which every routine containing a mutation is copied,
the mutant's exact text replacement is applied to the copy, and the original
routine forwards to the copy when the environment variable `REPRO_LS_MUT`
names that mutant. The copied routine is therefore byte-for-byte the textual
mutant's routine; `EXISTING` and `NEW` were each built once against that
variant and run 82 times, one mutant per run, each run under
`timeout 300`. An unmutated run (`REPRO_LS_MUT` empty) of each binary was green
first. No run timed out.

Four legs were also measured **textually** (replace the text, rebuild `NEW`,
run, restore by copy against the recorded hash) to check that the schemata and
the text agree: ML06, ML44, ML60 and ML69 — each went red on exactly the case
the schemata run named.

The source was restored **by file copy against a sha256 recorded first**
(`84cc6ee5…7776`) after every build, and verified byte-identical.

**Root.** The container runs as root, and permission bits do not bind root, so
ML27–ML29 (an existing directory that cannot be listed) can only be observed by
an unprivileged user. `NEW` was additionally run under
`setpriv --reuid=65534 --regid=65534 --clear-groups` (user `nobody`): green
unmutated (every case passing, none skipped), and red under each of ML27, ML28
and ML29 on the case named in the table. Under root that case reports
`[SKIPPED]`.

## How to re-measure one leg

From the repository root, inside the development shell:

```
f=libs/repro_lock_store/src/repro_lock_store.nim
cp $f /tmp/leg.bak && sha256sum $f                     # record first
# apply the replacement below (python3 str.replace, exactly once; not a regex)
nim c --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                           # the named case must FAIL
cp /tmp/leg.bak $f && sha256sum $f                     # must match the first hash
```

| short name | test sources |
|---|---|
| `EXISTING` | `tests/integration/t_team_repo_record_only_no_checkout.nim`, `t_public_committed_team_manifest_personal_db_mixed.nim`, `t_pre_push_consumes_evidence_and_applies_tier_unreachable_policy.nim`, `t_pre_push_auto_publishes_lock_and_skips_when_manifest_dirty_outside_locks.nim`, `t_locked_deps_populated_uniformly_from_lockfile_manifest_and_db.nim`, `t_lock_store_backend_roundtrip_each_backend.nim`, `t_manifest_store_ops_routed_through_interface_not_literals.nim`, `t_external_cli_store_contract_writes_and_reads.nim`, `t_config_layer_determines_tier_not_per_repo_field.nim`, `t_workspace_routes_repo_sets_to_distinct_backends.nim`, `t_gate_consumes_published_evidence_for_unclonable_private_repo.nim`, `t_private_repo_participates_via_evidence_without_source_exposure.nim` (all under `tests/integration/`), and `libs/repro_cli_support/tests/t_lock_record_repo_component_is_one_path_segment.nim` |
| `NEW` | `libs/repro_lock_store/tests/t_lock_store_record_codec_contract.nim`, `t_lock_store_committed_file_contract.nim`, `t_lock_store_git_backends_contract.nim`, `t_lock_store_external_cli_answers_contract.nim` (all under `libs/repro_lock_store/tests/`) |

For the pass, each binary was one module importing its sources, so one build
served every mutant; the counts in the "existing suite" column are `[OK]` /
`[FAILED]` cases across all thirteen sources (35 cases).

## The mutants

The "existing suite" column gives the number of red cases and the first of
them. A case name in *italics* is a case this change adds.


| id | area | mutation | existing suite | with the new cases | disposition |
|---|---|---|---|---|---|
| ML01 | codec | tomlEscape: backslash no longer escaped | survived | killed | killed by new case *names carrying quotes, backslashes, tabs, CR and LF round-trip exactly* |
| ML02 | codec | tomlEscape: double quote no longer escaped | survived | survived | **equivalent** — `decodeRecord` takes the value between the FIRST and LAST quote of the line, so an unescaped inner `"` decodes to the same name; the frame is read by nothing else. |
| ML03 | codec | tomlEscape: newline no longer escaped | survived | killed | killed by new case *names carrying quotes, backslashes, tabs, CR and LF round-trip exactly* |
| ML04 | codec | tomlUnescape: \n decodes to 'n' | survived | killed | killed by new case *names carrying quotes, backslashes, tabs, CR and LF round-trip exactly* |
| ML05 | codec | tomlUnescape: \t decodes to 't' | survived | killed | killed by new case *names carrying quotes, backslashes, tabs, CR and LF round-trip exactly* |
| ML06 | codec | scalar: boundary s.len >= 2 -> > 2 (empty quoted string kept quoted) | survived | killed | killed by new case *an empty name round-trips as the empty string, not as a pair of quotes* |
| ML07 | codec | scalar: quoted value not unescaped | survived | killed | killed by new case *names carrying quotes, backslashes, tabs, CR and LF round-trip exactly* |
| ML08 | codec | encodeRecord: sha line dropped | killed (4) — `t_public_committed_team_manifest_personal_db_mixed` | killed | killed by the existing suite |
| ML09 | codec | encodeRecord: project not escaped | survived | killed | killed by new case *names carrying quotes, backslashes, tabs, CR and LF round-trip exactly* |
| ML10 | codec | decodeRecord: body offset loses the +1 (leading newline kept) | killed (3) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML11 | codec | decodeRecord: unknown schema accepted | survived | killed | killed by new case *a blob whose schema is not the v1 record schema raises StoreError* |
| ML12 | codec | decodeRecord: missing schema accepted | survived | killed | killed by new case *a blob with the marker but no schema line raises StoreError* |
| ML13 | codec | decodeRecord: missing marker accepted (returns empty record) | survived | killed | killed by new case *a blob without the body marker raises StoreError* |
| ML14 | codec | decodeRecord: eq <= 0 -> eq < 0 | survived | survived | **equivalent** — a header line starting with `=` has the empty key, which the `case` ignores either way. |
| ML15 | codec | decodeRecord: repo field written into project | killed (3) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML16 | codec | decodeRecord: header lines not stripped | survived | survived | **equivalent** — `encodeRecord` never emits indentation, and the key and value are stripped separately; an unstripped blank line has no `=` and is skipped by the next check. |
| ML17 | evidence | decodeEvidenceBlob: empty-blob early return dropped | survived | killed | killed by new case *a blank blob decodes to no evidence* |
| ML18 | evidence | decodeEvidenceBlob: blob not stripped | survived | killed | killed by new case *a blank blob decodes to no evidence* |
| ML19 | shas | shasFromBody: flush keeps path without revision (and -> or) | survived | killed | killed by new case *an entry without a revision is dropped, not recorded half-filled* |
| ML20 | shas | shasFromBody: non-repo table header does not flush | survived | killed | killed by new case *a revision under another table is not attributed to the preceding repo* |
| ML21 | shas | shasFromBody: final flush dropped | killed (18) — `t_team_repo_record_only_no_checkout` | killed | killed by the existing suite |
| ML22 | shas | shasFromBody: revision key read as path | killed (18) — `t_team_repo_record_only_no_checkout` | killed | killed by the existing suite |
| ML23 | shas | shasFromBody: [[repo]] header does not flush | survived | killed | killed by new case *every [[repo]] entry is kept, the last one included* |
| ML24 | base | latestLockShas: key of the record dropped | survived | killed | killed by new case *latestLockShas reports the key of the record it decoded* |
| ML25 | base | publishPending base: spoNothing -> spoOk | survived | killed | killed by new case *a medium that writes on putLock has nothing pending to publish* |
| ML26 | base | ok(): outcome spoOk -> spoNothing | killed (19) — `t_team_repo_record_only_no_checkout` | killed | killed by the existing suite |
| ML27 | probe | directoryReadDiagnostic: OSError swallowed | survived | killed (non-root) | killed by new case *an existing but unreadable root or `locks/` subtree is reported, not read as empty* — **as a non-root user only** (see *Root* above) |
| ML28 | probe | storeSubtreeDiagnostic: locks/ subtree not probed | survived | killed (non-root) | killed by new case *an existing but unreadable root or `locks/` subtree is reported, not read as empty* — **as a non-root user only** (see *Root* above) |
| ML29 | probe | storeSubtreeDiagnostic: root readability not probed | survived | killed (non-root) | killed by new case *an existing but unreadable root or `locks/` subtree is reported, not read as empty* — **as a non-root user only** (see *Root* above) |
| ML30 | probe | storeSubtreeDiagnostic: absent root not reported | survived | killed | killed by new case *an absent root is named as absent; a present empty one is readable* |
| ML31 | committed-file | putLock: empty project accepted | survived | killed | killed by new case *an empty project is refused and nothing is written* |
| ML32 | committed-file | putLock: repo checked only as a name, not canonical | killed (1) — `test_ra32_sibling_backends_keep_every_component_inside_the_store` | killed | killed by the existing suite |
| ML33 | committed-file | putLock: per-repo HEAD not updated | killed (8) — `t_team_repo_record_only_no_checkout` | killed | killed by the existing suite |
| ML34 | committed-file | putLock: per-project HEAD not updated | killed (1) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML35 | committed-file | latestLockAny: reads the sha column as repo | killed (1) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML36 | committed-file | latestLockAny: malformed HEAD (parts != 2) not refused | survived | killed | killed by new case *a project pointer that is not `repo<TAB>sha` is not trusted* |
| ML37 | committed-file | putEvidence: key validation dropped | survived | killed | killed by new case *an evidence key that is not a name pair is refused* |
| ML38 | committed-file | getEvidence: always empty | killed (4) — `t_team_repo_record_only_no_checkout` | killed | killed by the existing suite |
| ML39 | committed-file | record path: sha not encoded | survived | killed | killed by new case *a sha spelled like a path stays one file inside its repo directory* |
| ML40 | committed-file | readabilityDiagnostic: always readable | survived | killed | killed by new case *an absent root is named as absent; a present empty one is readable* |
| ML41 | committed-file | storeLocationLabel: empty | survived | killed | killed by new case *the location label is the absolute store root* |
| ML42 | committed-file | latestLock: missing record file not checked | survived | killed | killed by new case *a pointer whose record file is gone reads as no record* |
| ML43 | committed-file | constructor: baseDir not made absolute | survived | killed | killed by new case *the location label is the absolute store root* |
| ML44 | git-notes | putLock: notes add without -f (re-lock at same sha fails) | survived | killed | killed by new case *a re-lock at the same key succeeds again and keeps the latest body* |
| ML45 | git-notes | putLock: latest-any ref not updated | killed (1) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML46 | git-notes | putLock: key validation dropped | survived | killed | killed by new case *a refused key attaches no note* |
| ML47 | git-notes | putLock: update-ref failure ignored | survived | killed | killed by new case *a pointer ref that cannot be updated fails the put* |
| ML48 | git-notes | putLock: notes add failure ignored | survived | killed | killed by new case *a note that cannot be written fails the put and moves no pointer* |
| ML49 | git-notes | putEvidence: no locked commit not refused | survived | killed | killed by new case *evidence for a repo with no locked commit is refused, naming the key* |
| ML50 | git-notes | getEvidence: reads the lock-record notes ref | survived | killed | killed by new case *evidence round-trips on the latest-locked commit* |
| ML51 | git-notes | putEvidence: key validation dropped | survived | survived | **equivalent** — every key the validation refuses spells a ref git cannot resolve (an empty, `.`/`..` or doubled-slash component; measured: `git rev-parse --verify` does not normalise `//`), so the very next check refuses it with spoFailed; only the diagnostic's wording differs. |
| ML52 | git-notes | readabilityDiagnostic: always readable | survived | killed | killed by new case *location label and readability (git-notes)* |
| ML53 | git-notes | latestLockAny reads the per-repo ref of a repo named like the project | survived | killed | killed by new case *latestLockAny resolves the project pointer for a repo not named like the project* |
| ML54 | separate-branch | putLock: per-repo HEAD not committed | killed (2) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML55 | separate-branch | sbCommitFiles: commit has no parent | survived | killed | killed by new case *each write is a child of the previous tip* |
| ML56 | separate-branch | sbCommitFiles: scratch index not seeded from the branch tip | survived | killed | killed by new case *a record for one repo does not displace another repo's* |
| ML57 | separate-branch | sbHashObject: temp blob left in the working tree | survived | killed | killed by new case *the working tree and the real index stay untouched* |
| ML58 | separate-branch | runGit: extraEnv ignored (scratch index -> real index) | survived | killed | killed by new case *the working tree and the real index stay untouched* |
| ML59 | separate-branch | sbCommitFiles: scratch index left behind | survived | survived | **open** — the scratch index file is left under `.git/`. Neither the working tree nor the real index changes and the next write overwrites it, so no documented behaviour differs; whether a stray file under `.git/` is a defect is left to the owner. |
| ML60 | separate-branch | latestLockAny: malformed HEAD not refused | survived | killed | killed by new case *a project pointer on the branch that is not `repo<TAB>sha` is not trusted* |
| ML61 | separate-branch | getEvidence: always empty | survived | killed | killed by new case *evidence round-trips, and a non-name evidence key is refused* |
| ML62 | separate-branch | putEvidence: key validation dropped | survived | killed | killed by new case *evidence round-trips, and a non-name evidence key is refused* |
| ML63 | separate-branch | readabilityDiagnostic: always readable | survived | killed | killed by new case *location label and readability (separate-branch)* |
| ML64 | separate-branch | sbCommitFiles: update-ref failure ignored | survived | killed | killed by new case *a branch ref that cannot be updated fails the put* |
| ML65 | external-cli | putLock: latest-any key not written | killed (2) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML66 | external-cli | putLock: a failed put does not stop / is not reported | survived | killed | killed by new case *a refused put of any of the three keys fails putLock* |
| ML67 | external-cli | ecPutRaw: non-zero exit reported as ok | survived | killed | killed by new case *a refused put of any of the three keys fails putLock; a refused evidence put fails putEvidence* |
| ML68 | external-cli | ecGetRaw: found:false treated as a hit | survived | killed | killed by new case *found:false is a miss even when a value rides along* |
| ML69 | external-cli | ecGetRaw: non-zero, non-3 exit treated as success | survived | killed | killed by new case *a non-zero exit other than 3 is a read error, read as a miss* |
| ML70 | external-cli | ecGetRaw: missing value not checked | survived | killed | killed by new case *found:true without a value is a miss, not an exception* |
| ML71 | external-cli | ecGetRaw: non-object/no-found JSON not refused | survived | killed | killed by new case *an object without `found` is a miss, not an exception* |
| ML72 | external-cli | readabilityDiagnostic: non-executable program accepted | survived | killed | killed by new case *an absent program and a program without an exec bit are named* |
| ML73 | external-cli | readabilityDiagnostic: absent program accepted | survived | killed | killed by new case *an absent program and a program without an exec bit are named* |
| ML74 | external-cli | exec-bit check: and -> or (one missing bit refuses) | survived | killed | killed by new case *a program executable by its owner only is readable* |
| ML75 | external-cli | putEvidence: wrong key (latest pointer) | survived | killed | killed by new case *evidence round-trips under its own key and leaves the lock pointer alone* |
| ML76 | external-cli | getEvidence: always empty | survived | killed | killed by new case *evidence round-trips under its own key and leaves the lock pointer alone* |
| ML77 | external-cli | request JSON: schema field changed | killed (1) — `t_external_cli_store_contract_writes_and_reads` | killed | killed by the existing suite |
| ML78 | external-cli | latestLockAny reads the per-repo pointer of a repo named like the project | survived | killed | killed by new case *latestLockAny reads the project pointer for a repo not named like the project* |
| ML79 | external-cli | putLock: key validation dropped | survived | killed | killed by new case *a key that is not a name triple is refused before the program runs* |
| ML80 | external-cli | storeLocationLabel: empty | survived | killed | killed by new case *the location label is the program's absolute path* |
| ML81 | ids | git-notes backendId changed | killed (1) — `t_lock_store_backend_roundtrip_each_backend` | killed | killed by the existing suite |
| ML82 | ids | separate-branch storeLocationLabel empty | survived | killed | killed by new case *location label and readability (separate-branch)* |

## Equivalent and open survivors, in one place

* **ML02, ML14, ML16** — the record header is read only by `decodeRecord`,
  which takes a value positionally between the outer quotes and strips key and
  value separately, so these changes alter the bytes of a frame without
  altering what any reader gets back from it.
* **ML51** — outcome-equivalent: a git-notes evidence key the validation would
  refuse always spells a ref `git rev-parse --verify` cannot resolve, so the put
  still fails; only the diagnostic's wording changes.
* **ML59 (open)** — the separate-branch scratch index is left under `.git/`.
  It is not in the working tree or the real index and is overwritten by the
  next write, so nothing the module documents changes; whether a stray file
  under `.git/` is a defect is a question for the owner, and no test pins it.

## Exact replacements

Every leg, in the form the re-measure recipe above applies. Each `replace`
text occurs exactly once in the file at the measured commit.

### ML01 — tomlEscape: backslash no longer escaped

* **replace**
  ```nim
      of '\\': result.add("\\\\")
  ```
* **with**
  ```nim
      of '\\': result.add("\\")
  ```

### ML02 — tomlEscape: double quote no longer escaped

* **replace**
  ```nim
      of '"': result.add("\\\"")
  ```
* **with**
  ```nim
      of '"': result.add("\"")
  ```

### ML03 — tomlEscape: newline no longer escaped

* **replace**
  ```nim
      of '\n': result.add("\\n")
  ```
* **with**
  ```nim
      of '\n': result.add("\n")
  ```

### ML04 — tomlUnescape: \n decodes to 'n'

* **replace**
  ```nim
        of 'n': result.add('\n')
  ```
* **with**
  ```nim
        of 'n': result.add('n')
  ```

### ML05 — tomlUnescape: \t decodes to 't'

* **replace**
  ```nim
        of 't': result.add('\t')
  ```
* **with**
  ```nim
        of 't': result.add('t')
  ```

### ML06 — scalar: boundary s.len >= 2 -> > 2 (empty quoted string kept quoted)

* **replace**
  ```nim
    if s.len >= 2 and s[0] == '"' and s[^1] == '"':
  ```
* **with**
  ```nim
    if s.len > 2 and s[0] == '"' and s[^1] == '"':
  ```

### ML07 — scalar: quoted value not unescaped

* **replace**
  ```nim
      tomlUnescape(s[1 ..< s.high])
  ```
* **with**
  ```nim
      s[1 ..< s.high]
  ```

### ML08 — encodeRecord: sha line dropped

* **replace**
  ```nim
    result.add("sha = \"" & tomlEscape(rec.key.sha) & "\"\n")

  ```
* **with** (nothing: the text is deleted)

### ML09 — encodeRecord: project not escaped

* **replace**
  ```nim
    result.add("project = \"" & tomlEscape(rec.key.project) & "\"\n")
  ```
* **with**
  ```nim
    result.add("project = \"" & rec.key.project & "\"\n")
  ```

### ML10 — decodeRecord: body offset loses the +1 (leading newline kept)

* **replace**
  ```nim
    result.body = blob[(markerIdx + recordBodyMarker.len + 1) .. ^1]
  ```
* **with**
  ```nim
    result.body = blob[(markerIdx + recordBodyMarker.len) .. ^1]
  ```

### ML11 — decodeRecord: unknown schema accepted

* **replace**
  ```nim
        if val != StoreRecordSchemaV1:
  ```
* **with**
  ```nim
        if false:
  ```

### ML12 — decodeRecord: missing schema accepted

* **replace**
  ```nim
    if not sawSchema:
      raise
  ```
* **with**
  ```nim
    if false:
      raise
  ```

### ML13 — decodeRecord: missing marker accepted (returns empty record)

* **replace**
  ```nim
    if markerIdx < 0:
      raise newException(StoreError, "store record has no body marker")
  ```
* **with**
  ```nim
    if markerIdx < 0:
      return
  ```

### ML14 — decodeRecord: eq <= 0 -> eq < 0

* **replace**
  ```nim
      if eq <= 0: continue
      let key = line[0 ..< eq].strip()
      let val = scalar(line[eq + 1 .. ^1])
      case key
      of "schema":
  ```
* **with**
  ```nim
      if eq < 0: continue
      let key = line[0 ..< eq].strip()
      let val = scalar(line[eq + 1 .. ^1])
      case key
      of "schema":
  ```

### ML15 — decodeRecord: repo field written into project

* **replace**
  ```nim
      of "repo": result.key.repo = val
  ```
* **with**
  ```nim
      of "repo": result.key.project = val
  ```

### ML16 — decodeRecord: header lines not stripped

* **replace**
  ```nim
    for rawLine in header.splitLines():
      let line = rawLine.strip()
  ```
* **with**
  ```nim
    for rawLine in header.splitLines():
      let line = rawLine
  ```

### ML17 — decodeEvidenceBlob: empty-blob early return dropped

* **replace**
  ```nim
    if trimmed.len == 0: return @[]
  ```
* **with**
  ```nim
    discard
  ```

### ML18 — decodeEvidenceBlob: blob not stripped

* **replace**
  ```nim
    let trimmed = blob.strip()
  ```
* **with**
  ```nim
    let trimmed = blob
  ```

### ML19 — shasFromBody: flush keeps path without revision (and -> or)

* **replace**
  ```nim
      if curPath.len > 0 and curRev.len > 0:
  ```
* **with**
  ```nim
      if curPath.len > 0 or curRev.len > 0:
  ```

### ML20 — shasFromBody: non-repo table header does not flush

* **replace**
  ```nim
      if line.startsWith("[") and line != "[[repo]]":
        flush()
        continue
  ```
* **with**
  ```nim
      if line.startsWith("[") and line != "[[repo]]":
        continue
  ```

### ML21 — shasFromBody: final flush dropped

* **replace**
  ```nim
      else: discard
    flush()

  ```
* **with**
  ```nim
      else: discard

  ```

### ML22 — shasFromBody: revision key read as path

* **replace**
  ```nim
      of "revision": curRev = val
  ```
* **with**
  ```nim
      of "revision": curPath = val
  ```

### ML23 — shasFromBody: [[repo]] header does not flush

* **replace**
  ```nim
      if line == "[[repo]]":
        flush()
        continue
  ```
* **with**
  ```nim
      if line == "[[repo]]":
        continue
  ```

### ML24 — latestLockShas: key of the record dropped

* **replace**
  ```nim
      (shas: shasFromBody(latest.get().body), lockKey: latest.get().key)
  ```
* **with**
  ```nim
      (shas: shasFromBody(latest.get().body), lockKey: StoreLockKey())
  ```

### ML25 — publishPending base: spoNothing -> spoOk

* **replace**
  ```nim
    StorePutResult(outcome: spoNothing)
  ```
* **with**
  ```nim
    StorePutResult(outcome: spoOk)
  ```

### ML26 — ok(): outcome spoOk -> spoNothing

* **replace**
  ```nim
  proc ok*(): StorePutResult = StorePutResult(outcome: spoOk)
  ```
* **with**
  ```nim
  proc ok*(): StorePutResult = StorePutResult(outcome: spoNothing)
  ```

### ML27 — directoryReadDiagnostic: OSError swallowed

* **replace**
  ```nim
    except OSError as err:
      err.msg
    except CatchableError as err:
      err.msg
  ```
* **with**
  ```nim
    except OSError as err:
      ""
    except CatchableError as err:
      err.msg
  ```

### ML28 — storeSubtreeDiagnostic: locks/ subtree not probed

* **replace**
  ```nim
    if dirExists(locksDir):
  ```
* **with**
  ```nim
    if false:
  ```

### ML29 — storeSubtreeDiagnostic: root readability not probed

* **replace**
  ```nim
    if rootDiag.len > 0:
  ```
* **with**
  ```nim
    if false:
  ```

### ML30 — storeSubtreeDiagnostic: absent root not reported

* **replace**
  ```nim
    if not dirExists(root):
      return label & " does not exist: " & root
  ```
* **with**
  ```nim
    if false:
      return label & " does not exist: " & root
  ```

### ML31 — putLock: empty project accepted

* **replace**
  ```nim
      if not isLockPathName(rec.key.project) or not isLockPathName(rec.key.sha) or
          not isCanonicalRepoName(rec.key.repo):
        return failed("lock store key
  ```
* **with**
  ```nim
      if not isLockPathName(rec.key.sha) or
          not isCanonicalRepoName(rec.key.repo):
        return failed("lock store key
  ```

### ML32 — putLock: repo checked only as a name, not canonical

* **replace**
  ```nim
      if not isLockPathName(rec.key.project) or not isLockPathName(rec.key.sha) or
          not isCanonicalRepoName(rec.key.repo):
        return failed("lock store key
  ```
* **with**
  ```nim
      if not isLockPathName(rec.key.project) or not isLockPathName(rec.key.sha) or
          not isLockPathName(rec.key.repo):
        return failed("lock store key
  ```

### ML33 — putLock: per-repo HEAD not updated

* **replace**
  ```nim
      writeFile(cfRepoDir(s, rec.key.project, rec.key.repo) / "HEAD",
        rec.key.sha & "\n")
  ```
* **with**
  ```nim
      discard
  ```

### ML34 — putLock: per-project HEAD not updated

* **replace**
  ```nim
      writeFile(projDir / "HEAD", rec.key.repo & "\t" & rec.key.sha & "\n")
  ```
* **with**
  ```nim
      discard projDir
  ```

### ML35 — latestLockAny: reads the sha column as repo

* **replace**
  ```nim
    if parts.len != 2: return none(StoreLockRecord)
    latestLock(s, project, parts[0])

  method putEvidence*(s: CommittedFileLockStore
  ```
* **with**
  ```nim
    if parts.len != 2: return none(StoreLockRecord)
    latestLock(s, project, parts[1])

  method putEvidence*(s: CommittedFileLockStore
  ```

### ML36 — latestLockAny: malformed HEAD (parts != 2) not refused

* **replace**
  ```nim
    if parts.len != 2: return none(StoreLockRecord)
    latestLock(s, project, parts[0])

  method putEvidence*(s: CommittedFileLockStore
  ```
* **with**
  ```nim
    if parts.len < 1: return none(StoreLockRecord)
    latestLock(s, project, parts[0])

  method putEvidence*(s: CommittedFileLockStore
  ```

### ML37 — putEvidence: key validation dropped

* **replace**
  ```nim
      if not isLockPathName(project) or not isCanonicalRepoName(repo):
        return failed("evidence key is not a canonical (project, repo) name " &
  ```
* **with**
  ```nim
      if false:
        return failed("evidence key is not a canonical (project, repo) name " &
  ```

### ML38 — getEvidence: always empty

* **replace**
  ```nim
    let path = cfEvidencePath(s, project, repo)
    if not fileExists(path): return @[]
  ```
* **with**
  ```nim
    let path = cfEvidencePath(s, project, repo)
    if true: return @[]
  ```

### ML39 — record path: sha not encoded

* **replace**
  ```nim
    cfRepoDir(s, k.project, k.repo) / (encodeLockPathSegment(k.sha) & ".rec")
  ```
* **with**
  ```nim
    cfRepoDir(s, k.project, k.repo) / (k.sha & ".rec")
  ```

### ML40 — readabilityDiagnostic: always readable

* **replace**
  ```nim
    storeSubtreeDiagnostic(s.baseDir, "committed-file lock store directory")
  ```
* **with**
  ```nim
    ""
  ```

### ML41 — storeLocationLabel: empty

* **replace**
  ```nim
  method storeLocationLabel*(s: CommittedFileLockStore): string = s.baseDir
  ```
* **with**
  ```nim
  method storeLocationLabel*(s: CommittedFileLockStore): string = ""
  ```

### ML42 — latestLock: missing record file not checked

* **replace**
  ```nim
    let recPath = cfRecordPath(s, StoreLockKey(project: project, repo: repo, sha: sha))
    if not fileExists(recPath): return none(StoreLockRecord)
  ```
* **with**
  ```nim
    let recPath = cfRecordPath(s, StoreLockKey(project: project, repo: repo, sha: sha))
  ```

### ML43 — constructor: baseDir not made absolute

* **replace**
  ```nim
    CommittedFileLockStore(baseDir: absolutePath(baseDir))
  ```
* **with**
  ```nim
    CommittedFileLockStore(baseDir: baseDir)
  ```

### ML44 — putLock: notes add without -f (re-lock at same sha fails)

* **replace**
  ```nim
      lockStoreNotesRef, "add", "-f", "-m", blob, rec.key.sha])
  ```
* **with**
  ```nim
      lockStoreNotesRef, "add", "-m", blob, rec.key.sha])
  ```

### ML45 — putLock: latest-any ref not updated

* **replace**
  ```nim
    for refName in [gnLatestRef(rec.key.project, rec.key.repo),
                    gnLatestAnyRef(rec.key.project)]:
  ```
* **with**
  ```nim
    for refName in [gnLatestRef(rec.key.project, rec.key.repo)]:
  ```

### ML46 — putLock: key validation dropped

* **replace**
  ```nim
    if not isLockPathName(rec.key.project) or not isLockPathName(rec.key.sha) or
        not isCanonicalRepoName(rec.key.repo):
      return failed("lock store key is not a canonical (project, repo, sha) " &
        "name triple (project='" & rec.key.project & "' repo='" &
        rec.key.repo & "' sha='" & rec.key.sha & "')")
    let blob = encodeRecord(rec)
    # Overwrite
  ```
* **with**
  ```nim
    let blob = encodeRecord(rec)
    # Overwrite
  ```

### ML47 — putLock: update-ref failure ignored

* **replace**
  ```nim
      if upd.code != 0:
        return failed("git update-ref " & refName
  ```
* **with**
  ```nim
      if false:
        return failed("git update-ref " & refName
  ```

### ML48 — putLock: notes add failure ignored

* **replace**
  ```nim
    if add.code != 0:
      return failed("git notes add failed: " & add.output.strip())
  ```
* **with**
  ```nim
    if false:
      return failed("git notes add failed: " & add.output.strip())
  ```

### ML49 — putEvidence: no locked commit not refused

* **replace**
  ```nim
    if rev.code != 0:
      return failed("no locked commit to attach evidence to for " &
  ```
* **with**
  ```nim
    if false:
      return failed("no locked commit to attach evidence to for " &
  ```

### ML50 — getEvidence: reads the lock-record notes ref

* **replace**
  ```nim
    let show = runGit(s.gitBin, ["-C", s.repoPath, "notes", "--ref",
      gnEvidenceNotesRef(), "show", commit])
  ```
* **with**
  ```nim
    let show = runGit(s.gitBin, ["-C", s.repoPath, "notes", "--ref",
      lockStoreNotesRef, "show", commit])
  ```

### ML51 — putEvidence: key validation dropped

* **replace**
  ```nim
    if not isLockPathName(project) or not isCanonicalRepoName(repo):
      return failed("evidence key is not a canonical (project, repo) name pair " &
        "(project='" & project & "' repo='" & repo & "')")
    let rev = runGit
  ```
* **with**
  ```nim
    let rev = runGit
  ```

### ML52 — readabilityDiagnostic: always readable

* **replace**
  ```nim
    storeSubtreeDiagnostic(s.repoPath, "git-notes lock store repository")
  ```
* **with**
  ```nim
    ""
  ```

### ML53 — latestLockAny reads the per-repo ref of a repo named like the project

* **replace**
  ```nim
    gnReadNoteAt(s, gnLatestAnyRef(project))
  ```
* **with**
  ```nim
    gnReadNoteAt(s, gnLatestRef(project, project))
  ```

### ML54 — putLock: per-repo HEAD not committed

* **replace**
  ```nim
      (sbRepoDir(rec.key.project, rec.key.repo) & "/HEAD",
       rec.key.sha & "\n"),

  ```
* **with** (nothing: the text is deleted)

### ML55 — sbCommitFiles: commit has no parent

* **replace**
  ```nim
      if parent.len > 0:
        commitArgs.add("-p"); commitArgs.add(parent)
  ```
* **with**
  ```nim
      if false:
        commitArgs.add("-p"); commitArgs.add(parent)
  ```

### ML56 — sbCommitFiles: scratch index not seeded from the branch tip

* **replace**
  ```nim
        let readTree = runGit(s.gitBin,
          ["-C", s.repoPath, "read-tree", parent], env)
  ```
* **with**
  ```nim
        let readTree = (code: 0, output: "")
  ```

### ML57 — sbHashObject: temp blob left in the working tree

* **replace**
  ```nim
    finally:
      if fileExists(tmp): removeFile(tmp)
  ```
* **with**
  ```nim
    finally:
      discard
  ```

### ML58 — runGit: extraEnv ignored (scratch index -> real index)

* **replace**
  ```nim
    for (k, v) in extraEnv: env[k] = v
  ```
* **with**
  ```nim
    discard extraEnv
  ```

### ML59 — sbCommitFiles: scratch index left behind

* **replace**
  ```nim
    finally:
      if fileExists(scratchIndex): removeFile(scratchIndex)
  ```
* **with**
  ```nim
    finally:
      discard
  ```

### ML60 — latestLockAny: malformed HEAD not refused

* **replace**
  ```nim
    let parts = head.get().strip().split('\t')
    if parts.len != 2: return none(StoreLockRecord)
  ```
* **with**
  ```nim
    let parts = head.get().strip().split('\t')
    if parts.len < 1: return none(StoreLockRecord)
  ```

### ML61 — getEvidence: always empty

* **replace**
  ```nim
    let blob = sbShow(s, sbEvidencePath(project, repo))
    if blob.isNone: return @[]
  ```
* **with**
  ```nim
    let blob = sbShow(s, sbEvidencePath(project, repo))
    if true: return @[]
  ```

### ML62 — putEvidence: key validation dropped

* **replace**
  ```nim
      return failed("evidence key is not a canonical (project, repo) name pair " &
        "(project='" & project & "' repo='" & repo & "')")
    sbCommitFiles
  ```
* **with**
  ```nim
      discard
    sbCommitFiles
  ```

### ML63 — readabilityDiagnostic: always readable

* **replace**
  ```nim
    storeSubtreeDiagnostic(s.repoPath, "separate-branch lock store repository")
  ```
* **with**
  ```nim
    ""
  ```

### ML64 — sbCommitFiles: update-ref failure ignored

* **replace**
  ```nim
      if updRef.code != 0:
  ```
* **with**
  ```nim
      if false:
  ```

### ML65 — putLock: latest-any key not written

* **replace**
  ```nim
    for key in [ecKeyRecord(rec.key), ecKeyLatest(rec.key.project, rec.key.repo),
                ecKeyLatestAny(rec.key.project)]:
  ```
* **with**
  ```nim
    for key in [ecKeyRecord(rec.key), ecKeyLatest(rec.key.project, rec.key.repo)]:
  ```

### ML66 — putLock: a failed put does not stop / is not reported

* **replace**
  ```nim
      if r.outcome != spoOk: return r
  ```
* **with**
  ```nim
      discard r
  ```

### ML67 — ecPutRaw: non-zero exit reported as ok

* **replace**
  ```nim
    if code != 0:
      return failed("external-cli put '" & key
  ```
* **with**
  ```nim
    if false:
      return failed("external-cli put '" & key
  ```

### ML68 — ecGetRaw: found:false treated as a hit

* **replace**
  ```nim
    if not node["found"].getBool(): return none(string)
  ```
* **with**
  ```nim
    discard
  ```

### ML69 — ecGetRaw: non-zero, non-3 exit treated as success

* **replace**
  ```nim
    if code != 0: return none(string)
  ```
* **with**
  ```nim
    discard
  ```

### ML70 — ecGetRaw: missing value not checked

* **replace**
  ```nim
    if not node.hasKey("value"): return none(string)
  ```
* **with**
  ```nim
    discard
  ```

### ML71 — ecGetRaw: non-object/no-found JSON not refused

* **replace**
  ```nim
    if node.kind != JObject or not node.hasKey("found"): return none(string)
  ```
* **with**
  ```nim
    discard
  ```

### ML72 — readabilityDiagnostic: non-executable program accepted

* **replace**
  ```nim
        if fpUserExec notin perms and fpGroupExec notin perms and
            fpOthersExec notin perms:
  ```
* **with**
  ```nim
        if false:
  ```

### ML73 — readabilityDiagnostic: absent program accepted

* **replace**
  ```nim
    if not fileExists(s.program):
      return "external-cli
  ```
* **with**
  ```nim
    if false:
      return "external-cli
  ```

### ML74 — exec-bit check: and -> or (one missing bit refuses)

* **replace**
  ```nim
        if fpUserExec notin perms and fpGroupExec notin perms and
            fpOthersExec notin perms:
  ```
* **with**
  ```nim
        if fpUserExec notin perms or fpGroupExec notin perms or
            fpOthersExec notin perms:
  ```

### ML75 — putEvidence: wrong key (latest pointer)

* **replace**
  ```nim
    ecPutRaw(s, ecKeyEvidence(project, repo), encodeEvidenceBlob(ev))
  ```
* **with**
  ```nim
    ecPutRaw(s, ecKeyLatest(project, repo), encodeEvidenceBlob(ev))
  ```

### ML76 — getEvidence: always empty

* **replace**
  ```nim
    let v = ecGetRaw(s, ecKeyEvidence(project, repo))
    if v.isNone: return @[]
  ```
* **with**
  ```nim
    let v = ecGetRaw(s, ecKeyEvidence(project, repo))
    if true: return @[]
  ```

### ML77 — request JSON: schema field changed

* **replace**
  ```nim
      "schema": ExternalCliContractSchemaV1,
      "op": "put",
  ```
* **with**
  ```nim
      "schema": "v0",
      "op": "put",
  ```

### ML78 — latestLockAny reads the per-repo pointer of a repo named like the project

* **replace**
  ```nim
    let v = ecGetRaw(s, ecKeyLatestAny(project))
  ```
* **with**
  ```nim
    let v = ecGetRaw(s, ecKeyLatest(project, project))
  ```

### ML79 — putLock: key validation dropped

* **replace**
  ```nim
    # the injectivity gap this validation does NOT close.
    if not isLockPathName(rec.key.project)
  ```
* **with**
  ```nim
    # the injectivity gap this validation does NOT close.
    if false and not isLockPathName(rec.key.project)
  ```

### ML80 — storeLocationLabel: empty

* **replace**
  ```nim
  method storeLocationLabel*(s: ExternalCliLockStore): string = s.program
  ```
* **with**
  ```nim
  method storeLocationLabel*(s: ExternalCliLockStore): string = ""
  ```

### ML81 — git-notes backendId changed

* **replace**
  ```nim
  method backendId*(s: GitNotesLockStore): string = "git-notes"
  ```
* **with**
  ```nim
  method backendId*(s: GitNotesLockStore): string = "notes"
  ```

### ML82 — separate-branch storeLocationLabel empty

* **replace**
  ```nim
  method storeLocationLabel*(s: SeparateBranchLockStore): string = s.repoPath
  ```
* **with**
  ```nim
  method storeLocationLabel*(s: SeparateBranchLockStore): string = ""
  ```
