## The enforcement record in Reprobuild's build header and run report states
## the `qos` (macOS) and `job-priority` (Windows) switches as RunQuota's own
## launchers resolve them: the client variable when it is set, else the host
## file's `[enforcement]` table.
##
## The record states what RunQuota enforces below admission on this host; on
## macOS it holds the background policy exactly when the `qos` switch is on.
## Each switch is a key of the host file's `[enforcement]` table
## (`/etc/runquota/runquotad.toml`), overridden per user by `RUNQUOTA_QOS` /
## `RUNQUOTA_JOB_PRIORITY`, `off` winning.
##
## The defect this guards: `runQuotaEnforcementRecord` read the cgroup switch
## from the host file but left the other two at the environment-only
## defaults, so a host file that turned `qos` on had the launchers apply the
## background policy while the build header said `priority=admission-only`,
## "off by default (the host file does not set [enforcement] qos = \"on\")".
##
## Assertions (each fails if the record reads the environment only):
##
##  1. macOS, `[enforcement] qos = "on"`, `RUNQUOTA_QOS` unset: `reclaimed`
##     is `enforced` and `priority` `degraded` in the record, the header line
##     and the report's `enforcement.mechanisms`; no "qos priority off" gap.
##  2. macOS, the same file with `RUNQUOTA_QOS=off`: off, and the gap says
##     the variable turned it off (the variable still wins).
##  3. Windows, `[enforcement] job-priority = "on"`: `priority` is held by
##     the Job Object priority class, not `admission-only`.
##  4. The record is the one `runquota status` builds: its switch-driven
##     entries equal RunQuota's `launcherEnforcementRecord` for the same file
##     and root, so the two cannot drift.
##
## NO MOCKS: real host files in a scratch directory, the real environment
## variables (saved and restored), Reprobuild's real record, header and
## report derivations, and RunQuota's real record builder. This host is
## Linux; the macOS and Windows records are asked for by OS name, the seam
## RunQuota's record builder already takes. Placement is kept off
## (`RUNQUOTA_CGROUP_ROOT=off`) so nothing probes the user's cgroup root.

import std/[json, os, strutils, unittest]

import repro_cli_support
import repro_runquota
import runquota_cli_support/launcher_enforcement
import runquota_process/enforcement
import runquota_process/job_priority
import runquota_process/qos_priority

let scratch = getTempDir() / ("repro-enforcement-switches-" &
  $getCurrentProcessId())
createDir(scratch)

proc hostFile(name, body: string): string =
  result = scratch / name
  writeFile(result, body)

proc withEnv(name, value: string; body: proc ()) =
  ## Runs `body` with `name` set to `value` ("" unsets it), then restores it.
  let had = existsEnv(name)
  let previous = getEnv(name)
  if value.len == 0: delEnv(name) else: putEnv(name, value)
  try:
    body()
  finally:
    if had: putEnv(name, previous) else: delEnv(name)

proc entryOf(record: EnforcementRecord;
             mechanism: EnforcementMechanism): EnforcementEntry =
  for item in record.entries:
    if item.mechanism == mechanism:
      return item
  raise newException(KeyError, "no " & $mechanism & " entry")

proc reportLevel(record: EnforcementRecord; mechanism: string): string =
  ## The level the run report's `enforcement.mechanisms` carries.
  for item in parseJson(record.toJson())["mechanisms"]:
    if item["mechanism"].getStr == mechanism:
      return item["level"].getStr
  "missing"

let
  qosOnFile = hostFile("qos-on.toml", "[enforcement]\nqos = \"on\"\n")
  jobOnFile = hostFile("job-on.toml",
    "[enforcement]\njob-priority = \"on\"\n")

putEnv("RUNQUOTA_CGROUP_ROOT", "off")

suite "Reprobuild's enforcement record reads the host file's switches":
  test "macOS: the host file's qos = on is recorded on":
    withEnv(QosEnvVar, "", proc () =
      let record = runQuotaEnforcementRecord(qosOnFile, os = "macos")
      checkpoint(record.summaryLine)
      check record.entryOf(emReclaimed).level == elEnforced
      check record.entryOf(emPriority).level == elDegraded
      check record.reportLevel("reclaimed") == "enforced"
      check record.reportLevel("priority") == "degraded"
      let header = runQuotaEnforcementHeaderLine(record)
      check "reclaimed=enforced" in header
      check "qos priority off" notin header)

  test "macOS: RUNQUOTA_QOS=off still wins over the host file":
    withEnv(QosEnvVar, "off", proc () =
      let record = runQuotaEnforcementRecord(qosOnFile, os = "macos")
      check record.entryOf(emReclaimed).level == elDegraded
      check "turned off by RUNQUOTA_QOS=off" in
        runQuotaEnforcementHeaderLine(record))

  test "Windows: the host file's job-priority = on is recorded on":
    withEnv(JobPriorityEnvVar, "", proc () =
      let record = runQuotaEnforcementRecord(jobOnFile, os = "windows")
      checkpoint(record.summaryLine)
      check record.entryOf(emPriority).level == elDegraded
      check record.reportLevel("priority") == "degraded"
      check "job priority off" notin runQuotaEnforcementHeaderLine(record))

  test "the record is RunQuota's own launcher record":
    for (os, file) in [("macos", qosOnFile), ("windows", jobOnFile),
                       ("linux", qosOnFile)]:
      checkpoint(os)
      withEnv(QosEnvVar, "", proc () =
        withEnv(JobPriorityEnvVar, "", proc () =
          let ours = runQuotaEnforcementRecord(file, os = os)
          let theirs = launcherEnforcementRecord(
            launcherCgroupRoot(mayAsk = false, hostConfig = file),
            memoryCapMode = mcmOff, hostConfig = file, os = os)
          # The memory-cap mode is Reprobuild's to resolve, so the
          # memory-cap entry may differ; every switch-driven field agrees.
          check ours.placementProblem == theirs.placementProblem
          check ours.entryOf(emPriority) == theirs.entryOf(emPriority)
          check ours.entryOf(emReclaimed) == theirs.entryOf(emReclaimed)))

removeDir(scratch)
