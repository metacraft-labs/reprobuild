## A staged copy of the engine compiles recipes against the checkout of the
## image it stands in for.
##
## The dev-mode user daemon runs a COPY of the engine, staged under
## `<daemon state>/dev-bin/<generation>/repro-daemon`, and declares the image
## it was staged from (`repro_core/source_root.declareRunningImageSource`).
## The recipe interface extract of a project outside the checkout finds
## reprobuild's `libs/` through `reprobuildExternalLibsRoot`, whose
## binary-location arm (`reprobuildSourceRootFromBinaryLocation`) used to ask
## `getAppFilename()` only. For the staged copy that names the state
## directory, so the daemon-hosted extract got no `--path:` for reprobuild's
## libs and failed with `cannot open file: repro_interface_artifacts`
## (`tests/integration/t_daemon_parent_prewarm_e2e.nim` hit it). The
## sibling arm (`../reprobuild/libs` beside the project) hid it whenever the
## project happened to sit next to a checkout named `reprobuild`.
##
## The same issue's second form: the graph helper image
## (`repro_core/cli_images.graphHelperImagePath`) was looked up beside the
## copy, where nothing but the copy is staged, and every daemon-hosted build
## failed on `<generation>/reprobuild-helper`. It is now looked up beside the
## declared image (`engineCompanionDir`), so the third check pins that too.
##
## The cases run in a CHILD process that is a copy of this test executable
## placed in a fixture `dev-bin/<generation>/`, exactly where the daemon's
## copy lives, started outside any reprobuild tree with every source-root
## variable removed. The child declares a fixture checkout's
## `build/bin/reprobuild` as its source image (or nothing, for the control)
## and reports what the resolvers answer.
##
## Mocks: none. Real directories, a real copied executable, a real child
## process; the fixture checkout carries only the marker files the resolvers
## check, because the question is which directory they name.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import repro_interface_artifacts
from repro_core/source_root import declareRunningImageSource,
  publicCliImagePath
from repro_core/cli_images import graphHelperImagePath
from repro_core/process_streams import drainStream

const ChildFlag = "--staged-copy-child"

if paramCount() in 2 .. 3 and paramStr(1) == ChildFlag:
  # paramStr(2): the project directory to resolve for; paramStr(3), when
  # present: the image this copy declares it stands in for.
  if paramCount() == 3:
    declareRunningImageSource(paramStr(3))
  echo "FROM_BINARY=", reprobuildSourceRootFromBinaryLocation()
  echo "SDK_ROOT=", recipeSdkRoot(paramStr(2))
  echo "HELPER=", graphHelperImagePath(publicCliImagePath())
  quit(0)

proc touch(path: string) =
  createDir(path.parentDir)
  writeFile(path, "")

proc makeCheckout(root: string) =
  ## The markers `reprobuildSourceRootFromBinaryLocation` and
  ## `reprobuildExternalLibsRoot` check, under a directory deliberately NOT
  ## named `reprobuild`, as in the worktree the issue was observed in.
  touch(root / "libs" / "repro_project_dsl" / "src" / "repro_project_dsl.nim")
  touch(root / "build" / "bin" / "reprobuild")

proc childEnv(): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  for name in ["REPROBUILD_LIBS_DIR", "REPROBUILD_REPO_ROOT",
      "REPROBUILD_SOURCE_ROOT", "REPRO_PUBLIC_CLI_PATH",
      "REPRO_BOOTSTRAP_SOURCE_ENV"]:
    if result.hasKey(name):
      result.del(name)

proc runChild(stagedCopy, project, declared: string):
    tuple[fromBinary, sdkRoot, helper: string] =
  var args = @[ChildFlag, project]
  if declared.len > 0:
    args.add(declared)
  let process = startProcess(stagedCopy, workingDir = project, args = args,
    env = childEnv(), options = {poStdErrToStdOut})
  defer: process.close()
  let output = process.outputStream.drainStream()
  let code = process.waitForExit()
  checkpoint("child output:\n" & output)
  doAssert code == 0, "staged-copy child failed"
  for line in output.splitLines():
    if line.startsWith("FROM_BINARY="):
      result.fromBinary = line["FROM_BINARY=".len .. ^1]
    elif line.startsWith("SDK_ROOT="):
      result.sdkRoot = line["SDK_ROOT=".len .. ^1]
    elif line.startsWith("HELPER="):
      result.helper = line["HELPER=".len .. ^1]

proc stageCopy(scratch: string): string =
  ## This executable copied where the dev-mode daemon stages its image.
  result = scratch / "state" / "dev-bin" / "dev-start-1-0123456789abcdef" /
    "repro-daemon"
  createDir(result.parentDir)
  copyFileWithPermissions(getAppFilename(), result)

suite "a staged engine copy resolves reprobuild's libs from its declared image":
  test "the declared image's checkout is the binary-location answer, the recipe SDK root and the helper's home":
    let scratch = createTempDir("repro-staged-copy-", "")
    defer: removeDir(scratch)
    let checkout = scratch / "reprobuild-rq-ready"
    makeCheckout(checkout)
    let project = scratch / "elsewhere" / "p"
    createDir(project)
    let copy = stageCopy(scratch)

    let resolved = runChild(copy, project,
      checkout / "build" / "bin" / "reprobuild")
    check resolved.fromBinary == checkout
    check resolved.sdkRoot == checkout
    check resolved.helper == checkout / "build" / "bin" / "reprobuild-helper"

  test "without a declaration the copy resolves no checkout":
    # The control: the same copy, the same project, nothing declared. Its own
    # location (`<state>/dev-bin/<generation>/`) is not a checkout, so a pass
    # above cannot come from the copy's path.
    let scratch = createTempDir("repro-staged-copy-control-", "")
    defer: removeDir(scratch)
    let checkout = scratch / "reprobuild-rq-ready"
    makeCheckout(checkout)
    let project = scratch / "elsewhere" / "p"
    createDir(project)
    let copy = stageCopy(scratch)

    let resolved = runChild(copy, project, "")
    check resolved.fromBinary == ""
    check resolved.sdkRoot == ""
    check resolved.helper == copy.parentDir / "reprobuild-helper"
