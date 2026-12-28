# Mutation register — `repro_system_rollback` (switch / rollback / list / gc / watchdog)

**What is under test.** The public surface of
`libs/repro_system_rollback/src/repro_system_rollback.nim`, as its module
documentation and the `reproos-rebuild` CLI describe it:

* `switchGeneration` activates a generation. A transition that changes the
  kernel or its command line is staged for reboot (`<state>/staged-next`
  records the target, the GRUB default points at it, `current` does not
  move); anything else is applied live (`current` flips, a stale
  `staged-next` is cleared, GRUB is rewritten, then `systemctl
  daemon-reload` and one restart per differing unit, unless
  `skipUnitRestart` or `dryRun`). Re-selecting `current` with nothing staged
  is a no-op; an unrecorded generation is refused.
* `rollbackGeneration` is that switch against the generation `steps` below
  `current`, clamped at the oldest, refused when there is none older.
* `listGenerations` returns one summary per recorded generation, ascending,
  with the current / staged markers, skipping malformed manifests.
* `gcGenerations` drops generations older than the cutoff that are not
  current, not staged and not the newest, and says why it kept each one.
* `bootFailureAutoRollback` clears `staged-next` and points GRUB back at the
  confirmed `current`.

**Why this file exists.** A kill rate is a claim about what a suite can
detect. Every leg below is reproducible from this file alone: the target, the
exact text replaced, the exact replacement, the test binaries, and the cases
that go red.

**How to re-measure one leg.** From the repository root, in the dev shell:

```
T=libs/repro_system_rollback/src/repro_system_rollback.nim
cp $T /tmp/leg.bak && sha256sum $T                        # record first
# apply the replacement below (python3 str.replace, exactly once; not a regex)
for t in t_b3_rollback_unit t_b3_rollback_live_unit_restarts; do
  nim c --hints:off --out:/tmp/$t libs/repro_system_rollback/tests/$t.nim &&
    /tmp/$t                                                # killed: a case FAILS
done
cp /tmp/leg.bak $T && sha256sum $T                         # must match the first hash
```

In the table, inside a code span `\n` stands for a newline and `\\` for one
backslash; every other character, leading spaces included, is literal.
*(nothing)* means the text is deleted. A leg is **killed** when either
binary exits non-zero, **survived** when both pass. Restoration is by file
copy, checked against the hash recorded first (`41762d3e…6f577f`) after
every leg.

Binaries:

| short name | test source | nim flags |
|---|---|---|
| `UNIT` | `libs/repro_system_rollback/tests/t_b3_rollback_unit.nim` | (none) |
| `RESTARTS` | `libs/repro_system_rollback/tests/t_b3_rollback_live_unit_restarts.nim` | (none); POSIX only — a stand-in `systemctl` is the only entry on `PATH` while each case runs |

## Result

| pass | tree | mutants | killed | survived | of which equivalent | not promised | timing-only | kill rate |
|---|---|---|---|---|---|---|---|---|
| before | `agents` at `2075be954` (14 cases in `UNIT`) | 88 | 20 | 68 | — | — | — | 22.7 % |
| after | `61be58e` (45 cases in `UNIT`, 4 in `RESTARTS`) | 88 | 78 | 10 | 6 | 2 | 2 | 88.6 % |

Not counting the six equivalent mutants, the after-pass kills 78 of 82
(95.1 %). The four non-equivalent survivors are left on purpose: two are
visible only through timing, and two change behaviour no document promises
(see their rows).

Measured on 2026-12-10 in a 4-vCPU Linux container with the Nim 2.3.1 fork
of the repository's dev shell; one mutant at a time, each binary run under
`timeout 180`.

## Things the pass showed that are not mutants

Both reproduced on 2026-12-10 with a throwaway program (not committed):
generation 1 applied and never confirmed, generation 2 applied on top of it
(so `current` is 0 and `staged-next` is 2), then `bootFailureAutoRollback`.

* **With no confirmed generation, the watchdog re-selects the generation that
  failed.** The fallback in `bootFailureAutoRollback` points GRUB at the
  newest recorded generation (`nums[^1]`), which here is the staged
  generation 2 whose boot just failed: the menu reads
  `set default="reproos-gen-2"`. Generation 1 was the other candidate. The
  new case `with no confirmed generation the GRUB default stays on a
  recorded one` uses a single generation, where there is no other choice, so
  it does not pin the multi-generation choice either way.
