## Workspace settings: value rules, shared-layer urls, role reports, and how
## `repro health` sees a retired settings file.
##
## - A settings key that must be non-empty (here `[records] url`) is refused
##   when it is the empty string, naming the key.
## - A `[verify]` table that does not set `require_signature` does not require
##   signatures.
## - A named shared `[[manifest]]` layer that declares no url takes its url
##   from the entry of the same name in `repro-workspace.local.toml`, and is
##   composed rather than skipped; with no local entry it is skipped.
## - A role report's fallback path is empty for a role declared directly, and
##   lists the chain for a role that fell back.
## - Under `toleratingMalformedWorkspaceFiles` (what `repro health` uses), a
##   retired `.repro-workspace.toml` is recorded as a workspace-settings
##   failure on the retired file; outside it, the file is refused.
##
## No mocks: real files in a temporary directory, the real readers.

import std/[options, os, strutils, tempfiles, unittest]

import repro_workspace_manifests

const header = "schema = \"reprobuild.workspace.settings.v1\"\n\n" &
  "[workspace]\nmainline = \"main\"\n\n"

proc settingsAt(dir, text: string): string =
  result = dir / "repro-workspace.toml"
  writeFile(result, text)

suite "workspace settings values, layers and role reports":

  test "an empty records url in the settings file is refused naming the key":
    # Pins: a must-be-non-empty settings string refuses "".
    let dir = createTempDir("repro-settings-empty-", "")
    defer: removeDir(dir)
    let path = settingsAt(dir, header & "[records]\nurl = \"\"\n")
    var raised = false
    try:
      discard readWorkspaceSettings(path)
    except WorkspaceManifestParseError as e:
      raised = true
      check e.path == path
      check e.keyPath == "records.url"
      check "must not be empty" in e.innerMessage
    check raised
    # Control: a non-empty url reads.
    let okPath = settingsAt(dir, header &
      "[records]\nurl = \"https://git.example.invalid/records\"\n")
    check readWorkspaceSettings(okPath).records.url ==
      some("https://git.example.invalid/records")

  test "a verify table without require_signature does not require signatures":
    # Pins: the absent key defaults to false.
    let dir = createTempDir("repro-settings-verify-", "")
    defer: removeDir(dir)
    let path = settingsAt(dir, header &
      "[verify]\nallowed_signers = \"trust/signers\"\n")
    let s = readWorkspaceSettings(path)
    check s.verify.allowed_signers == some("trust/signers")
    check not s.verify.require_signature

  test "a named shared layer without a url takes the local file's url":
    # Pins: the local entry of that name supplies the url; nothing is skipped.
    let dir = createTempDir("repro-settings-layer-url-", "")
    defer: removeDir(dir)
    let path = settingsAt(dir, header &
      "[[manifest]]\nname = \"partner\"\nvisibility = \"team\"\n")
    let s0 = readWorkspaceSettings(path)
    let without = composeSettingsLayers(s0)
    check without.layers.len == 0
    check without.skipped.len == 1
    check without.skipped[0].name == "partner"

    writeFile(dir / "repro-workspace.local.toml",
      "schema = \"reprobuild.workspace.settings-local.v1\"\n\n" &
      "[[manifest]]\nname = \"partner\"\n" &
      "url = \"https://git.example.invalid/partner\"\n")
    let s = readWorkspaceSettings(path)
    let composed = composeSettingsLayers(s)
    check composed.skipped.len == 0
    check composed.layers.len == 1
    check composed.layers[0].url == some("https://git.example.invalid/partner")
    check composed.layers[0].name == some("partner")
    check composed.layers[0].visibility == "team"

  test "a role declared directly reports an empty fallback path":
    # Pins: the report's empty form means "did not fall back".
    let direct = resolveRoleFromMainline(RoleSettings(), "main", "mainline")
    check direct.isSome
    check direct.get().fallbackPath == @["mainline"]
    check reportedFallbackPath(direct.get()).len == 0
    # Control: a role that fell back reports its chain.
    let fell = resolveRoleFromMainline(RoleSettings(), "main", "unstable")
    check fell.isSome
    check fell.get().branch == "main"
    check reportedFallbackPath(fell.get()) == @["unstable", "mainline"]

  test "health records a retired settings file as a workspace-settings failure":
    # Pins: the set-aside diagnostic carries the settings kind, not the state
    # kind, so health reports it in the workspace-settings row.
    let dir = createTempDir("repro-retired-settings-", "")
    defer: removeDir(dir)
    let retired = dir / retiredSettingsFileName
    writeFile(retired, "schema = \"" & retiredSettingsSchema & "\"\n")

    var failures: seq[SetAsideWorkspaceFile]
    var answered = false
    toleratingMalformedWorkspaceFiles(failures):
      answered = refuseRetiredSettingsFile(dir)
    check answered
    check failures.len == 1
    check failures[0].kind == mwkSettings
    check $failures[0].kind == "workspace-settings"
    check failures[0].path == retired
    check failures[0].retired

    # Outside the tolerating scope the same file is refused.
    expect WorkspaceManifestParseError:
      discard refuseRetiredSettingsFile(dir)
