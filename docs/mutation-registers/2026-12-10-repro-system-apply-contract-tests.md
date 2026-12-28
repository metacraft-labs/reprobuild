# Mutation register — `libs/repro_system_apply` contract tests

**What is under test.** The system-scope configuration library: the DSL
parser (`dsl.nim`), the lowering pass (`lower.nim`), the plan-apply-record
pipeline (`pipeline.nim`), the GRUB menu generator (`grub.nim`), the apply
lock (`locks.nim`) and the structured diagnostics (`errors.nim`). The
behaviour each mutant changes is one that `docs/reproos-config-dsl.md` or
the library's own doc comments promise.

**Why this register exists.** A mutation summary is a claim about what a
suite can detect. Before this change, the module's four test files killed
21 of 124 small mutants: they pin the sample fixture and the headline
error classes, and almost nothing about individual forms, the diff
details, the manifest round-trip, the rendered `/etc` files, repair or
the lock. Four contract test files close that gap. Every leg below is
reproducible from this file alone.

**How the pass was run.** Hand-rolled (the repository has no mutation
tool for Nim). One mutant at a time:

1. record the SHA-256 of the target file;
2. replace the exact text below with the exact replacement (a plain
   string replace that must match exactly once, never a regex);
3. rebuild every test binary of the module (`nim c` from the repository
   root, no extra flags; each test file is its own binary);
4. run each binary under `timeout 90`; the mutant is **killed** if any
   binary exits non-zero, **survived** otherwise;
5. restore the target by writing back the bytes read in step 1 and check
   the SHA-256 equals the one recorded in step 1.

Restoration is by byte copy against a recorded hash, never by
re-editing. All 248 restores (two passes) matched their recorded hash.

