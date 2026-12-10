# Mutation register — `repro_dev_env_activation`: the activation surfaces

**What is under test.** `libs/repro_dev_env_activation` turns a development
environment artifact into something a caller can use: a `--print-env`
fragment (POSIX shell, fish, PowerShell, JSON), an activated environment
table, a command found on the activated `PATH`, a shell found on the caller's
`PATH`, and three ways to start something inside the environment
(`runActivatedCommand`, `execActivatedCommand`, `spawnActivatedShell`). The
promises are in the library's `README.md`, the doc comments of its exported
procs, and the `--print-env` help in `repro_cli_support/cli_description.nim`.

**Why this file exists.** Before this pass the module's tests killed 6 of 105
single-edit mutants. They cover `applyShellOp`'s PATH move and the MSVC merge,
and nothing else the module promises. This file records each mutant so any one
of them can be measured again: the exact text replaced, the exact replacement,
and the case that must go red.

**How to re-measure one leg.** From the repository root, in the dev shell:

```
T=libs/repro_dev_env_activation/src/repro_dev_env_activation.nim
cp $T /tmp/leg.bak && sha256sum $T                       # record first
# apply the replacement below (python3 str.replace, exactly one occurrence)
nim c --nimcache:build/nimcache/leg --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                             # the named case must FAIL
cp /tmp/leg.bak $T && sha256sum $T                       # must match the first hash
```

Restore **by copying the file back and checking it against the hash recorded
first**, never by editing it back. In the text below, a fenced block is the
exact multi-line text (without the two-space list indent). Every edit replaces
one substring that occurs exactly once in the file.

Binaries (no extra nim flags):

| short name | test source |
|---|---|
| `SURFACES` | `tests/unit/t_dev_env_activation_surfaces.nim` (added with this register) |
| `PATH_OPS` | `tests/unit/t_dev_env_path_ops.nim` |
| `MSVC` | `tests/unit/t_dev_env_msvc_activation.nim` |

**Measured 2026-12-10 on Linux x86-64**, at the target file's hash
`136822d7…` (base commit `2075be954`). "Before" ran `PATH_OPS` and `MSVC`;
"after" ran `SURFACES`, then `PATH_OPS`, then `MSVC`, and stopped at the first
binary that went red, so "killed by" names that binary and its red cases.
After every leg the file was copied back and matched its recorded hash.

## Summary

| | mutants | killed | survived | of which equivalent | not promised |
|---|---|---|---|---|---|
| before | 105 | 6 (5.7%) | 99 | 4 | 1 |
| after | 105 | 100 (95.2%) | 5 | 4 | 1 |

Leaving out the four equivalent mutants, 100 of 101 are killed (99.0%).

The survivors after:

| mutant | disposition |
|---|---|
| P2 `--print-env` name matched case-sensitively | not promised: the help lists lower-case spellings only |
| A5 metadata also added at the front | equivalent: the copy at the end still wins (A7 is the real mutant, and it is killed) |
| O6 prepend into an empty list takes the general path | equivalent: the general path yields the same value |
| H4 relative caller `PATH` entry returned without `absolutePath` | equivalent: the candidate is already absolute |
| H5 relative caller `PATH` entry resolved against `""` | equivalent: same file, made absolute afterwards |

**Not covered, and why.** Code under `when defined(windows)` is not mutated:
the Windows extension search in `executableCandidate`, the case-insensitive
`samePathEntry`, and the MSVC activation inside `activatedEnvironment`. This
host cannot run them, and a mutant nobody can run is not a measurement. The
MSVC merge's precedence is mutated through `mergeDevEnvWithMsvcEnv`, which is
pure and runs anywhere.

**One shape no test can tell apart.** The POSIX fragment's prepend test is
`[ -n "${NAME:-}" ]`. Writing `${NAME-}` instead gives the same result for a
set-but-empty variable, so that mutant was left out.

---

### P1 — drop the `sh` alias

* **replace** `of "posix", "sh", "bash", "zsh":`
* **with** `of "posix", "bash", "zsh":`
* **before** survived
* **after** killed by `SURFACES` — every documented spelling selects its format

### P2 — format name matched case-sensitively

* **replace** `case value.normalize()`
* **with** `case value`
* **before** survived
* **after** survived — **SURVIVES, NOT PROMISED: the CLI help lists the lower-case spellings only; whether `JSON` or `Fi_sh` must be accepted is a question for the owner, not a test**

### P3 — drop the `pwsh` alias

* **replace** `of "powershell", "pwsh", "ps1":`
* **with** `of "powershell", "ps1":`
* **before** survived
* **after** killed by `SURFACES` — every documented spelling selects its format

### P4 — unknown format falls back to posix instead of raising

* **replace**
  ```
  else:
      raise newException(ValueError,
        "unsupported --print-env format: " & value)
  ```
* **with**
  ```
  else:
      depPosix
  ```
* **before** survived
* **after** killed by `SURFACES` — an unknown format is refused, naming it

