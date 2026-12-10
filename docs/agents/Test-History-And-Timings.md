# Test History and Timings

How long a build action or a test took, how much memory it used and how it
ended are recorded by **RunQuota**, the host-wide lease daemon that
Reprobuild runs every action under. Each admitted process can leave one row
in RunQuota's observation store. That store is the only durable record:
runner output is not kept, and `.nimtest/history.db` is a retired backend
that no longer receives data.

**Read the
[RunQuota Intro for Agents](https://github.com/metacraft-labs/runquota/blob/agents/docs/agents/RunQuota-Intro-for-Agents.md)
first.** It is the single guide to the store: the three checks to make
before you trust an empty answer, what a row holds, the
`runquota stats capture | top | export | summary` verbs and their exit codes,
and `jq` recipes for baselines, flakes and peak memory. If `runquota` is
checked out next to `reprobuild` in your workspace, the same file is at
`../runquota/docs/agents/RunQuota-Intro-for-Agents.md`.

This page holds only what Reprobuild adds: the keys its rows are filed
under.

## The Keys Reprobuild Writes

Rows are grouped by their stats key (`command_stats_id`), and every RunQuota
query matches a key exactly. Reprobuild sets it in three places:

| What ran | Its stats key |
|---|---|
| A build action | The action's `commandStatsId`, which a recipe passes to the action it declares (the `repro.nim` standard-library actions take a `commandStatsId = ""` parameter). The lease's label is the action id. |
| A test run per test by the Nim `unittest` tests fragment | `<stats name>::<test name>` for each test, `<stats name>::<test name>::compile` for a per-test compile, and `<stats name>` for one run of a whole binary that has no tests entry point. The stats name defaults to the test binary's path. Each key is used verbatim when it fits in 64 bytes, and shortened as the CodeTracer runner's ids are (next row) when it does not. |
| A test recorded by the CodeTracer test runner | The test id, verbatim when it fits in 64 bytes. A longer id keeps a prefix, then `~` and a 16-digit hexadecimal hash of the whole id, because the protocol truncates keys past 64 bytes and would otherwise pool two tests under one key. Its runs carry `run_tool` = `ct-test-runner`. |

RunQuota cuts any key longer than 64 bytes to 64 bytes, so Reprobuild never
sends a longer one: every key above that would exceed the limit keeps its
first 47 bytes, then `~` and the hash (`repro_core/command_stats_id`). Two
tests whose keys share their first 64 bytes therefore keep separate figures,
and a test's run and its per-test compile do too. A shortened key is stable,
so it is the same on every listing of the same test.

Do not build a key by hand from this table. List the keys the host holds
with `runquota stats top` and copy one:

```sh
runquota stats top --limit 50   # costliest keys on this hardware
runquota stats summary KEY      # baseline, outcomes, last pass and fail
```

## Peak Memory of a Whole Process Tree

By default a row's `peak_rss_bytes` is the largest single process, not the
sum over the tree, and `max_processes` is not sampled. Sampling the whole
tree is a switch of the launching client, which for an action is Reprobuild:
set `RUNQUOTA_MEASUREMENT=tree-sampling=on` in the environment `repro` runs
in. It is off by default because it costs more than RunQuota's measurement
budget allows.