**How to re-measure one leg.** From the repository root, inside the dev
shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 string replace, not a regex)
nim c --out:/tmp/leg-bin <test source>
timeout 90 /tmp/leg-bin                                 # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
nim c --out:/tmp/leg-bin <test source> && /tmp/leg-bin  # green again
```

Test sources (`libs/repro_system_apply/tests/`):

| file | cases | added here |
|---|---|---|
| `t_b1_dsl_parse.nim` | 12 | no |
| `t_b1_dsl_composition.nim` | 8 | no |
| `t_b1_dsl_lowering.nim` | 10 | no |
| `t_b2_pipeline.nim` | 15 | no |
| `t_b1_dsl_surface_contract.nim` | 23 | yes |
| `t_b1_lowering_contract.nim` | 10 | yes |
| `t_b2_plan_and_manifest_contract.nim` | 13 | yes |
| `t_b2_state_dir_contract.nim` | 17 | yes |

Both passes were measured on **2026-12-10** against `agents` at
`2075be954`: "before" with the first four files, "after" with all eight.
The source tree was identical in both; only the test set differs.

**Timeouts.** Three mutants are killed by the binary not finishing:
`K01` (the lock never times out, so `a held lock makes a second
acquisition time out with ESystemApplyBusy` waits forever), and `P38` /
`K02` (the lock is never released, so the next apply waits out the 30 s
default and raises `ESystemApplyBusy`). None of the tests measures time:
each asserts an outcome that the unmutated code reaches at once.

## Equivalent mutants

| mutant | why no test can observe it |
|---|---|
| `L02` | Edge ids stay unique within a graph either way: packages are deduplicated by name before ids are derived, so a Tier 1 and a Tier 2 package of one name never coexist, and every consumer keys on `(kind, primaryKey)`. |
| `G09` | A plain file whose name parses as an integer is still skipped: `<file>/manifest.txt` cannot exist, so the manifest check that follows drops it. |
| `K05` | `tryAcquireOnce` and `ensureLocksDir` both create missing parents recursively, so pre-creating the state directory changes nothing observable. |

## Defects observed, not fixed here

The pass and the tests written for it surfaced these. They are recorded
for the owners; no production code changed in this work, and no test
asserts the current (wrong) behaviour.

1. **Edge ids collide for package names that differ only in punctuation.**
   `sanitizeIdSegment` (`lower.nim`) maps `/ \ : @` and space to `_` and
   drops every other non-identifier character, so `package("a/b")` and
   `package("a_b")` both get edge id `pkg-std:a_b` (and `a=b` / `ab`
   collide the same way). The "edge ids are unique across the graph"
   property holds only for the sample fixture.
2. **An empty `system` block never records a generation.**
   `manifestsAreEquivalent` (`pipeline.nim`) finds the empty desired
   manifest equivalent to the empty "no previous generation" manifest,
   so `planApplyRecord` on a fresh state directory returns generation 0
   and a `generations/0` directory that does not exist.
3. **Duplicate users or mounts handed to `lower()` are rendered twice.**
   `emitEtcSkeletonEdge` keeps the last record per key but appends the
   key once per occurrence, so two `bob` users render as
   `bob||zsh|||;bob||zsh|||` with `userCount = 2` (mounts likewise).
   The parser deduplicates both, so only direct API callers reach it;
   units and packages are deduplicated correctly.
4. **Text after a closing quote is silently ignored.**
   `password_hash = "x" trailing garbage` parses as `x`; the reference
   says anything the parser cannot interpret is rejected.
5. **The reference promises behaviour the code does not have.**
   `docs/reproos-config-dsl.md` says a user without `uid` gets one
   assigned and persisted, that `/etc/shadow` is rendered, and that the
   indent width is auto-detected; `renderEtcPasswd` writes an empty UID
   field, no `shadow` file is written, and the parser uses a fixed
   two-space step.

## Results

| pass | tests | mutants | killed | survived | equivalent (of survived) | kill rate | kill rate excluding equivalents |
|---|---|---|---|---|---|---|---|
| before | 4 files | 124 | 21 | 103 | 3 | 16.9% | 17.4% |
| after | 8 files | 124 | 121 | 3 | 3 | 97.6% | 100.0% |

## Rows whose source text has changed

The table below stays as measured on 2026-12-10. `confirmStagedGeneration`,
the write of `staged-next` and GRUB's `linux` line were rewritten later,
when `confirm` began to compare the staged generation with the one that
booted. The text of `P29`, `P30`, `P39` and `G10` no longer matches the
source, so those four rows cannot be re-measured from here.

## Every mutant

Columns: the target file under `libs/repro_system_apply/src/repro_system_apply/`;
the exact text replaced and its replacement, where `⏎` stands for a newline
and leading spaces are part of the text; the result before
and after; and one case that goes red (the first in the new files when the
mutant survived before).

| id | file | replace | with | before | after | a red case |
|---|---|---|---|---|---|---|
| D01 | `dsl.nim` | `    elif c == '#' and not inStr:⏎      return s[0 ..< i]` | `    elif c == '#':⏎      return s[0 ..< i]` | survived | killed | `t_b1_dsl_surface_contract`: a `#` inside a quoted value is data, not a comment |
| D02 | `dsl.nim` | `      of '"': buf.add '"'⏎` | `      of '"': buf.add '\\'⏎` | survived | killed | `t_b1_dsl_surface_contract`: escaped quote and escaped backslash decode inside string literals |
| D03 | `dsl.nim` | `  while i < s.len and s[i] in {'A'..'Z', 'a'..'z', '0'..'9', '_'}:` | `  while i < s.len and s[i] in {'A'..'Z', 'a'..'z', '_'}:` | survived | killed | `t_b1_dsl_surface_contract`: identifiers may contain digits after the first character |
| D04 | `dsl.nim` | `    elif c == ',' and depth == 0:⏎      let t = cur.strip()` | `    elif c == ',':⏎      let t = cur.strip()` | killed | killed | `t_b1_dsl_composition`: imported module's packages compose into the parent (+38 more) |
| D05 | `dsl.nim` | `  if distro notin KnownForeignDistros:⏎    raiseUnknownForeignDistro` | `  if false:⏎    raiseUnknownForeignDistro` | killed | killed | `t_b1_dsl_parse`: unknown foreign-package distro raises EUnknownForeignDistro |
| D06 | `dsl.nim` | `  if segs.len < 3:` | `  if segs.len < 2:` | survived | killed | `t_b1_dsl_surface_contract`: a snapshot with only two segments is malformed |
| D07 | `dsl.nim` | `  for s in segs:⏎    if s.len == 0:⏎      raiseMalformedSnapshot(configPath, snapshot, line)⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: a snapshot with an empty segment is malformed |
| D08 | `dsl.nim` | `  if snapshot.len == 0:⏎    raiseMissingRequiredField(configPath, "package", name, "snapshot", line)⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: a Tier 3 package without a snapshot reports the missing field |
| D09 | `dsl.nim` | `        let o = opt.strip()⏎        if o.len > 0:⏎          options.add o` | `        let o = opt.strip()⏎        options.add o` | survived | killed | `t_b1_dsl_surface_contract`: every mount field is parsed; empty option items are dropped |
| D10 | `dsl.nim` | `    of "dump":⏎      dump = parseInt(val)` | `    of "dump":⏎      pass = parseInt(val)` | survived | killed | `t_b1_dsl_surface_contract`: every mount field is parsed; empty option items are dropped |
| D11 | `dsl.nim` | `  if source.len == 0:⏎    raiseMissingRequiredField(configPath, "mount"` | `  if false:⏎    raiseMissingRequiredField(configPath, "mount"` | killed | killed | `t_b1_dsl_parse`: missing required mount source raises EMissingRequiredField |
| D12 | `dsl.nim` | `  if fstype.len == 0:⏎    raiseMissingRequiredField` | `  if false:⏎    raiseMissingRequiredField` | survived | killed | `t_b1_dsl_surface_contract`: a mount without fstype reports the missing field by name |
| D13 | `dsl.nim` | `  if fstype notin KnownFstypes:` | `  if false:` | killed | killed | `t_b1_dsl_parse`: unknown fstype raises EUnknownFstype |
| D14 | `dsl.nim` | `      if stem.len == 0:⏎        return false⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: a unit name that is only a suffix is rejected |
| D15 | `dsl.nim` | `        if head.len == 0:⏎          return false⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: a template unit needs a name before the `@` |
| D16 | `dsl.nim` | `        outUser.groups.add g⏎` | `        discard g⏎` | killed | killed | `t_b1_dsl_composition`: parent overrides imported users by name (last-write-wins) (+3 more) |
| D17 | `dsl.nim` | `      outUser.uid = some(parseInt(val))` | `      discard parseInt(val)` | survived | killed | `t_b1_dsl_surface_contract`: every user field is parsed (+1 more) |
| D18 | `dsl.nim` | `      outUser.homeDir = hd⏎` | `      discard hd⏎` | survived | killed | `t_b1_dsl_surface_contract`: every user field is parsed (+1 more) |
| D19 | `dsl.nim` | `  if outUser.shell.len == 0:` | `  if false:` | killed | killed | `t_b1_dsl_parse`: missing user shell raises EMissingRequiredField |
| D20 | `dsl.nim` | `                    of "mask": svsMasked` | `                    of "mask": svsDisabled` | survived | killed | `t_b1_dsl_surface_contract`: enable / disable / mask map to their own states (+2 more) |
| D21 | `dsl.nim` | `                    of "disable": svsDisabled` | `                    of "disable": svsEnabled` | killed | killed | `t_b1_dsl_lowering`: unit-graph snapshot edge encodes every service (+4 more) |
| D22 | `dsl.nim` | `            cfg.users[j] = u⏎` | `            discard j⏎` | killed | killed | `t_b1_dsl_composition`: parent overrides imported users by name (last-write-wins) |
| D23 | `dsl.nim` | `            cfg.services[j] = s⏎` | `            discard j⏎` | survived | killed | `t_b1_dsl_surface_contract`: parent redeclarations of a service and a mount replace the import's |
| D24 | `dsl.nim` | `            cfg.mounts[j] = m⏎` | `            discard j⏎` | survived | killed | `t_b1_dsl_surface_contract`: parent redeclarations of a service and a mount replace the import's |
| D25 | `dsl.nim` | `  if parent.kernel.isEmpty and not child.kernel.isEmpty:` | `  if not child.kernel.isEmpty:` | survived | killed | `t_b1_dsl_surface_contract`: kernel, cmdline, packages and services declared BEFORE `imports:` still win |
| D26 | `dsl.nim` | `  if parent.kernelCmdline.isEmpty and not child.kernelCmdline.isEmpty:` | `  if not child.kernelCmdline.isEmpty:` | survived | killed | `t_b1_dsl_surface_contract`: kernel, cmdline, packages and services declared BEFORE `imports:` still win |
| D27 | `dsl.nim` | `    if p.name notin existingPkgs:⏎      parent.packages.add p` | `    if true:⏎      parent.packages.add p` | survived | killed | `t_b1_dsl_surface_contract`: kernel, cmdline, packages and services declared BEFORE `imports:` still win |
| D28 | `dsl.nim` | `    if s.unit notin existingSvcs:` | `    if true:` | survived | killed | `t_b1_dsl_surface_contract`: kernel, cmdline, packages and services declared BEFORE `imports:` still win |
| D29 | `dsl.nim` | `          cycle.add absResolved⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: a circular import reports the whole stack, closing on the repeated file |
| D30 | `dsl.nim` | `        if not fileExists(extendedPath(absResolved)):⏎          raiseImportNotFound` | `        if false:⏎          raiseImportNotFound` | killed | killed | `t_b1_dsl_parse`: non-existent import raises EImportNotFound (+1 more) |
| D31 | `dsl.nim` | `      if systemIdx >= 0:⏎        raiseUnstructured` | `      if false:⏎        raiseUnstructured` | survived | killed | `t_b1_dsl_surface_contract`: a second `system` header is rejected at its own line |
| D32 | `dsl.nim` | `           s.startsWith("from ") or s.startsWith("include "):` | `           s.startsWith("include "):` | survived | killed | `t_b1_dsl_surface_contract`: `import`, `from` and `include` lines above the header are tolerated |
| D33 | `dsl.nim` | `    outRef = PackageRef(tier: ptStandaloneBinary, name: name,` | `    outRef = PackageRef(tier: ptFromSource, name: name,` | survived | killed | `t_b1_dsl_surface_contract`: package("<name>") is a Tier 2 standalone binary (+1 more) |
| D34 | `dsl.nim` | `  if name.len == 0:⏎    raiseUnstructured` | `  if false:⏎    raiseUnstructured` | killed | killed | `t_b1_dsl_parse`: anonymous system header raises EUnstructured |
| D35 | `dsl.nim` | `     inner[expectedKeyword.len] in {' ', '\t'}:` | `     true:` | survived | killed | `t_b1_dsl_surface_contract`: a section keyword followed by more letters is not that section |
| D36 | `dsl.nim` | `      cfg.kernel = KernelRef(name: kid,⏎        sourceFile: configPath, sourceLine: i + 1)` | `      cfg.kernel = KernelRef(name: kid,⏎        sourceFile: configPath, sourceLine: i)` | survived | killed | `t_b1_dsl_surface_contract`: the kernel records the 1-based line it was declared on |
| D37 | `dsl.nim` | `      if val.contains(']'):⏎        inc i⏎      else:⏎        var j = i + 1⏎        while j < lines.len and not lines[j].contains(']'):⏎          inc j⏎        i = j + 1⏎    of "packages":` | `      if val.contains(']'):⏎        inc i⏎      else:⏎        var j = i + 1⏎        while j < lines.len and not lines[j].contains(']'):⏎          inc j⏎        i = j⏎    of "packages":` | killed | killed | `t_b1_dsl_composition`: imported module's packages compose into the parent (+27 more) |
| D38 | `dsl.nim` | `    if c == '"' and (i == 0 or s[i-1] != '\\'):⏎      inStr = not inStr⏎    elif c == '#' and not inStr:` | `    if false:⏎      inStr = not inStr⏎    elif c == '#' and not inStr:` | survived | killed | `t_b1_dsl_surface_contract`: a `#` inside a quoted value is data, not a comment |
| D40 | `dsl.nim` | `        let resolved = if isAbsolute(imp): imp else: baseDir / imp` | `        let resolved = imp` | killed | killed | `t_b1_dsl_composition`: imported module's packages compose into the parent (+34 more) |
| L01 | `lower.nim` | `      result.add '_'⏎` | `      discard⏎` | survived | killed | `t_b1_lowering_contract`: edge ids stay unique for package names that differ only by punctuation |
| L02 | `lower.nim` | `    "pkg-std:" & sanitizeIdSegment(primaryKey)` | `    "pkg-src:" & sanitizeIdSegment(primaryKey)` | survived | survived | equivalent (above) |
| L03 | `lower.nim` | `  $ord(e.kind) & ":" & e.edgeId` | `  e.edgeId` | killed | killed | `t_b1_dsl_lowering`: edges are sorted deterministically by (kind, edgeId) |
| L04 | `lower.nim` | `  for p in cfg.packages:⏎    byName[p.name] = p⏎` | `  for p in cfg.packages:⏎    if p.name notin byName: byName[p.name] = p⏎` | survived | killed | `t_b1_lowering_contract`: a parent's package redeclaration replaces the import's (last write wins) |
| L05 | `lower.nim` | `  units.sort()⏎` | *(deleted)* | survived | killed | `t_b1_lowering_contract`: the whole serialized graph is byte-identical (+1 more) |
| L06 | `lower.nim` | `  payload["count"] = $units.len` | `  payload["count"] = $cfg.services.len` | survived | killed | `t_b1_lowering_contract`: duplicate users and services handed to lower() resolve to the last one |
| L07 | `lower.nim` | `  if cfg.users.len == 0 and cfg.mounts.len == 0 and⏎     cfg.kernelCmdline.isEmpty:` | `  if cfg.users.len == 0 and cfg.mounts.len == 0:` | survived | killed | `t_b1_lowering_contract`: a config whose only /etc input is the kernel cmdline still gets a skeleton |
| L08 | `lower.nim` | `    groupsCopy.sort()⏎` | *(deleted)* | survived | killed | `t_b1_lowering_contract`: the whole serialized graph is byte-identical (+1 more) |
| L09 | `lower.nim` | `    let optStr = if opts.len > 0: opts.join(",") else: "defaults"` | `    let optStr = opts.join(",")` | survived | killed | `t_b1_lowering_contract`: units, users, groups, mounts and options are each rendered sorted |
| L10 | `lower.nim` | `    opts.sort()⏎` | *(deleted)* | survived | killed | `t_b1_lowering_contract`: the whole serialized graph is byte-identical |
| L11 | `lower.nim` | `    keys.sort()⏎` | *(deleted)* | survived | killed | `t_b1_lowering_contract`: payload keys are serialized in alphabetical order |
| L12 | `lower.nim` | `    if e.kind == kind and e.primaryKey == primaryKey:` | `    if e.kind == kind:` | survived | killed | `t_b1_lowering_contract`: findEdge matches on the primary key, not just the kind |
| L13 | `lower.nim` | `    if e.kind == kind:⏎      result.add e` | `    if e.kind != kind:⏎      result.add e` | killed | killed | `t_b1_dsl_lowering`: kernel-cmdline edge payload joins parts space-separated (+10 more) |
| L14 | `lower.nim` | `  userNames.sort()⏎` | *(deleted)* | survived | killed | `t_b1_lowering_contract`: the whole serialized graph is byte-identical (+2 more) |
| L15 | `lower.nim` | `  mountPoints.sort()⏎` | *(deleted)* | survived | killed | `t_b1_lowering_contract`: the whole serialized graph is byte-identical (+1 more) |
| L16 | `lower.nim` | `  payload["parts"] = cfg.kernelCmdline.parts.join(" ")` | `  payload["parts"] = cfg.kernelCmdline.parts.join(",")` | survived | killed | `t_b1_lowering_contract`: a config whose only /etc input is the kernel cmdline still gets a skeleton |
| L17 | `lower.nim` | `    if p.snapshot.len > 0:⏎      payload["snapshot"] = p.snapshot⏎` | *(deleted)* | killed | killed | `t_b1_dsl_composition`: lowered graph reflects the merged config (+2 more) |
| L18 | `lower.nim` | `  for u in cfg.users:⏎    byName[u.name] = u⏎    userNames.add u.name` | `  for u in cfg.users:⏎    if u.name in byName: continue⏎    byName[u.name] = u⏎    userNames.add u.name` | survived | killed | `t_b1_lowering_contract`: duplicate users and services handed to lower() resolve to the last one |
| P01 | `pipeline.nim` | `    var sortedGroups = u.groups⏎    sortedGroups.sort()⏎` | `    var sortedGroups = u.groups⏎` | survived | killed | `t_b2_plan_and_manifest_contract`: reordering a user's groups is not a change |
| P02 | `pipeline.nim` | `  elif prev.name != cur.name:⏎    out_transitions.add SystemTransition(kind: stChanged,⏎      category: "kernel"` | `  else:⏎    out_transitions.add SystemTransition(kind: stChanged,⏎      category: "kernel"` | survived | killed | `t_b2_plan_and_manifest_contract`: re-planning a config against its own manifest is empty |
| P03 | `pipeline.nim` | `    out_transitions.add SystemTransition(kind: stRemoved,⏎      category: "kernel", key: prev.name,` | `    out_transitions.add SystemTransition(kind: stChanged,⏎      category: "kernel", key: prev.name,` | survived | killed | `t_b2_plan_and_manifest_contract`: removing the kernel is a removal keyed by the old kernel |
| P04 | `pipeline.nim` | `  if prev.parts == cur.parts: return⏎` | *(deleted)* | killed | killed | `t_b2_pipeline`: apply of a changed config records generation 2 with diff (+1 more) |
| P05 | `pipeline.nim` | `    if p != c:⏎      detailBits.add` | `    if true:⏎      detailBits.add` | survived | killed | `t_b2_plan_and_manifest_contract`: a cmdline change names only the positions that changed |
| P06 | `pipeline.nim` | `        elif pp.snapshot != pc.snapshot:⏎          detail = "snapshot changed` | `        elif false:⏎          detail = "snapshot changed` | survived | killed | `t_b2_plan_and_manifest_contract`: a snapshot-only package change is a change with a snapshot detail |
| P07 | `pipeline.nim` | `      if pp.tier != pc.tier or pp.distro != pc.distro or⏎         pp.snapshot != pc.snapshot:` | `      if pp.tier != pc.tier or pp.distro != pc.distro:` | survived | killed | `t_b2_plan_and_manifest_contract`: a snapshot-only package change is a change with a snapshot detail |
| P08 | `pipeline.nim` | `    elif byUnitPrev[u].state != byUnitCur[u].state:` | `    elif false:` | survived | killed | `t_b2_plan_and_manifest_contract`: a service state change is a change naming both states |
| P09 | `pipeline.nim` | `    elif previewMount(byPointPrev[mp]) != previewMount(byPointCur[mp]):` | `    elif false:` | survived | killed | `t_b2_plan_and_manifest_contract`: changing a mount's source, dump or pass is each a mount change |
| P10 | `pipeline.nim` | `  if m.dump != 0:⏎    result.add " dump=" & $m.dump⏎` | *(deleted)* | survived | killed | `t_b2_plan_and_manifest_contract`: changing a mount's source, dump or pass is each a mount change |
| P11 | `pipeline.nim` | `  allNames.sort()⏎  for n in allNames:⏎    let hadPrev = n in byNamePrev⏎    let hadCur = n in byNameCur⏎    if hadCur and not hadPrev:⏎      out_transitions.add SystemTransition(kind: stAdded,⏎        category: "package"` | `  for n in allNames:⏎    let hadPrev = n in byNamePrev⏎    let hadCur = n in byNameCur⏎    if hadCur and not hadPrev:⏎      out_transitions.add SystemTransition(kind: stAdded,⏎        category: "package"` | survived | killed | `t_b2_plan_and_manifest_contract`: transitions within a category are ordered by key |
| P12 | `pipeline.nim` | `  users.sort(proc(a, b: User): int = cmp(a.name, b.name))⏎  lines.add "users.count` | `  lines.add "users.count` | survived | killed | `t_b2_plan_and_manifest_contract`: the manifest text does not depend on user declaration order |
| P13 | `pipeline.nim` | `              try: u.uid = some(parseInt(v))` | `              try: discard parseInt(v)` | survived | killed | `t_b2_plan_and_manifest_contract`: every record field survives serializeManifest -> parseManifest |
| P14 | `pipeline.nim` | `            if v != "defaults" and v.len > 0:` | `            if v.len > 0:` | survived | killed | `t_b2_plan_and_manifest_contract`: every record field survives serializeManifest -> parseManifest |
| P15 | `pipeline.nim` | `          of "dump":⏎            try: entry.dump = parseInt(v)` | `          of "dump":⏎            try: entry.pass = parseInt(v)` | survived | killed | `t_b2_plan_and_manifest_contract`: every record field survives serializeManifest -> parseManifest |
| P16 | `pipeline.nim` | `            of $svsMasked: st.state = svsMasked` | `            of $svsMasked: st.state = svsDisabled` | survived | killed | `t_b2_plan_and_manifest_contract`: every record field survives serializeManifest -> parseManifest |
| P17 | `pipeline.nim` | `            of $ptStandaloneBinary: p.tier = ptStandaloneBinary` | `            of $ptStandaloneBinary: p.tier = ptFromSource` | survived | killed | `t_b2_plan_and_manifest_contract`: every record field survives serializeManifest -> parseManifest |
| P18 | `pipeline.nim` | `    if kind != pcDir: continue⏎    let name = path.lastPathPart⏎    try:⏎      let n = parseInt(name)` | `    let name = path.lastPathPart⏎    try:⏎      let n = parseInt(name)` | survived | killed | `t_b2_state_dir_contract`: only directories count as generations |
| P19 | `pipeline.nim` | `  if not fileExists(extendedPath(mp)):⏎    return newEmptyManifest()⏎  let body` | `  let body` | survived | killed | `t_b2_state_dir_contract`: the newest generation without a manifest loads as the empty manifest |
| P20 | `pipeline.nim` | `  if a.buildGraphSerialized != b.buildGraphSerialized: return false⏎` | *(deleted)* | survived | killed | `t_b2_plan_and_manifest_contract`: a tier flip under the same name is not an equivalent manifest |
| P21 | `pipeline.nim` | `               elif entry.name == "root": "/root"` | `               elif false: "/root"` | survived | killed | `t_b2_state_dir_contract`: passwd, group and fstab are rendered sorted, with documented defaults |
| P22 | `pipeline.nim` | `    let shellAbs = "/usr/bin/" & entry.shell` | `    let shellAbs = entry.shell` | survived | killed | `t_b2_state_dir_contract`: passwd, group and fstab are rendered sorted, with documented defaults |
| P23 | `pipeline.nim` | `    var members = collected[g]⏎    members.sort()⏎` | `    var members = collected[g]⏎` | survived | killed | `t_b2_state_dir_contract`: passwd, group and fstab are rendered sorted, with documented defaults |
| P24 | `pipeline.nim` | `    lines.add m.source & "\t" & m.mountPoint & "\t" & m.fstype` | `    lines.add m.mountPoint & "\t" & m.source & "\t" & m.fstype` | survived | killed | `t_b2_state_dir_contract`: passwd, group and fstab are rendered sorted, with documented defaults |
| P25 | `pipeline.nim` | `    if not ctx.options.skipRealize:⏎      writeFileText(target, body)` | `    if true:⏎      writeFileText(target, body)` | survived | killed | `t_b2_state_dir_contract`: skipRealize lists the packages without writing their placeholders |
| P26 | `pipeline.nim` | `  let hasSkeleton = desired.users.len > 0 or desired.mounts.len > 0 or⏎                    not desired.kernelCmdline.isEmpty` | `  let hasSkeleton = desired.users.len > 0 or desired.mounts.len > 0` | survived | killed | `t_b2_state_dir_contract`: a config whose only /etc input is the cmdline still writes the skeleton |
| P27 | `pipeline.nim` | `    if not desired.kernelCmdline.isEmpty:⏎      writeFileText(etcDir / "kernel-cmdline.parts"` | `    if false:⏎      writeFileText(etcDir / "kernel-cmdline.parts"` | survived | killed | `t_b2_state_dir_contract`: a config whose only /etc input is the cmdline still writes the skeleton |
| P28 | `pipeline.nim` | `  if applyResult.isNoOp:⏎    return⏎  ensureDir(result.generationDir)` | `  ensureDir(result.generationDir)` | survived | killed | `t_b2_state_dir_contract`: a no-op apply returns the current generation and stages nothing |
| P29 | `pipeline.nim` | `    $applyResult.desiredManifest.generationNumber & "\n")` | `    "1\n")` | killed | killed | `t_b2_pipeline`: apply of a changed config records generation 2 with diff (+1 more) |
| P30 | `pipeline.nim` | `  if not dirExists(extendedPath(genDir)):⏎    removeFile(extendedPath(stagedPath))⏎    return (promoted: false, generationNumber: 0)⏎  rotateCurrentPointer` | `  rotateCurrentPointer` | survived | killed | `t_b2_state_dir_contract`: confirm refuses a staged generation whose directory is gone |
| P31 | `pipeline.nim` | `  rotateCurrentPointer(stateDir, genDir, n)⏎  removeFile(extendedPath(stagedPath))` | `  rotateCurrentPointer(stateDir, genDir, n)` | killed | killed | `t_b2_pipeline`: confirmStagedGeneration promotes the staged generation to current (+1 more) |
| P32 | `pipeline.nim` | `      var finding = RepairFinding(kind: rrkPartial,⏎        generationNumber: n, path: path,⏎        detail: "manifest.txt missing — apply crashed mid-write")⏎      if not dryRun:` | `      var finding = RepairFinding(kind: rrkPartial,⏎        generationNumber: n, path: path,⏎        detail: "manifest.txt missing — apply crashed mid-write")⏎      if true:` | survived | killed | `t_b2_state_dir_contract`: repair dryRun reports a partial generation but leaves it in place |
| P33 | `pipeline.nim` | `    return m.generationNumber > 0` | `    return true` | survived | killed | `t_b2_state_dir_contract`: repair removes a generation whose manifest does not parse |
| P34 | `pipeline.nim` | `      if not dirExists(extendedPath(genDir)) or⏎         not fileExists(extendedPath(genDir / ManifestFileName)):` | `      if not dirExists(extendedPath(genDir)):` | survived | killed | `t_b2_state_dir_contract`: repair dryRun reports a partial generation but leaves it in place |
| P35 | `pipeline.nim` | `    last = body.lastPathPart` | `    last = body` | survived | killed | `t_b2_state_dir_contract`: a text-file current pointer is read by its last path component |
| P36 | `pipeline.nim` | `    discard repairPartialApply(resolvedOpts.stateDir, dryRun = false)⏎` | *(deleted)* | survived | killed | `t_b2_state_dir_contract`: a crashed half-written generation does not bias the next number |
| P37 | `pipeline.nim` | `      ctx.nextGenerationNumber = ctx.previousManifest.generationNumber⏎` | *(deleted)* | survived | killed | `t_b2_state_dir_contract`: a no-op apply returns the current generation and stages nothing |
| P38 | `pipeline.nim` | `    releaseApplyLock(lock)⏎` | `    discard lock⏎` | killed | killed | `t_b2_pipeline`: second apply of the same config is a no-op (+3 more) |
| P39 | `pipeline.nim` | `  if n <= 0:⏎    removeFile(extendedPath(stagedPath))⏎    return (promoted: false, generationNumber: 0)` | `  if n < 0:⏎    removeFile(extendedPath(stagedPath))⏎    return (promoted: false, generationNumber: 0)` | survived | killed | `t_b2_state_dir_contract`: a staged generation 0 is never promoted |
| P40 | `pipeline.nim` | `  result.isNoOp = diff.transitions.len == 0` | `  result.isNoOp = false` | survived | killed | `t_b2_state_dir_contract`: an empty diff is a no-op that writes nothing |
| P41 | `pipeline.nim` | `  if m.pass != 0:⏎    result.add " pass=" & $m.pass⏎` | *(deleted)* | survived | killed | `t_b2_plan_and_manifest_contract`: changing a mount's source, dump or pass is each a mount change |
| P42 | `pipeline.nim` | `      if previewUser(up) != previewUser(uc):` | `      if false:` | survived | killed | `t_b2_plan_and_manifest_contract`: changing a user's shell or home is one user change |
| P43 | `pipeline.nim` | `  if u.homeDir.len > 0:⏎    result.add " home=" & u.homeDir⏎` | *(deleted)* | survived | killed | `t_b2_plan_and_manifest_contract`: changing a user's shell or home is one user change |
| P44 | `pipeline.nim` | `        if idx >= 0 and idx < result.kernelCmdline.parts.len:` | `        if idx >= 0 and idx <= result.kernelCmdline.parts.len:` | survived | killed | `t_b2_plan_and_manifest_contract`: parseManifest ignores cmdline indices outside the declared count |
| G01 | `grub.nim` | `cmp(b.number, a.number)` | `cmp(a.number, b.number)` | survived | killed | `t_b2_state_dir_contract`: titles carry the label, a readable timestamp and the boot-prev suffix |
| G02 | `grub.nim` | `    if g.number != current:⏎      prevId` | `    if true:⏎      prevId` | killed | killed | `t_b2_pipeline`: single-generation menu omits boot-prev (B3 P2 risk #6 + #7) (+2 more) |
| G03 | `grub.nim` | `replace("T", " ").replace("Z", "")` | `replace("T", " ")` | survived | killed | `t_b2_state_dir_contract`: titles carry the label, a readable timestamp and the boot-prev suffix |
| G04 | `grub.nim` | `  let label = if g.label.len > 0: g.label else: DefaultMenuLabel` | `  let label = DefaultMenuLabel` | survived | killed | `t_b2_state_dir_contract`: titles carry the label, a readable timestamp and the boot-prev suffix |
| G05 | `grub.nim` | `  if titleSuffix.len > 0:⏎    title.add " " & titleSuffix⏎` | *(deleted)* | survived | killed | `t_b2_state_dir_contract`: titles carry the label, a readable timestamp and the boot-prev suffix |
| G06 | `grub.nim` | `    if not fileExists(mp): continue⏎` | *(deleted)* | survived | killed | `t_b2_state_dir_contract`: enumerateGenerations skips directories without a manifest |
| G07 | `grub.nim` | `      cmdline: manifest.kernelCmdline.parts.join(" "))` | `      cmdline: manifest.kernelCmdline.parts.join(","))` | survived | killed | `t_b2_state_dir_contract`: enumerateGenerations skips directories without a manifest |
| G08 | `grub.nim` | `  if g.activationTimestamp == 0:⏎    return ""⏎` | *(deleted)* | survived | killed | `t_b2_state_dir_contract`: titles carry the label, a readable timestamp and the boot-prev suffix |
| G09 | `grub.nim` | `    if kind != pcDir: continue⏎` | *(deleted)* | survived | survived | equivalent (above) |
| G10 | `grub.nim` | `  lines.add "    linux  " & g.kernelPath & " " & g.cmdline` | `  lines.add "    linux  " & g.kernelPath` | survived | killed | `t_b2_state_dir_contract`: titles carry the label, a readable timestamp and the boot-prev suffix |
| G11 | `grub.nim` | `  if prevId.len > 0:⏎    out_buf.add "set fallback=` | `  if false:⏎    out_buf.add "set fallback=` | survived | killed | `t_b2_state_dir_contract`: titles carry the label, a readable timestamp and the boot-prev suffix |
| K01 | `locks.nim` | `    if now >= deadline:` | `    if false:` | survived | killed | `t_b2_state_dir_contract`: binary exited non-zero (exit 124) |
| K02 | `locks.nim` | `      discard posix.close(lock.fd)⏎` | *(deleted)* | killed | killed | `t_b2_pipeline`: second apply of the same config is a no-op (+4 more) |
| K03 | `locks.nim` | `  lock.held = false⏎` | *(deleted)* | survived | killed | `t_b2_state_dir_contract`: a released lock can be taken again at once |
| K04 | `locks.nim` | `    let rc = cFlock(fd, LockExclusive or LockNonBlocking)` | `    let rc = 0` | survived | killed | `t_b2_state_dir_contract`: a held lock makes a second acquisition time out with ESystemApplyBusy |
| K05 | `locks.nim` | `  if not dirExists(extendedPath(stateDir)):⏎    createDir(extendedPath(stateDir))⏎  ensureLocksDir` | `  ensureLocksDir` | survived | survived | equivalent (above) |
| E01 | `errors.nim` | `  if column > 0:⏎    msg.add ":" & $column` | `  if true:⏎    msg.add ":" & $column` | survived | killed | `t_b1_dsl_surface_contract`: an unstructured diagnostic without a column omits it from the message |
| E02 | `errors.nim` | `  e.field = field⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: a Tier 3 package without a snapshot reports the missing field (+1 more) |
| E03 | `errors.nim` | `    "circular import detected: " & cycle.join(" -> "))` | `    "circular import detected")` | survived | killed | `t_b1_dsl_surface_contract`: a circular import reports the whole stack, closing on the repeated file |
| E04 | `errors.nim` | `  e.resolvedPath = resolvedPath⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: a missing import reports the literal path and the resolved path |
| E05 | `errors.nim` | `      if i > 0: msg.add ", "⏎` | *(deleted)* | survived | killed | `t_b1_dsl_surface_contract`: an unknown generation lists the known ones comma-separated |
| E06 | `errors.nim` | `  e.line = line⏎  e.column = column` | `  e.line = 0⏎  e.column = column` | survived | killed | `t_b1_dsl_surface_contract`: a second `system` header is rejected at its own line (+1 more) |
| E07 | `errors.nim` | `  e.timeoutSeconds = timeoutSeconds⏎` | *(deleted)* | survived | killed | `t_b2_state_dir_contract`: a held lock makes a second acquisition time out with ESystemApplyBusy |