### P5 — drop the `fish` format

* **replace**
  ```
  of "fish":
      depFish
  ```
* **with**
  ```
  of "fish":
      depPosix
  ```
* **before** survived
* **after** killed by `SURFACES` — every documented spelling selects its format

### V1 — empty name accepted

* **replace**
  ```
  if name.len == 0:
      return false
  ```
* **with**
  ```
  if name.len == 0:
      return true
  ```
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### V2 — leading-character check dropped

* **replace** `if not (name[0] in {'A'..'Z', 'a'..'z', '_'}):`
* **with** `if false and not (name[0] in {'A'..'Z', 'a'..'z', '_'}):`
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### V3 — leading underscore rejected

* **replace** `if not (name[0] in {'A'..'Z', 'a'..'z', '_'}):`
* **with** `if not (name[0] in {'A'..'Z', 'a'..'z'}):`
* **before** survived
* **after** killed by `SURFACES` — an underscore may lead and digits may follow

### V4 — digits rejected after the first character

* **replace** `if not (ch in {'A'..'Z', 'a'..'z', '0'..'9', '_'}):`
* **with** `if not (ch in {'A'..'Z', 'a'..'z', '_'}):`
* **before** killed by `MSVC` — final recipe PATH replacement keeps MSVC tools and explicit choices
* **after** killed by `SURFACES` — an underscore may lead and digits may follow

### V5 — punctuation accepted after the first character

* **replace** `if not (ch in {'A'..'Z', 'a'..'z', '0'..'9', '_'}):`
* **with** `if false and not (ch in {'A'..'Z', 'a'..'z', '0'..'9', '_'}):`
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### V6 — requireEnvName never raises

* **replace** `if not validEnvName(name):`
* **with** `if false and not validEnvName(name):`
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### Q1 — posix quote does not escape a single quote

* **replace**
  ```
      if ch == '\'':
        result.add("'\\''")
  ```
* **with**
  ```
      if false:
        result.add("'\\''")
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: a value survives quoting byte for byte

### Q2 — posix quote escapes a single quote wrongly

* **replace** `result.add("'\\''")`
* **with** `result.add("\\'")`
* **before** survived
* **after** killed by `SURFACES` — posix: a value survives quoting byte for byte

### Q3 — posix quote has no opening quote

* **replace**
  ```
  proc posixQuote(value: string): string =
    result = "'"
  ```
* **with**
  ```
  proc posixQuote(value: string): string =
    result = ""
  ```
* **before** survived
* **after** killed by `SURFACES` — each shell format renders that shell's syntax; posix: a value survives quoting byte for byte; posix: set, unset, prepend, append and cd act in the shell; posix: the artifact's own ops come after its preOps and before its extraOps

### Q4 — fish quote does not escape a backslash

* **replace**
  ```
  of '\\':
        result.add("\\\\")
  ```
* **with**
  ```
  of '\\':
        result.add("\\")
  ```
* **before** survived
* **after** killed by `SURFACES` — fish: quoting, unset, prepend, append and cd

### Q5 — fish quote does not escape a single quote

* **replace** `result.add("\\'")`
* **with** `result.add("'")`
* **before** survived
* **after** killed by `SURFACES` — fish: quoting, unset, prepend, append and cd

### Q6 — powershell quote does not double a single quote

* **replace** `"'" & value.replace("'", "''") & "'"`
* **with** `"'" & value & "'"`
* **before** survived
* **after** killed by `SURFACES` — powershell: quoting, unset, prepend with its separator, and a literal location

### D1 — REPRO_DEV_ENV_ARTIFACT emitted even without a path

* **replace**
  ```
  if artifactPath.len > 0:
      result.add
  ```
* **with**
  ```
  if artifactPath.len >= 0:
      result.add
  ```
* **before** survived
* **after** killed by `SURFACES` — without an artifact path no artifact variable is set

### D2 — REPRO_DEV_ENV_ARTIFACT never emitted

* **replace**
  ```
  if artifactPath.len > 0:
      result.add
  ```
* **with**
  ```
  if false:
      result.add
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps; metadata names the artifact, project, activities, tasks and services

### D3 — project root metadata empty

* **replace** `value: artifact.projectRoot))`
* **with** `value: ""))`
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps; metadata names the artifact, project, activities, tasks and services; a recipe op cannot overwrite the activation's own metadata

### D4 — selected activities joined with `;`

* **replace** `value: artifact.selectedActivities.join(",")))`
* **with** `value: artifact.selectedActivities.join(";")))`
* **before** survived
* **after** killed by `SURFACES` — metadata names the artifact, project, activities, tasks and services

### D5 — task names dropped

* **replace** `value: artifact.tasks.mapIt(it.name).join(",")))`
* **with** `value: ""))`
* **before** survived
* **after** killed by `SURFACES` — metadata names the artifact, project, activities, tasks and services

### D6 — service names read from tasks

