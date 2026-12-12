## A workspace verb's failure report names a credential-bearing url without
## its credential.
##
## A workspace verb that fails leaves `<verb>-failure-report.json` under the
## workspace root's `.repro/build/` without being asked
## (`flushStagedFailureReport`; `sync`, `pull`, `lock`, `push`, `status` and
## the other workspace verbs stage one), and the report quotes what the verb
## saw: remote urls, git's own output, refusals. The case stages a report
## the way a verb does, flushes it with a failing exit code and reads the
## file back: each url still names its host and path, as
## `https://***@host.invalid/…`, its query names stay, the file still parses,
## and `secret` is nowhere in it.
##
## Falsifiable: drop `redactUrlCredentials` from `flushStagedFailureReport`
## and the file holds `secret` four times; redact the report as one compact
## line and the second case's document no longer parses.

import std/[json, os, strutils, tempfiles, unittest]

import repro_cli_support

suite "workspace failure report redacts url credentials":

  test "a failed verb's report names each url without its credential":
    let root = createTempDir("repro-failure-report-cred-", "")
    defer: removeDir(root)
    let document = %*{
      "workspaceRoot": root,
      "repos": [
        {"name": "app", "fetchUrl": "https://user:secret@host.invalid/app",
         "error": "git fetch failed: fatal: unable to access " &
           "'https://user:secret@host.invalid/app/': The requested URL " &
           "returned error: 403"},
        {"name": "lib", "fetchUrl": "https://user:pa/ss-secret@host.invalid/lib",
         "error": ""}],
      "archive": "https://host.invalid/a.tgz?private_token=secret-token&ref=v1"}
    stageFailureReport(ReportSpec(), root, "sync", document)
    flushStagedFailureReport(1)
    let path = failureReportDestination(ReportSpec(), root, "sync", 1)
    check path.endsWith("sync-failure-report.json")
    require fileExists(path)
    let text = readFile(path)
    checkpoint(text)
    check "secret" notin text
    let report = parseJson(text)
    check report["verb"].getStr == "sync"
    check report["exitCode"].getInt == 1
    let repos = report["report"]["repos"]
    check repos[0]["fetchUrl"].getStr == "https://***@host.invalid/app"
    check "'https://***@host.invalid/app/'" in repos[0]["error"].getStr
    check repos[1]["fetchUrl"].getStr == "https://***@host.invalid/lib"
    check report["report"]["archive"].getStr ==
      "https://host.invalid/a.tgz?private_token=***&ref=v1"

  test "redacting the report leaves every other value of it intact":
    # `https://host:port/path` reads as a password cut short by its `/`, and
    # the search for that password's `@` stops at the end of a line. The
    # report is redacted one value to a line, so the owner's address on
    # another line is not taken for that `@`, and the document still parses.
    let root = createTempDir("repro-failure-report-shape-", "")
    defer: removeDir(root)
    stageFailureReport(ReportSpec(), root, "sync", %*{
      "repos": [{"name": "a", "hint": "https://host:port/path"}],
      "owner": "ops@corp.example"})
    flushStagedFailureReport(1)
    let path = failureReportDestination(ReportSpec(), root, "sync", 1)
    require fileExists(path)
    let text = readFile(path)
    checkpoint(text)
    let report = parseJson(text)
    check report["report"]["repos"][0]["hint"].getStr ==
      "https://host:port/path"
    check report["report"]["owner"].getStr == "ops@corp.example"