* **The watchdog's result names the wrong generation.** In the same run it
  returns `toGeneration: 0` and the reason `… GRUB default = generation 0`,
  because both report `current` whichever branch rewrote GRUB.

## Rows whose source text has changed

The table below stays as measured on 2026-12-10. A staged switch writes
`staged-next` through `writeStagedNext` since `confirm` began to check
which generation booted, so the text of `W10` and `W11` no longer matches
the source. Nor does that of `A3`, since the watchdog checks the new menu
in a dry run too, nor that of `W15` and `W16`, since a switch back to the
current generation may leave the menu alone.

## Legs

| leg | what it breaks | replace | with | before | after | red cases at `HEAD` / disposition |
|---|---|---|---|---|---|---|
| H1 | lockSeconds: 0 is taken literally (> -> >=) | `if s > 0: s else: DefaultLockTimeoutSeconds` | `if s >= 0: s else: DefaultLockTimeoutSeconds` | survived | survived | **timing** — `lockTimeoutSeconds = 0` becomes a zero-second wait instead of the 30 s default; only visible as how long a contended lock waits, so only a timing test could see it |
| H2 | loadManifestForGen: missing manifest no longer yields the empty manifest | `  if not fileExists(extendedPath(mp)):\n    return newEmptyManifest()\n` | *(nothing)* | survived | survived | **not promised** — reached only when `current` points at a generation whose directory was removed by hand; the switch then raises `IOError` instead of staging. No documented behaviour for a dangling `current` |
| H3 | enumGenerationNumbers: non-directories are not skipped | `    if kind != pcDir: continue\n` | *(nothing)* | survived | survived | **equivalent** — a non-directory entry cannot contain `manifest.txt`, so the manifest check right after excludes it anyway |
| H4 | enumGenerationNumbers: a directory without a manifest counts as a generation | `      if fileExists(extendedPath(path / ManifestFileName)):\n        result.add n` | `      result.add n` | survived | killed | a generation directory without a manifest is not a switch target |
| H5 | enumGenerationNumbers: result not sorted | `    except ValueError:\n      discard\n  result.sort()` | `    except ValueError:\n      discard` | killed | killed | lists every recorded generation with current/staged markers ; gc --older-than=0 drops every non-current/non-staged generation ; re-selecting current while another generation is staged discards the staged one ; an unrecorded generation number is refused with the known ones ; the reboot reason names the kernel transition, from current to target ; an unparsable staged-next means nothing is staged ; generations are listed in ascending numeric order past nine ; gc keeps current and the newest generation, and says why for each ; gc keeps a staged generation that is not the newest ; a dry-run gc reports the drops and deletes nothing |
| H6 | readStagedNext: unparsable staged-next reads as -1, not 0 | `try: parseInt(raw) except ValueError: 0` | `try: parseInt(raw) except ValueError: -1` | survived | killed | an unparsable staged-next means nothing is staged |
| H7 | readStagedNext: missing file reads as 1 | `if not fileExists(extendedPath(sp)): return 0` | `if not fileExists(extendedPath(sp)): return 1` | killed | killed | gc --older-than=0 drops every non-current/non-staged generation ; switching to the current generation is a no-op that writes nothing ; a dry-run gc reports the drops and deletes nothing ; with nothing staged the watchdog changes nothing |
| D1 | differingServices: state comparison inverted (!= -> ==) | `        if st2 != st:` | `        if st2 == st:` | survived | killed | a live switch reloads exactly the units whose state differs ; a live switch reloads units present in only one of the two generations ; a dry-run live switch reports the units but moves nothing ; a live switch runs daemon-reload, then restarts each differing unit |
| D2 | differingServices: units only in the target are not reported | `    if not matched:\n      result.add u\n` | *(nothing)* | survived | killed | a live switch reloads units present in only one of the two generations |
| D3 | differingServices: units only in the source are not reported | `    if not stillThere:\n      result.add u\n` | *(nothing)* | survived | killed | a live switch reloads units present in only one of the two generations |
| D4 | differingServices: result not sorted | `      result.add u\n  result.sort()` | `      result.add u` | survived | survived | **not promised** — the units stay complete and deterministic, only their order changes; no document promises `unitsToReload` is sorted |
| D5 | differingServices: inner loop does not break on first match | `        if st2 != st:\n          result.add u\n        break\n` | `        if st2 != st:\n          result.add u\n` | survived | survived | **equivalent** — a manifest never names a unit twice: the DSL replaces an earlier entry for the same unit (`repro_system_apply/dsl.nim`, `services:` parsing) |
| K1 | kernelCmdlineChanged inverted | `fromM.kernelCmdline.parts != toM.kernelCmdline.parts` | `fromM.kernelCmdline.parts == toM.kernelCmdline.parts` | killed | killed | service-only diff is applied live, current pointer flips ; re-selecting current while another generation is staged discards the staged one ; a live switch reloads exactly the units whose state differs ; a live switch reloads units present in only one of the two generations ; a live switch writes the GRUB menu into bootDir with the target as default ; a kernel command-line change alone is staged for reboot ; forceReboot stages a switch that could have been live ; a dry-run live switch reports the units but moves nothing ; --steps=2 goes back two generations ; steps beyond the recorded history stop at the oldest generation ; rolling back from the oldest generation is refused ; gc keeps current and the newest generation, and says why for each ; a live switch runs daemon-reload, then restarts each differing unit ; a failing daemon-reload restarts nothing ; skipUnitRestart and dryRun each leave systemctl untouched |
| K2 | kernelChanged inverted | `fromM.kernel.name != toM.kernel.name` | `fromM.kernel.name == toM.kernel.name` | killed | killed | service-only diff is applied live, current pointer flips ; kernel change requires reboot; staged-next records target ; re-selecting current while another generation is staged discards the staged one ; a live switch reloads exactly the units whose state differs ; a live switch reloads units present in only one of the two generations ; a live switch writes the GRUB menu into bootDir with the target as default ; a staged switch points GRUB at the target and leaves current alone ; a kernel command-line change alone is staged for reboot ; the reboot reason names the kernel transition, from current to target ; forceReboot stages a switch that could have been live ; a dry-run staged switch writes neither staged-next nor GRUB ; a dry-run live switch reports the units but moves nothing ; --steps=2 goes back two generations ; steps beyond the recorded history stop at the oldest generation ; rolling back from the oldest generation is refused ; gc keeps current and the newest generation, and says why for each ; a live switch runs daemon-reload, then restarts each differing unit ; a failing daemon-reload restarts nothing ; skipUnitRestart and dryRun each leave systemctl untouched |
| K3 | rebootReasonFor: cmdline change does not require a reboot | `    return "kernel cmdline changed"` | `    return ""` | survived | killed | a kernel command-line change alone is staged for reboot |
| K4 | rebootReasonFor: kernel reason names from/to swapped | `"kernel changed: " & fromM.kernel.name & " -> " & toM.kernel.name` | `"kernel changed: " & toM.kernel.name & " -> " & fromM.kernel.name` | survived | killed | the reboot reason names the kernel transition, from current to target |
| K5 | rebootReasonFor: cmdline checked before kernel | `  if kernelChanged(fromM, toM):\n    return "kernel changed: " & fromM.kernel.name & " -> " & toM.kernel.name\n  if kernelCmdlineChanged(fromM, toM):\n    return "kernel cmdline changed"\n` | `  if kernelCmdlineChanged(fromM, toM):\n    return "kernel cmdline changed"\n  if kernelChanged(fromM, toM):\n    return "kernel changed: " & fromM.kernel.name & " -> " & toM.kernel.name\n` | survived | killed | the reboot reason names the kernel transition, from current to target |
| G1 | rewriteGrubMenuFor: menu default ignores the requested generation | `generateGrubMenu(inputs, defaultGeneration)` | `generateGrubMenu(inputs, 1)` | survived | killed | a live switch writes the GRUB menu into bootDir with the target as default ; a staged switch points GRUB at the target and leaves current alone ; rollback writes the GRUB menu into the bootDir it was given |
| G2 | rewriteGrubMenuFor: grub dir not created | `  if not dirExists(extendedPath(grubDir)):\n    createDir(extendedPath(grubDir))\n` | *(nothing)* | killed | killed | service-only diff is applied live, current pointer flips ; kernel change requires reboot; staged-next records target ; default rollback flips to immediately previous generation ; clears staged-next and flips GRUB default back to current ; re-selecting current while another generation is staged discards the staged one ; a live switch reloads exactly the units whose state differs ; a live switch reloads units present in only one of the two generations ; a live switch writes the GRUB menu into bootDir with the target as default ; a staged switch points GRUB at the target and leaves current alone ; a kernel command-line change alone is staged for reboot ; the reboot reason names the kernel transition, from current to target ; forceReboot stages a switch that could have been live ; with no confirmed generation the first switch is live, whatever the kernel ; --steps=2 goes back two generations ; steps beyond the recorded history stop at the oldest generation ; rolling back from the oldest generation is refused ; rollback writes the GRUB menu into the bootDir it was given ; gc keeps current and the newest generation, and says why for each ; gc keeps a staged generation that is not the newest ; gc keeps generations activated inside the cutoff ; with no confirmed generation the GRUB default stays on a recorded one ; a live switch runs daemon-reload, then restarts each differing unit ; a failing daemon-reload restarts nothing ; skipUnitRestart and dryRun each leave systemctl untouched ; rollback forwards skipUnitRestart to the switch |
| S0 | invokeSystemctl: success inverted (== 0 -> != 0) | `    return exitCode == 0` | `    return exitCode != 0` | survived | killed | a live switch runs daemon-reload, then restarts each differing unit ; a failing daemon-reload restarts nothing |
| S0b | invokeSystemctl: missing systemctl not detected | `    if found.len == 0:\n      return false\n` | *(nothing)* | survived | survived | **equivalent** — without `systemctl` the command line becomes ` daemon-reload`, which `/bin/sh` fails with status 127, so the call still returns false |
| W1 | switch: generation 0 boundary (<= -> <) | `if targetGen <= 0 or targetGen notin knownNums:` | `if targetGen < 0 or targetGen notin knownNums:` | survived | survived | **equivalent** — no generation 0 is ever recorded (numbering starts at 1), so `0 notin knownNums` refuses it either way |
| W2 | switch: unknown generation number is not refused | `if targetGen <= 0 or targetGen notin knownNums:` | `if targetGen <= 0:` | survived | killed | an unrecorded generation number is refused with the known ones ; a generation directory without a manifest is not a switch target |
| W3 | switch: no-op ignores a pending staged-next | `if current == targetGen and readStagedNext(stateDir) == 0:` | `if current == targetGen:` | survived | killed | re-selecting current while another generation is staged discards the staged one |
| W4 | switch: no-op condition and -> or | `if current == targetGen and readStagedNext(stateDir) == 0:` | `if current == targetGen or readStagedNext(stateDir) == 0:` | killed | killed | service-only diff is applied live, current pointer flips ; kernel change requires reboot; staged-next records target ; re-selecting current while another generation is staged discards the staged one ; a live switch reloads exactly the units whose state differs ; a live switch reloads units present in only one of the two generations ; a live switch writes the GRUB menu into bootDir with the target as default ; a staged switch points GRUB at the target and leaves current alone ; a kernel command-line change alone is staged for reboot ; the reboot reason names the kernel transition, from current to target ; forceReboot stages a switch that could have been live ; a dry-run staged switch writes neither staged-next nor GRUB ; a dry-run live switch reports the units but moves nothing ; --steps=2 goes back two generations ; steps beyond the recorded history stop at the oldest generation ; rolling back from the oldest generation is refused ; rollback writes the GRUB menu into the bootDir it was given ; gc keeps current and the newest generation, and says why for each ; gc keeps a staged generation that is not the newest ; gc keeps generations activated inside the cutoff ; a live switch runs daemon-reload, then restarts each differing unit ; a failing daemon-reload restarts nothing ; skipUnitRestart and dryRun each leave systemctl untouched |
| W5 | switch: no-op does not return early | `      result.mode = smNoOp\n      return\n` | `      result.mode = smNoOp\n` | survived | killed | switching to the current generation is a no-op that writes nothing ; an unparsable staged-next means nothing is staged |
| W6 | switch: forceReboot ignored | `    let mustReboot = opts.forceReboot or\n      (current > 0 and rebootReason.len > 0)` | `    let mustReboot =\n      (current > 0 and rebootReason.len > 0)` | survived | killed | forceReboot stages a switch that could have been live ; gc keeps a staged generation that is not the newest |
| W7 | switch: first activation (no current) also stages for reboot | `      (current > 0 and rebootReason.len > 0)` | `      (rebootReason.len > 0)` | survived | killed | with no confirmed generation the first switch is live, whatever the kernel |
| W8 | switch: reboot reason always the generic one | `result.reasonForReboot = if rebootReason.len > 0: rebootReason` | `result.reasonForReboot = if false: rebootReason` | killed | killed | kernel change requires reboot; staged-next records target ; a kernel command-line change alone is staged for reboot ; the reboot reason names the kernel transition, from current to target ; a dry-run staged switch writes neither staged-next nor GRUB |
| W9 | switch: staged path ignores dryRun | `      if not opts.dryRun:\n        # Stage the target` | `      if true:\n        # Stage the target` | survived | killed | a dry-run staged switch writes neither staged-next nor GRUB |
| W10 | switch: staged-next records current, not target | `writeFile(extendedPath(sp), $targetGen & "\\n")` | `writeFile(extendedPath(sp), $current & "\\n")` | killed | killed | kernel change requires reboot; staged-next records target ; a staged switch points GRUB at the target and leaves current alone ; a kernel command-line change alone is staged for reboot ; forceReboot stages a switch that could have been live ; gc keeps a staged generation that is not the newest |
| W11 | switch: staged path does not rewrite GRUB | `        writeFile(extendedPath(sp), $targetGen & "\\n")\n        rewriteGrubMenuFor(stateDir, opts.bootDir, targetGen)\n` | `        writeFile(extendedPath(sp), $targetGen & "\\n")\n` | survived | killed | a staged switch points GRUB at the target and leaves current alone |
| W12 | switch: staged path falls through to live | `        rewriteGrubMenuFor(stateDir, opts.bootDir, targetGen)\n      return\n` | `        rewriteGrubMenuFor(stateDir, opts.bootDir, targetGen)\n` | killed | killed | kernel change requires reboot; staged-next records target ; a staged switch points GRUB at the target and leaves current alone ; a kernel command-line change alone is staged for reboot ; the reboot reason names the kernel transition, from current to target ; forceReboot stages a switch that could have been live ; a dry-run staged switch writes neither staged-next nor GRUB ; gc keeps a staged generation that is not the newest |
| W13 | switch: live path ignores dryRun | `    if not opts.dryRun:\n      let genDir` | `    if true:\n      let genDir` | survived | killed | a dry-run live switch reports the units but moves nothing ; a dry-run rollback reports the target and moves nothing ; skipUnitRestart and dryRun each leave systemctl untouched |
| W14 | switch: live path does not move current | `      rotateCurrentPointer(stateDir, genDir, targetGen)\n` | `      discard genDir\n` | killed | killed | service-only diff is applied live, current pointer flips ; a live switch writes the GRUB menu into bootDir with the target as default ; with no confirmed generation the first switch is live, whatever the kernel ; --steps=2 goes back two generations ; steps beyond the recorded history stop at the oldest generation ; rolling back from the oldest generation is refused ; gc keeps current and the newest generation, and says why for each ; gc keeps generations activated inside the cutoff ; a failing daemon-reload restarts nothing |
| W15 | switch: live path leaves a stale staged-next | `      if fileExists(extendedPath(sp)):\n        try: removeFile(extendedPath(sp)) except OSError: discard\n      rewriteGrubMenuFor(stateDir, opts.bootDir, targetGen)\n` | `      discard sp\n      rewriteGrubMenuFor(stateDir, opts.bootDir, targetGen)\n` | survived | killed | re-selecting current while another generation is staged discards the staged one ; with no confirmed generation the first switch is live, whatever the kernel |
| W16 | switch: live path does not rewrite GRUB | `        try: removeFile(extendedPath(sp)) except OSError: discard\n      rewriteGrubMenuFor(stateDir, opts.bootDir, targetGen)\n    if not opts.skipUnitRestart` | `        try: removeFile(extendedPath(sp)) except OSError: discard\n    if not opts.skipUnitRestart` | survived | killed | re-selecting current while another generation is staged discards the staged one ; a live switch writes the GRUB menu into bootDir with the target as default ; rollback writes the GRUB menu into the bootDir it was given |
| W17 | switch: skipUnitRestart ignored | `if not opts.skipUnitRestart and not opts.dryRun:` | `if not opts.dryRun:` | survived | killed | skipUnitRestart and dryRun each leave systemctl untouched ; rollback forwards skipUnitRestart to the switch |
| W18 | switch: unit restarts run under dryRun | `if not opts.skipUnitRestart and not opts.dryRun:` | `if not opts.skipUnitRestart:` | survived | killed | skipUnitRestart and dryRun each leave systemctl untouched |
| W19 | switch: daemon-reload result ignored | `if invokeSystemctl(["daemon-reload"], dryRun = false):` | `if (discard invokeSystemctl(["daemon-reload"], dryRun = false); true):` | survived | killed | a failing daemon-reload restarts nothing |
| W20 | switch: restarted units not recorded | `          result.unitsRestarted.add u\n` | *(nothing)* | survived | killed | a live switch runs daemon-reload, then restarts each differing unit |
| W21 | switch: restart call dropped | `          discard invokeSystemctl(["restart", u], dryRun = false)\n` | *(nothing)* | survived | killed | a live switch runs daemon-reload, then restarts each differing unit |
| W22 | switch: daemonReloadInvoked not set | `        result.daemonReloadInvoked = true\n` | *(nothing)* | survived | killed | a live switch runs daemon-reload, then restarts each differing unit |
| W23 | switch: unitsToReload not reported | `    result.unitsToReload = units\n` | *(nothing)* | killed | killed | service-only diff is applied live, current pointer flips ; a live switch reloads exactly the units whose state differs ; a live switch reloads units present in only one of the two generations ; a dry-run live switch reports the units but moves nothing |
| R1 | rollback: steps 0 boundary (<= -> <) | `let steps = if opts.steps <= 0: 1 else: opts.steps` | `let steps = if opts.steps < 0: 1 else: opts.steps` | killed | killed | default rollback flips to immediately previous generation ; a dry-run rollback reports the target and moves nothing ; rollback writes the GRUB menu into the bootDir it was given ; rollback forwards skipUnitRestart to the switch |
| R2 | rollback: missing current pointer not refused up front | `  if current == 0:\n    raiseNoPreviousGeneration("no current generation pointer found")\n` | *(nothing)* | survived | survived | **equivalent at the contract** — the same `ENoGenerationAvailable` is raised by the later "no generation older than current" guard; only the `detail` wording differs |
| R3 | rollback: single-generation guard boundary (<= 1 -> < 1) | `if nums.len <= 1:` | `if nums.len < 1:` | survived | survived | **equivalent at the contract** — with one generation `below` is empty and the next guard raises the same `ENoGenerationAvailable`; only the `detail` wording differs |
| R4 | rollback: candidates include current (< -> <=) | `    if n < current:` | `    if n <= current:` | killed | killed | default rollback flips to immediately previous generation ; --steps=2 goes back two generations ; rolling back from the oldest generation is refused ; a dry-run rollback reports the target and moves nothing ; rollback writes the GRUB menu into the bootDir it was given ; rollback forwards skipUnitRestart to the switch |
| R5 | rollback: no-older-generation guard dropped | `  if below.len == 0:\n    raiseNoPreviousGeneration("no generation older than current")\n` | *(nothing)* | survived | killed | rolling back from the oldest generation is refused |
| R6 | rollback: clamp boundary (>= -> >) | `if steps - 1 >= below.len: below[0]` | `if steps - 1 > below.len: below[0]` | survived | killed | steps beyond the recorded history stop at the oldest generation |
| R7 | rollback: steps ignored beyond 1 | `               else: below[below.len - steps]` | `               else: below[below.len - 1]` | survived | killed | --steps=2 goes back two generations |
| R8 | rollback: dryRun not forwarded | `  so.dryRun = opts.dryRun\n` | *(nothing)* | survived | killed | a dry-run rollback reports the target and moves nothing |
| R9 | rollback: skipUnitRestart not forwarded | `  so.skipUnitRestart = opts.skipUnitRestart\n` | *(nothing)* | survived | killed | rollback forwards skipUnitRestart to the switch |
| R10 | rollback: bootDir not forwarded | `  so.bootDir = opts.bootDir\n` | *(nothing)* | survived | killed | rollback writes the GRUB menu into the bootDir it was given |
| L1 | list: malformed manifests are not skipped | `    if m.isEmptyManifest: continue\n` | *(nothing)* | survived | killed | a generation whose manifest is malformed is not listed |
| L2 | list: activationTimestamp dropped | `      activationTimestamp: m.activationTimestamp,\n      activationTimeIso` | `      activationTimestamp: 0,\n      activationTimeIso` | survived | killed | a summary carries what the generation's manifest records |
| L3 | list: kernelName dropped | `      kernelName: m.kernel.name,\n` | *(nothing)* | survived | killed | the reboot reason names the kernel transition, from current to target ; a summary carries what the generation's manifest records |
| L4 | list: packageCount counts users | `      packageCount: m.packages.len,` | `      packageCount: m.users.len,` | survived | killed | a summary carries what the generation's manifest records |
| L5 | list: userCount counts packages | `      userCount: m.users.len,` | `      userCount: m.packages.len,` | survived | killed | a summary carries what the generation's manifest records |
| L6 | list: serviceCount counts mounts | `      serviceCount: m.services.len,` | `      serviceCount: m.mounts.len,` | survived | killed | a summary carries what the generation's manifest records |
| L7 | list: mountCount dropped | `      mountCount: m.mounts.len,\n` | *(nothing)* | survived | killed | a summary carries what the generation's manifest records |
| L8 | list: sourceConfigPath dropped | `      sourceConfigPath: m.sourceConfigPath)` | `      )` | survived | killed | a summary carries what the generation's manifest records |
| L9 | list: cmdlineParts dropped | `      cmdlineParts: m.kernelCmdline.parts,\n` | *(nothing)* | survived | killed | a summary carries what the generation's manifest records |
| L10 | list: staged marker never set | `      elif n == staged: gmStaged\n` | *(nothing)* | killed | killed | lists every recorded generation with current/staged markers |
| C1 | gc: empty state not handled | `    if nums.len == 0: return\n` | *(nothing)* | survived | killed | gc over an empty state directory decides nothing |
| C2 | gc: 'newest' is the oldest | `    let newest = nums[^1]` | `    let newest = nums[0]` | killed | killed | gc --older-than=0 drops every non-current/non-staged generation ; gc keeps current and the newest generation, and says why for each ; gc keeps a staged generation that is not the newest ; a dry-run gc reports the drops and deletes nothing |
| C3 | gc: cutoff in the future (- -> +) | `    let cutoff = getTime() - opts.olderThan` | `    let cutoff = getTime() + opts.olderThan` | survived | killed | gc keeps generations activated inside the cutoff |
| C4 | gc: cutoff boundary (>= -> >) | `      if m.activationTimestamp >= cutoffUnix:` | `      if m.activationTimestamp > cutoffUnix:` | survived | survived | **timing** — differs only when an activation timestamp equals `getTime()` to the second at the moment `gc` runs |
| C5 | gc: current not protected | `      if n == current:\n        entry.reason = gdrKeptCurrent` | `      if false:\n        entry.reason = gdrKeptCurrent` | killed | killed | gc keeps the staged-next generation ; gc keeps current and the newest generation, and says why for each ; gc keeps a staged generation that is not the newest ; gc keeps generations activated inside the cutoff |
| C6 | gc: staged not protected | `      if n == staged:\n        entry.reason = gdrKeptStaged` | `      if false:\n        entry.reason = gdrKeptStaged` | survived | killed | gc keeps a staged generation that is not the newest |
| C7 | gc: newest not protected | `      if n == newest:\n        entry.reason = gdrKeptMostRecent` | `      if false:\n        entry.reason = gdrKeptMostRecent` | survived | killed | gc keeps current and the newest generation, and says why for each |
| C8 | gc: inside-cutoff not protected | `      if m.activationTimestamp >= cutoffUnix:\n        entry.reason = gdrKeptInsideCutoff` | `      if false:\n        entry.reason = gdrKeptInsideCutoff` | survived | killed | gc keeps generations activated inside the cutoff |
| C9 | gc: staged reported as kept-most-recent | `        entry.reason = gdrKeptStaged` | `        entry.reason = gdrKeptMostRecent` | survived | killed | gc keeps a staged generation that is not the newest |
| C10 | gc: current reported as kept-staged | `        entry.reason = gdrKeptCurrent` | `        entry.reason = gdrKeptStaged` | survived | killed | gc keeps current and the newest generation, and says why for each ; gc keeps a staged generation that is not the newest |
| C11 | gc: dryRun deletes | `      if not opts.dryRun:\n        let outcome` | `      if true:\n        let outcome` | survived | killed | a dry-run gc reports the drops and deletes nothing |
| C12 | gc: dryRun reports nothing dropped | `      else:\n        entry.dropped = true` | `      else:\n        entry.dropped = false` | survived | killed | a dry-run gc reports the drops and deletes nothing |
| C13 | gc: droppedCount not incremented | `      if entry.dropped: inc result.droppedCount` | `      if entry.dropped: discard` | survived | killed | gc keeps current and the newest generation, and says why for each ; a dry-run gc reports the drops and deletes nothing |
| C14 | gc: keptCount not incremented for current | `        entry.reason = gdrKeptCurrent\n        result.entries.add entry\n        inc result.keptCount\n` | `        entry.reason = gdrKeptCurrent\n        result.entries.add entry\n` | survived | killed | gc keeps current and the newest generation, and says why for each |
| C15 | gc: dropped entry not reported | `      else: inc result.keptCount\n      result.entries.add entry\n` | `      else: inc result.keptCount\n` | killed | killed | gc --older-than=0 drops every non-current/non-staged generation ; gc keeps current and the newest generation, and says why for each ; gc keeps a staged generation that is not the newest ; a dry-run gc reports the drops and deletes nothing |
| C16 | gc: entry path dropped | `        path: generationDirFor(stateDir, n))` | `        path: "")` | survived | killed | gc keeps current and the newest generation, and says why for each |
| A1 | watchdog: no-staged path does not return | `    result.reason = "no staged generation; nothing to roll back"\n    return\n` | `    result.reason = "no staged generation; nothing to roll back"\n` | survived | killed | an unparsable staged-next means nothing is staged ; with nothing staged the watchdog changes nothing |
| A2 | watchdog: dry-run clears staged-next | `    result.reason = "dry-run: would clear staged-next " & $staged\n    return\n` | `    result.reason = "dry-run: would clear staged-next " & $staged\n` | survived | killed | a dry-run watchdog reports the rollback and keeps staged-next |
| A3 | watchdog: dry-run not reported as triggered | `  if opts.dryRun:\n    result.triggered = true` | `  if opts.dryRun:\n    result.triggered = false` | survived | killed | a dry-run watchdog reports the rollback and keeps staged-next |
| A4 | watchdog: staged-next not cleared | `    if fileExists(extendedPath(sp)):\n      try: removeFile(extendedPath(sp)) except OSError: discard\n    if current > 0:` | `    discard sp\n    if current > 0:` | killed | killed | clears staged-next and flips GRUB default back to current ; with no confirmed generation the GRUB default stays on a recorded one |
| A5 | watchdog: GRUB default not restored | `      rewriteGrubMenuFor(stateDir, opts.bootDir, current)\n` | `      discard\n` | killed | killed | clears staged-next and flips GRUB default back to current |
| A6 | watchdog: no-current fallback boundary (> -> >=) | `    if current > 0:\n      rewriteGrubMenuFor` | `    if current >= 0:\n      rewriteGrubMenuFor` | survived | killed | with no confirmed generation the GRUB default stays on a recorded one |
| A7 | watchdog: no-current fallback rewrites nothing | `      rewriteGrubMenuFor(stateDir, opts.bootDir, nums[^1])\n` | `      discard nums\n` | survived | killed | with no confirmed generation the GRUB default stays on a recorded one |
| A8 | watchdog: from/to swapped | `  result.fromGeneration = staged\n  result.toGeneration = current\n` | `  result.fromGeneration = current\n  result.toGeneration = staged\n` | killed | killed | clears staged-next and flips GRUB default back to current ; a dry-run watchdog reports the rollback and keeps staged-next |
