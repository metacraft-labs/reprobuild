## What a build's RunQuota run is attributed to: the checkout it builds.
##
## Normative specification: ``RunQuota-Observation-Store.md`` § ``runs``
## ("a client inside a repository MUST state them") and § The identity chain
## (the repository id and the task), and
## ``Build-Layout-Analysis-And-Search.md`` § Telemetry changes (BLO-AREQ7).
##
## A build session states, when it registers, the WORKSPACE, COMMIT and
## BRANCH of the repository it builds (protocol minor ``RunAttributionMinor``),
## and names the repository in the task it declares for each execution. The
## build command reads all of it from git, once per build, in the project's
## directory (``repro_cli_support/run_attribution``, through Reprobuild's
## PATH-only git profile), and never from a path; this module holds the
## result for the sessions the build opens:
##
## * the commit is ``HEAD`` (40 or 64 lowercase hex digits);
## * the branch is ``HEAD``'s short symbolic name, empty on a detached head;
## * the repository is the canonical remote of ``origin``
##   (``runquota_core/identity_ids.canonicalRemote``), else ``local:`` and
##   the repository's root commit, else (a shallow clone, no root commit)
##   the empty repository;
## * the workspace id is that repository's id (``sha256:...``), which is
##   stable across clones and never a path.
##
## OUTSIDE A REPOSITORY NOTHING IS STATED, and the run's columns stay NULL.
## A failure to run git is the same as no repository: attribution is an
## observation, and an observation never fails or slows a build beyond the
## few git calls made once per build (OS-1, OS-4).

import std/strutils

import runquota_core
import runquota_core/identity_ids
import runquota_protocol

type
  ReproRunAttribution* = object
    stated*: RunAttribution
      ## What the session states when it registers. Empty fields are not
      ## stated.
    canonicalRemote*: string
      ## The repository the build's tasks belong to (``declareTask``): a
      ## canonical remote, a ``local:`` id, or "" for the empty repository.
    inRepository*: bool
      ## Whether the build runs inside a git checkout at all. Outside one no
      ## task is declared either.

const
  TaskKindAction* = "action"
    ## The task kind of a build action (`tasks.kind`). Its name is the
    ## action's id.

var currentAttribution: ReproRunAttribution
  ## What the next build session is attributed to, as the build command
  ## read it from git (``repro_cli_support/run_attribution``); empty -- no
  ## attribution, NULL columns -- until a command sets it.

proc setRunQuotaAttribution*(attribution: ReproRunAttribution) =
  ## Called by a build command, once, before the build opens a session.
  {.cast(gcsafe).}:
    currentAttribution = attribution

proc runQuotaAttribution*(): ReproRunAttribution =
  ## ``setRunQuotaAttribution``'s value, read by each session the build opens.
  {.cast(gcsafe).}:
    result = currentAttribution

proc taskNameFor*(actionId: string): string =
  ## The task name of an action: its id, which is the action's identity, or
  ## its content address when the id is beyond the task-name bound, so a
  ## long id still names one task.
  if validTaskContent(TaskKindAction, actionId):
    actionId
  else:
    contentAddress("reprobuild-action-task/1", [("action_id", actionId)])