* **replace** `value: artifact.services.mapIt(it.name).join(",")))`
* **with** `value: artifact.tasks.mapIt(it.name).join(",")))`
* **before** survived
* **after** killed by `SURFACES` — metadata names the artifact, project, activities, tasks and services

### A1 — preOps applied after the recipe's shellOps

* **replace**
  ```
    for op in preOps:
      result.add(op)
    for op in artifact.shellOps:
      result.add(op)
  ```
* **with**
  ```
    for op in artifact.shellOps:
      result.add(op)
    for op in preOps:
      result.add(op)
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps; preOps, then the artifact's ops, then extraOps

### A2 — extraOps applied before the recipe's shellOps

* **replace**
  ```
    for op in artifact.shellOps:
      result.add(op)
    # W2
  ```
* **with**
  ```
    for op in extraOps:
      result.add(op)
    for op in artifact.shellOps:
      result.add(op)
    if false:
     for op in extraOps:
      result.add(op)
    # W2
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps

### A3 — preOps dropped

* **replace**
  ```
    for op in preOps:
      result.add(op)
  ```
* **with**
  ```
    for op in preOps:
      discard op
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps; preOps, then the artifact's ops, then extraOps

### A4 — extraOps dropped

* **replace**
  ```
    for op in extraOps:
      result.add(op)
    result.add(metadataOps
  ```
* **with**
  ```
    for op in extraOps:
      discard op
    result.add(metadataOps
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps; preOps, then the artifact's ops, then extraOps

### A5 — metadata applied before the recipe's ops (recipe can override it)

* **replace**
  ```
    result = @[]
    for op in preOps:
  ```
* **with**
  ```
    result = metadataOps(artifact, artifactPath)
    for op in preOps:
  ```
* **before** survived
* **after** survived — **EQUIVALENT: the mutant adds the metadata at the front but leaves the original copy at the end, which still wins; A7 is the mutant this one was meant to be, and it is killed**

### A6 — recipe shellOps dropped

* **replace**
  ```
    for op in artifact.shellOps:
      result.add(op)
  ```
* **with**
  ```
    for op in artifact.shellOps:
      discard op
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps; preOps, then the artifact's ops, then extraOps; run: the command is found on the activated PATH and gets argv, environment and directory; exec: the replacement gets argv, environment and directory, and its exit status is the caller's; shell: started with the environment and directory, its exit status returned

### R1 — posix renderer skips the name check

* **replace**
  ```
      requireEnvName(op.name)
      let sep = if op.separator.len > 0: op.separator else: $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("export "
  ```
* **with**
  ```
      let sep = if op.separator.len > 0: op.separator else: $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("export "
  ```
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### R2 — posix renderer ignores a custom separator

* **replace**
  ```
      let sep = if op.separator.len > 0: op.separator else: $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("export "
  ```
* **with**
  ```
      let sep = $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("export "
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: set, unset, prepend, append and cd act in the shell

### R3 — posix unset dropped

* **replace** `result.add("unset " & op.name & "\n")`
* **with** `discard`
* **before** survived
* **after** killed by `SURFACES` — posix: set, unset, prepend, append and cd act in the shell

### R4 — posix prepend renders an append

* **replace**
  ```
  "  export " & op.name & "=" & posixQuote(op.value) &
          posixQuote(sep) & "\"$" & op.name & "\"\n"
  ```
* **with**
  ```
  "  export " & op.name & "=\"$" & op.name & "\"" &
          posixQuote(sep) & posixQuote(op.value) & "\n"
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: set, unset, prepend, append and cd act in the shell; posix: the artifact's own ops come after its preOps and before its extraOps

### R5 — posix prepend condition inverted

* **replace**
  ```
  result.add("if [ -n \"${" & op.name & ":-}\" ]; then\n")
        result.add("  export " & op.name & "=" & posixQuote(op.value) &
  ```
* **with**
  ```
  result.add("if [ -z \"${" & op.name & ":-}\" ]; then\n")
        result.add("  export " & op.name & "=" & posixQuote(op.value) &
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: set, unset, prepend, append and cd act in the shell; posix: the artifact's own ops come after its preOps and before its extraOps

### R6 — posix append renders a prepend

* **replace**
  ```
  "  export " & op.name & "=\"$" & op.name & "\"" &
          posixQuote(sep) & posixQuote(op.value) & "\n"
  ```
* **with**
  ```
  "  export " & op.name & "=" & posixQuote(op.value) &
          posixQuote(sep) & "\"$" & op.name & "\"\n"
  ```
* **before** survived
* **after** killed by `SURFACES` — posix: set, unset, prepend, append and cd act in the shell

### R7 — posix working directory dropped

* **replace** `result.add("cd " & posixQuote(op.value) & "\n")`
* **with** `discard`
* **before** survived
* **after** killed by `SURFACES` — posix: set, unset, prepend, append and cd act in the shell

### R8 — posix set is not exported

* **replace** `result.add("export " & op.name & "=" & posixQuote(op.value) & "\n")`
* **with** `result.add(op.name & "=" & posixQuote(op.value) & "\n")`
* **before** survived
* **after** killed by `SURFACES` — each shell format renders that shell's syntax; posix: a value survives quoting byte for byte; posix: set, unset, prepend, append and cd act in the shell; posix: the artifact's own ops come after its preOps and before its extraOps

### F1 — fish renderer skips the name check

* **replace**
  ```
      requireEnvName(op.name)
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("set -gx "
  ```
* **with**
  ```
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("set -gx "
  ```
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### F2 — fish set is not exported

* **replace**
  ```
  result.add("set -gx " & op.name & " " & fishQuote(op.value) & "\n")
      of deskUnsetEnv:
  ```
* **with**
  ```
  result.add("set -g " & op.name & " " & fishQuote(op.value) & "\n")
      of deskUnsetEnv:
  ```
* **before** survived
* **after** killed by `SURFACES` — each shell format renders that shell's syntax; fish: quoting, unset, prepend, append and cd

### F3 — fish unset dropped

* **replace** `result.add("set -e " & op.name & "\n")`
* **with** `discard`
* **before** survived
* **after** killed by `SURFACES` — fish: quoting, unset, prepend, append and cd

### F4 — fish prepend renders an append

* **replace**
  ```
  result.add("  set -gx " & op.name & " " & fishQuote(op.value) &
          " $" & op.name & "\n")
  ```
* **with**
  ```
  result.add("  set -gx " & op.name & " $" & op.name & " " &
          fishQuote(op.value) & "\n")
  ```
* **before** survived
* **after** killed by `SURFACES` — fish: quoting, unset, prepend, append and cd

### F5 — fish working directory dropped

* **replace** `result.add("cd " & fishQuote(op.value) & "\n")`
* **with** `discard`
* **before** survived
* **after** killed by `SURFACES` — fish: quoting, unset, prepend, append and cd

### W1 — powershell renderer skips the name check

* **replace**
  ```
      requireEnvName(op.name)
      let sep = if op.separator.len > 0: op.separator else: $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("$env:"
  ```
* **with**
  ```
      let sep = if op.separator.len > 0: op.separator else: $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("$env:"
  ```
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### W2 — powershell renderer ignores a custom separator

* **replace**
  ```
      let sep = if op.separator.len > 0: op.separator else: $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("$env:"
  ```
* **with**
  ```
      let sep = $PathSep
      case op.kind
      of deskSetEnv, deskSetPathList:
        result.add("$env:"
  ```
* **before** survived
* **after** killed by `SURFACES` — powershell: quoting, unset, prepend with its separator, and a literal location

### W3 — powershell unset dropped

* **replace**
  ```
  result.add("Remove-Item Env:" & op.name &
          " -ErrorAction SilentlyContinue\n")
  ```
* **with** `discard`
* **before** survived
* **after** killed by `SURFACES` — powershell: quoting, unset, prepend with its separator, and a literal location

### W4 — powershell prepend renders an append

* **replace**
  ```
  powerShellQuote(op.value) &
          " + " & powerShellQuote(sep) & " + $env:" & op.name & "\n")
  ```
* **with**
  ```
  "$env:" & op.name &
          " + " & powerShellQuote(sep) & " + " & powerShellQuote(op.value) & "\n")
  ```
* **before** survived
* **after** killed by `SURFACES` — powershell: quoting, unset, prepend with its separator, and a literal location

### W5 — powershell location not literal

* **replace** `result.add("Set-Location -LiteralPath " & powerShellQuote(op.value) & "\n")`
* **with** `result.add("Set-Location " & powerShellQuote(op.value) & "\n")`
* **before** survived
* **after** killed by `SURFACES` — powershell: quoting, unset, prepend with its separator, and a literal location

### S1 — shell-op json rendering falls back to posix

* **replace**
  ```
  raise newException(ValueError,
        "json rendering requires the full dev-env artifact")
  ```
* **with** `renderPosix(ops)`
* **before** survived
* **after** killed by `SURFACES` — json needs the whole artifact, not shell ops

### S2 — fish format rendered as posix

* **replace**
  ```
    of depFish:
      renderFish(ops)
  ```
* **with**
  ```
    of depFish:
      renderPosix(ops)
  ```
* **before** survived
* **after** killed by `SURFACES` — each shell format renders that shell's syntax; fish: quoting, unset, prepend, append and cd

### S3 — powershell format rendered as posix

* **replace**
  ```
    of depPowerShell:
      renderPowerShell(ops)
  ```
* **with**
  ```
    of depPowerShell:
      renderPosix(ops)
  ```
* **before** survived
* **after** killed by `SURFACES` — each shell format renders that shell's syntax; powershell: quoting, unset, prepend with its separator, and a literal location

### S4 — json artifact output loses its trailing newline

* **replace** `toJsonInspection(artifact) & "\n"`
* **with** `toJsonInspection(artifact)`
* **before** survived
* **after** killed by `SURFACES` — json output is the artifact's inspection document and ends the line

### S5 — rendered artifact drops the artifact path

* **replace** `renderDevEnvShellOps(activationOps(artifact, artifactPath, extraOps, preOps),`
* **with** `renderDevEnvShellOps(activationOps(artifact, "", extraOps, preOps),`
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps

### S6 — rendered artifact drops the extraOps

* **replace** `renderDevEnvShellOps(activationOps(artifact, artifactPath, extraOps, preOps),`
* **with** `renderDevEnvShellOps(activationOps(artifact, artifactPath, [], preOps),`
* **before** survived
* **after** killed by `SURFACES` — posix: the artifact's own ops come after its preOps and before its extraOps

### O1 — applyShellOp skips the name check

* **replace**
  ```
    requireEnvName(op.name)
    let sep
  ```
* **with** `  let sep`
* **before** survived
* **after** killed by `SURFACES` — an invalid name is refused by every surface

### O2 — applyShellOp ignores a custom separator

* **replace**
  ```
    let sep = if op.separator.len > 0: op.separator else: $PathSep
    case op.kind
    of deskSetEnv, deskSetPathList:
      env[op.name]
  ```
* **with**
  ```
    let sep = $PathSep
    case op.kind
    of deskSetEnv, deskSetPathList:
      env[op.name]
  ```
* **before** killed by `PATH_OPS` — prepending an absent entry puts it first; prepending a present entry moves it to the front; prepending twice is the same as prepending once; a whole activation applied twice does not grow the list; appending moves an entry to the end; appending twice is the same as appending once
* **after** killed by `PATH_OPS` — prepending an absent entry puts it first; prepending a present entry moves it to the front; prepending twice is the same as prepending once; a whole activation applied twice does not grow the list; appending moves an entry to the end; appending twice is the same as appending once

### O3 — unset is a no-op

* **replace** `env.del(op.name)`
* **with** `discard`
* **before** survived
* **after** killed by `SURFACES` — unset removes the variable

### O4 — prepend of the only entry leaves a trailing separator

* **replace** `if rest.len == 0: op.value else: op.value & sep & rest`
* **with** `op.value & sep & rest`
* **before** survived
* **after** killed by `SURFACES` — moving the only entry leaves no stray separator

### O5 — append of the only entry leaves a leading separator

* **replace** `if rest.len == 0: op.value else: rest & sep & op.value`
* **with** `rest & sep & op.value`
* **before** survived
* **after** killed by `SURFACES` — moving the only entry leaves no stray separator

### O6 — prepend into an empty list takes the general path

* **replace**
  ```
      let current = env.getOrDefault(op.name)
      env[op.name] =
        if current.len == 0:
          op.value
        else:
          let rest = current.withoutPathEntry(op.value, sep)
          if rest.len == 0: op.value else: op.value
  ```
* **with**
  ```
      let current = env.getOrDefault(op.name)
      env[op.name] =
        if current.len == 0 and false:
          op.value
        else:
          let rest = current.withoutPathEntry(op.value, sep)
          if rest.len == 0: op.value else: op.value
  ```
* **before** survived
* **after** survived — **EQUIVALENT: with an empty list `withoutPathEntry` returns "", so the general path takes the `rest.len == 0` arm and yields the same value**

### O7 — an empty working-directory op clears the working directory

* **replace**
  ```
      if op.value.len > 0:
        workingDirectory = op.value
  ```
* **with**
  ```
      if true:
        workingDirectory = op.value
  ```
* **before** survived
* **after** killed by `SURFACES` — an empty working-directory op changes nothing

### O8 — working-directory op does not set PWD

* **replace** `env["PWD"] = op.value`
* **with** `discard`
* **before** survived
* **after** killed by `SURFACES` — a working-directory op moves the working directory and PWD

### O9 — working-directory op ignored

* **replace**
  ```
        workingDirectory = op.value

  ```
* **with**
  ```
        discard

  ```
* **before** survived
* **after** killed by `SURFACES` — a working-directory op moves the working directory and PWD

### O10 — path entries are never removed (duplicates kept)

* **replace** `if not samePathEntry(element, entry):`
* **with** `if true or not samePathEntry(element, entry):`
* **before** killed by `PATH_OPS` — prepending a present entry moves it to the front; prepending twice is the same as prepending once; a whole activation applied twice does not grow the list; appending moves an entry to the end; appending twice is the same as appending once
* **after** killed by `SURFACES` — moving the only entry leaves no stray separator

### O11 — POSIX path entries compared case-insensitively

* **replace**
  ```
    else:
      a == b
  ```
* **with**
  ```
    else:
      cmpIgnoreCase(a, b) == 0
  ```
* **before** survived
* **after** killed by `SURFACES` — POSIX path entries differing only in case are different entries

### C1 — x86_64 host spelling not recognised

* **replace** `if hostCpu notin ["amd64", "x86_64"] or`
* **with** `if hostCpu notin ["amd64"] or`
* **before** survived
* **after** killed by `SURFACES` — an x86_64 host is the same x64 host as amd64

### C2 — any one selected activity is enough

* **replace** `profile.activityRequirements.allIt(it in artifact.selectedActivities)`
* **with** `profile.activityRequirements.allIt(it in artifact.selectedActivities or true)`
* **before** killed by `MSVC` — MinGW-only and inactive consumers get no MSVC environment
* **after** killed by `MSVC` — MinGW-only and inactive consumers get no MSVC environment

### C3 — merged table is case-sensitive

* **replace**
  ```
    result = newStringTable(modeCaseInsensitive)
    for key, value in environment.pairs:
      result[key] = value
  ```
* **with**
  ```
    result = newStringTable(modeCaseSensitive)
    for key, value in environment.pairs:
      result[key] = value
  ```
* **before** survived
* **after** killed by `SURFACES` — the merged block looks names up case-insensitively, as Windows does

### C4 — merge without a consumer returns an empty table

* **replace**
  ```
    for key, value in environment.pairs:
      result[key] = value
    if hostCpu
  ```
* **with**
  ```
    for key, value in environment.pairs:
      discard
    if hostCpu
  ```
* **before** killed by `MSVC` — MinGW-only and inactive consumers get no MSVC environment
* **after** killed by `SURFACES` — the merged block looks names up case-insensitively, as Windows does

### C5 — consumer check dropped

* **replace**
  ```
  or
        not artifact.declaresMsvcConsumer():
  ```
* **with**
  ```
  or
        false:
  ```
* **before** killed by `MSVC` — MinGW-only and inactive consumers get no MSVC environment
* **after** killed by `MSVC` — MinGW-only and inactive consumers get no MSVC environment

### E1 — defaultWorkingDirectory ignored

* **replace**
  ```
      if defaultWorkingDirectory.len > 0:
        defaultWorkingDirectory
  ```
* **with**
  ```
      if false:
        defaultWorkingDirectory
  ```
* **before** survived
* **after** killed by `SURFACES` — the working directory is the caller's default, else the project root

### E2 — project root no longer the default working directory

* **replace**
  ```
      else:
        artifact.projectRoot
    for op in activationOps
  ```
* **with**
  ```
      else:
        ""
    for op in activationOps
  ```
* **before** survived
* **after** killed by `SURFACES` — the working directory is the caller's default, else the project root; run: the command is found on the activated PATH and gets argv, environment and directory; exec: the replacement gets argv, environment and directory, and its exit status is the caller's; shell: started with the environment and directory, its exit status returned

### E3 — activated environment does not inherit the caller's

* **replace** `  result.env = baseEnvironment()`
* **with** `  result.env = newStringTable(modeCaseSensitive)`
* **before** survived
* **after** killed by `SURFACES` — the caller's environment is inherited

### E4 — activated environment drops the artifact path

* **replace**
  ```
    for op in activationOps(artifact, artifactPath, extraOps, preOps):
      result.env.applyShellOp
  ```
* **with**
  ```
    for op in activationOps(artifact, "", extraOps, preOps):
      result.env.applyShellOp
  ```
* **before** survived
* **after** killed by `SURFACES` — metadata names the artifact, project, activities, tasks and services

### X1 — a command with a directory is searched on PATH

* **replace**
  ```
  if command.len == 0 or command.containsPathSeparator():
      return command
  ```
* **with**
  ```
  if command.len == 0:
      return command
  ```
* **before** survived
* **after** killed by `SURFACES` — a name written with a directory is not searched for

### X2 — an empty activated PATH entry stands for the working directory

* **replace**
  ```
      if dir.len == 0:
        continue
      let candidate = executableCandidate(dir, command, workingDirectory)
  ```
* **with**
  ```
      if dir.len == 0:
        discard
      let candidate = executableCandidate(dir, command, workingDirectory)
  ```
* **before** survived
* **after** killed by `SURFACES` — an empty entry never stands for the working directory; an unresolved name comes back as written

### X3 — unresolved command returns empty

* **replace**
  ```
        return candidate
    command

  ```
* **with**
  ```
        return candidate
    ""

  ```
* **before** survived
* **after** killed by `SURFACES` — an empty entry never stands for the working directory; an unresolved name comes back as written

### X4 — relative PATH entry not taken under the working directory

* **replace** `if dir.isAbsolute or workingDirectory.len == 0:`
* **with** `if true or dir.isAbsolute or workingDirectory.len == 0:`
* **before** survived
* **after** killed by `SURFACES` — a relative entry is taken under the activated working directory

### X5 — first PATH entry returned whether or not the file exists

* **replace**
  ```
    if fileExists(direct):
      return direct
  ```
* **with**
  ```
    if true or fileExists(direct):
      return direct
  ```
* **before** survived
* **after** killed by `SURFACES` — a bare name is found on the activated PATH, not the caller's; an empty entry never stands for the working directory; an unresolved name comes back as written

### X6 — activated command looked up on the caller's PATH

* **replace** `let pathValue = env.getOrDefault("PATH")`
* **with** `let pathValue = getEnv("PATH")`
* **before** survived
* **after** killed by `SURFACES` — a bare name is found on the activated PATH, not the caller's; a relative entry is taken under the activated working directory; run: the command is found on the activated PATH and gets argv, environment and directory; exec: the replacement gets argv, environment and directory, and its exit status is the caller's

### H1 — a shell written with a directory is not made absolute

* **replace** `    return absolutePath(command)`
* **with** `    return command`
* **before** survived
* **after** killed by `SURFACES` — a shell written with a directory is the absolute file under the caller's directory

### H2 — an empty caller PATH entry stands for the current directory

* **replace**
  ```
      if dir.len == 0:
        continue
      let candidate = executableCandidate(dir, command, callerDirectory)
  ```
* **with**
  ```
      if dir.len == 0:
        discard
      let candidate = executableCandidate(dir, command, callerDirectory)
  ```
* **before** survived
* **after** killed by `SURFACES` — an empty caller PATH entry never stands for the current directory

### H3 — non-executable file accepted as a shell

* **replace**
  ```
  if access(candidate.cstring, X_OK) != 0:
          continue
  ```
* **with**
  ```
  if false and access(candidate.cstring, X_OK) != 0:
          continue
  ```
* **before** survived
* **after** killed by `SURFACES` — only an executable file is a shell

### H4 — a relative caller PATH entry yields a relative path

* **replace** `return absolutePath(candidate, callerDirectory)`
* **with** `return candidate`
* **before** survived
* **after** survived — **EQUIVALENT: `callerDirectory` is `getCurrentDir()`, which is absolute, so `executableCandidate` already returns an absolute path for a relative entry and `absolutePath` leaves it as it is**

### H5 — relative caller PATH entry resolved without the caller directory

* **replace** `executableCandidate(dir, command, callerDirectory)`
* **with** `executableCandidate(dir, command, "")`
* **before** survived
* **after** survived — **EQUIVALENT: `callerDirectory` is the process's current directory, so a relative candidate resolved against "" names the same file, and `absolutePath(candidate, callerDirectory)` makes it the same absolute path**

### H6 — empty shell returns empty instead of raising

* **replace** `raise newException(ValueError, "dev-env shell path is empty")`
* **with** `return ""`
* **before** survived
* **after** killed by `SURFACES` — an empty or missing shell is refused, with code 2 when missing

### H7 — missing shell returns empty instead of raising

* **replace**
  ```
    if result.len == 0:
      raiseOSError(OSErrorCode(2)
  ```
* **with**
  ```
    if false:
      raiseOSError(OSErrorCode(2)
  ```
* **before** survived
* **after** killed by `SURFACES` — an empty or missing shell is refused, with code 2 when missing; an empty caller PATH entry never stands for the current directory

### H8 — missing shell raises with the wrong code

* **replace** `raiseOSError(OSErrorCode(2),`
* **with** `raiseOSError(OSErrorCode(1),`
* **before** survived
* **after** killed by `SURFACES` — an empty or missing shell is refused, with code 2 when missing

### H9 — caller lookup returns the bare name when not found

* **replace**
  ```
      return absolutePath(candidate, callerDirectory)
    ""
  ```
* **with**
  ```
      return absolutePath(candidate, callerDirectory)
    command
  ```
* **before** survived
* **after** killed by `SURFACES` — an empty or missing shell is refused, with code 2 when missing; an empty caller PATH entry never stands for the current directory; shell: a name the caller cannot find is not started from the project

### U1 — run: argv starts at the second argument

* **replace** `for i in 1 ..< command.len:`
* **with** `for i in 2 ..< command.len:`
* **before** survived
* **after** killed by `SURFACES` — run: the command is found on the activated PATH and gets argv, environment and directory

### U2 — run: child does not get the activated environment

* **replace**
  ```
      env = activation.env,
      workingDir = activation.workingDirectory,
      options = {poUsePath, poParentStreams})
  ```
* **with**
  ```
      env = nil,
      workingDir = activation.workingDirectory,
      options = {poUsePath, poParentStreams})
  ```
* **before** survived
* **after** killed by `SURFACES` — run: the command is found on the activated PATH and gets argv, environment and directory

### U3 — run: child does not get the working directory

* **replace**
  ```
      env = activation.env,
      workingDir = activation.workingDirectory,
      options = {poUsePath, poParentStreams})
  ```
* **with**
  ```
      env = activation.env,
      workingDir = "",
      options = {poUsePath, poParentStreams})
  ```
* **before** survived
* **after** killed by `SURFACES` — run: the command is found on the activated PATH and gets argv, environment and directory

### U4 — run: exit status discarded

* **replace**
  ```
    result = process.waitForExit()
    process.close()

  proc execActivatedCommand
  ```
* **with**
  ```
    discard process.waitForExit()
    process.close()

  proc execActivatedCommand
  ```
* **before** survived
* **after** killed by `SURFACES` — run: the command is found on the activated PATH and gets argv, environment and directory

### U5 — run: command not resolved on the activated PATH

* **replace**
  ```
    let executable = resolveFromActivatedPath(command[0], activation.env,
      activation.workingDirectory)
    var process
  ```
* **with**
  ```
    let executable = command[0]
    var process
  ```
* **before** survived
* **after** killed by `SURFACES` — run: the command is found on the activated PATH and gets argv, environment and directory

### U6 — run: empty command not refused

* **replace**
  ```
    if command.len == 0:
      raise newException(ValueError, "dev-env command is empty")
    let activation = activatedEnvironment(artifact, artifactPath,
      defaultWorkingDirectory, extraOps, preOps)
    var childArgs
  ```
* **with**
  ```
    if false:
      raise newException(ValueError, "dev-env command is empty")
    let activation = activatedEnvironment(artifact, artifactPath,
      defaultWorkingDirectory, extraOps, preOps)
    var childArgs
  ```
* **before** survived
* **after** killed by `SURFACES` — run: an empty command is refused

### T1 — exec: unresolved bare name executed relative to the working directory

* **replace**
  ```
      if not executable.containsPathSeparator():
        raiseOSError
  ```
* **with**
  ```
      if false:
        raiseOSError
  ```
* **before** survived
* **after** killed by `SURFACES` — exec: a bare name missing from the activated PATH is not run from the working directory

### T2 — exec: child does not get the activated environment

* **replace** `      environment.add(key & "=" & value)`
* **with** `      discard`
* **before** survived
* **after** killed by `SURFACES` — exec: the replacement gets argv, environment and directory, and its exit status is the caller's

### T3 — exec: working directory not entered

* **replace**
  ```
        if activation.workingDirectory.len > 0:
          setCurrentDir(activation.workingDirectory)
  ```
* **with**
  ```
        if false:
          setCurrentDir(activation.workingDirectory)
  ```
* **before** survived
* **after** killed by `SURFACES` — exec: the replacement gets argv, environment and directory, and its exit status is the caller's

### T4 — exec: caller's working directory not restored on failure

* **replace** `      setCurrentDir(previousDirectory)`
* **with** `      discard previousDirectory`
* **before** survived
* **after** killed by `SURFACES` — exec: a failed replacement raises and restores the caller's directory

### T5 — exec: a failed replacement returns silently

* **replace** `      raiseOSError(error, "cannot execute " & command[0])`
* **with** `      discard error`
* **before** survived
* **after** killed by `SURFACES` — exec: a failed replacement raises and restores the caller's directory

### T6 — exec: missing command raises with the wrong code

* **replace** `raiseOSError(OSErrorCode(ENOENT), "cannot execute " & command[0])`
* **with** `raiseOSError(OSErrorCode(EACCES), "cannot execute " & command[0])`
* **before** survived
* **after** killed by `SURFACES` — exec: a bare name missing from the activated PATH is not run from the working directory

### K1 — spawn: shell not looked up on the caller's side

* **replace** `let shellExecutable = callerShellExecutable(shellPath)`
* **with** `let shellExecutable = shellPath`
* **before** survived
* **after** killed by `SURFACES` — shell: a name the caller cannot find is not started from the project

### K2 — spawn: shell does not get the activated environment

* **replace**
  ```
      env = activation.env,
      workingDir = activation.workingDirectory,
      options = {poParentStreams})
  ```
* **with**
  ```
      env = nil,
      workingDir = activation.workingDirectory,
      options = {poParentStreams})
  ```
* **before** survived
* **after** killed by `SURFACES` — shell: started with the environment and directory, its exit status returned

### K3 — spawn: shell does not get the working directory

* **replace**
  ```
      env = activation.env,
      workingDir = activation.workingDirectory,
      options = {poParentStreams})
  ```
* **with**
  ```
      env = activation.env,
      workingDir = "",
      options = {poParentStreams})
  ```
* **before** survived
* **after** killed by `SURFACES` — shell: started with the environment and directory, its exit status returned

### K4 — spawn: exit status discarded

* **replace**
  ```
  options = {poParentStreams})
    result = process.waitForExit()
  ```
* **with**
  ```
  options = {poParentStreams})
    discard process.waitForExit()
  ```
* **before** survived
* **after** killed by `SURFACES` — shell: started with the environment and directory, its exit status returned

### A7 — metadata moved in front of every op (a recipe op can overwrite it)

* **replace**
  ```
    for op in extraOps:
      result.add(op)
    result.add(metadataOps(artifact, artifactPath))
  ```
* **with**
  ```
    for op in extraOps:
      result.add(op)
    result.insert(metadataOps(artifact, artifactPath), 0)
  ```
* **before** survived
* **after** killed by `SURFACES` — a recipe op cannot overwrite the activation's own metadata
