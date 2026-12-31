## The landing-queue refs check lets its git reach the remote over the
## transports the check needs only (``LandingRemoteProtocols``: file, https,
## ssh). Every other transport is refused, ``ext::`` above all: it runs a
## command that the URL names. Neither an inherited ``GIT_ALLOW_PROTOCOL`` nor
## a ``protocol.ext.allow`` from git's configuration can let it back in: not
## from the command-line scope (``GIT_CONFIG_COUNT``), and not from the
## pushing repository's own ``.git/config``, which the check's git does read
## (``GIT_ALLOW_PROTOCOL`` outranks it).
##
## The ``ext::`` URL asks git to create a marker file. The check must refuse
## and the marker must never exist. The vacuity guard is the same push to a
## ``file://`` remote whose branch contains the commit: the check accepts it,
## so a refusal here is the transport's, not a broken fixture's.
##
## Real git and local repositories; no stand-in. POSIX only: ``ext::`` runs
## ``sh``.
##
## Mutant: the reads go back to the inherited environment with
## ``-c protocol.allow=user``. ``ext::`` then runs, and the marker exists.
##
## The check's git also gets none of git's repository-local bindings from
## the caller: an inherited ``GIT_DIR`` naming no repository leaves the
## ``file://`` case accepted. Mutant: the environment is the
## inherited one again (``GIT_ALLOW_PROTOCOL`` still set); git then reads no
## repository, and the check cannot accept.
##
## And every update names full object ids (40 or 64 lower-case hex digits):
## a hold or lease update whose local id is ``HEAD`` or ``-x`` (a revision
## git would resolve, or an option), or whose remote id is not an id, is
## refused before any git call, with "the update of <ref> does not name full
## object ids". Control: the same updates with the real ids are judged as
## before (accepted). Mutant: the id check dropped; ``HEAD`` then resolves
## to the contained commit and is accepted, and ``-x`` reaches git as an
## option.

import std/[os, osproc, strutils, unittest]
import repro_cli_support/landing_refs
import repro_test_support/reasoned_skip
from repro_test_support import fileUrl, testCaseScratchSlug

let dir = absolutePath("build/test-tmp" /
  "t_landing_refs_allows_only_known_transports" / testCaseScratchSlug())
if dirExists(dir): removeDir(dir)   # a failed run leaves its repositories
createDir(dir)
let git = findExe("git")

# git's own choice of what "user" allows must not decide the outcome either
# way: the protocol variables of the caller are removed for every case.
for name in ["GIT_ALLOW_PROTOCOL", "GIT_PROTOCOL_FROM_USER",
             "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"]:
  delEnv(name)

proc must(cmd: string): string =
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, "command failed: " & cmd & "\n" & output
  output.strip()

proc g(args: string): string = must(quoteShell(git) & " " & args)

# A bare remote with one commit on main, and the repository that pushed it:
# it has the commit, and the remote's main contains it.
let remote = dir / "remote.git"
let local = dir / "local"
discard g("init -q --bare -b main " & quoteShell(remote))
discard g("init -q -b main " & quoteShell(local))
writeFile(local / "a.txt", "a\n")
discard g("-C " & quoteShell(local) & " add a.txt")
discard g("-C " & quoteShell(local) & " -c user.name=Tester" &
  " -c user.email=tester@example.invalid -c commit.gpgsign=false" &
  " commit -q -m seed")
discard g("-C " & quoteShell(local) & " push -q " &
  quoteShell(fileUrl(remote)) & " main")
let commit = g("-C " & quoteShell(local) & " rev-parse HEAD")

const ZeroOid = "0000000000000000000000000000000000000000"

# A lease commit on a side branch of the local repository, changing only
# lease.toml; the remote does not have it. HEAD stays at ``commit``.
discard g("-C " & quoteShell(local) & " checkout -q -b lease-side")
writeFile(local / "lease.toml", "holder = \"q\"\n")
discard g("-C " & quoteShell(local) & " add lease.toml")
discard g("-C " & quoteShell(local) & " -c user.name=Tester" &
  " -c user.email=tester@example.invalid -c commit.gpgsign=false" &
  " commit -q -m lease")
let leaseCommit = g("-C " & quoteShell(local) & " rev-parse HEAD")
discard g("-C " & quoteShell(local) & " checkout -q main")

proc holdPush(remoteUrl: string): LandingVerdict =
  ## A hold ref at the commit: the check lists the remote's branches.
  judgeLandingPush(git, local, remoteUrl,
    @[LandingUpdate(localRef: "HEAD", localOid: commit,
      remoteRef: "refs/landing/hold/agents/12-3", remoteOid: ZeroOid)])

proc extUrl(marker: string): string =
  ## ``ext::`` splits its command at "% " (git-remote-ext(1)).
  doAssert ' ' notin marker and '%' notin marker
  "ext::sh -c touch% " & marker

suite "§18.5 the landing check reaches the remote only over its transports":

  test "a file:// remote that contains the commit is accepted " &
      "(vacuity guard)":
    let v = holdPush(fileUrl(remote))
    checkpoint(v.reason)
    check v.kind == lvAccepted

  test "an ext:: remote is refused, and its command never runs":
    when defined(windows):
      skip("ext:: runs sh; the marker command is POSIX only")
    else:
      let marker = dir / "ext-ran"
      let v = holdPush(extUrl(marker))
      checkpoint(v.reason)
      check v.kind == lvRefused
      check not fileExists(marker)

  test "an inherited GIT_DIR does not reach the check's git":
    putEnv("GIT_DIR", dir / "not-a-repository")
    try:
      let v = holdPush(fileUrl(remote))
      checkpoint(v.reason)
      check v.kind == lvAccepted
    finally:
      delEnv("GIT_DIR")

  test "neither GIT_ALLOW_PROTOCOL nor protocol.ext.allow from the " &
      "caller lets ext:: in":
    when defined(windows):
      skip("ext:: runs sh; the marker command is POSIX only")
    else:
      let marker = dir / "ext-ran-inherited"
      putEnv("GIT_ALLOW_PROTOCOL", "ext:file")
      putEnv("GIT_CONFIG_COUNT", "1")
      putEnv("GIT_CONFIG_KEY_0", "protocol.ext.allow")
      putEnv("GIT_CONFIG_VALUE_0", "always")
      try:
        let v = holdPush(extUrl(marker))
        checkpoint(v.reason)
        check v.kind == lvRefused
        check not fileExists(marker)
      finally:
        for name in ["GIT_ALLOW_PROTOCOL", "GIT_CONFIG_COUNT",
                     "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"]:
          delEnv(name)

  test "protocol.ext.allow in the repository's own .git/config does not " &
      "let ext:: in":
    when defined(windows):
      skip("ext:: runs sh; the marker command is POSIX only")
    else:
      # The check's git reads this repository's configuration (it runs with
      # -C <repo>); only GIT_ALLOW_PROTOCOL, which outranks every
      # configuration layer, keeps ext:: out. The command-line scope is set
      # as well, so both layers are present at once.
      let marker = dir / "ext-ran-repo-config"
      discard g("-C " & quoteShell(local) &
        " config --local protocol.ext.allow always")
      discard g("-C " & quoteShell(local) &
        " config --local protocol.allow always")
      putEnv("GIT_CONFIG_COUNT", "1")
      putEnv("GIT_CONFIG_KEY_0", "protocol.ext.allow")
      putEnv("GIT_CONFIG_VALUE_0", "always")
      try:
        # Vacuity guard: the setting is really in the repository's own
        # configuration, where a git run in it reads it.
        check g("-C " & quoteShell(local) &
          " config --local --get protocol.ext.allow") == "always"
        let v = holdPush(extUrl(marker))
        checkpoint(v.reason)
        check v.kind == lvRefused
        check not fileExists(marker)
        # And the file:// case is still accepted with that configuration.
        let ok = holdPush(fileUrl(remote))
        checkpoint(ok.reason)
        check ok.kind == lvAccepted
      finally:
        for name in ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0",
                     "GIT_CONFIG_VALUE_0"]:
          delEnv(name)
        discard g("-C " & quoteShell(local) &
          " config --local --unset protocol.ext.allow")
        discard g("-C " & quoteShell(local) &
          " config --local --unset protocol.allow")

  test "an update that does not name full object ids is refused":
    const NotIds = "does not name full object ids"
    let hold = "refs/landing/hold/agents/12-8"
    let lease = "refs/landing/app/lease"
    # Control: the real ids are judged as before, and accepted.
    let holdOk = judgeLandingPush(git, local, fileUrl(remote),
      @[LandingUpdate(localRef: "HEAD", localOid: commit, remoteRef: hold,
        remoteOid: ZeroOid)])
    checkpoint("hold, real id: " & holdOk.reason)
    check holdOk.kind == lvAccepted
    let leaseOk = judgeLandingPush(git, local, fileUrl(remote),
      @[LandingUpdate(localRef: "lease-side", localOid: leaseCommit,
        remoteRef: lease, remoteOid: ZeroOid)])
    checkpoint("lease, real id: " & leaseOk.reason)
    check leaseOk.kind == lvAccepted
    for bad in ["HEAD", "-x"]:
      let h = judgeLandingPush(git, local, fileUrl(remote),
        @[LandingUpdate(localRef: "HEAD", localOid: bad, remoteRef: hold,
          remoteOid: ZeroOid)])
      checkpoint("hold, " & bad & ": " & h.reason)
      check h.kind == lvRefused
      check h.reason == "the update of " & hold & " " & NotIds
      let l = judgeLandingPush(git, local, fileUrl(remote),
        @[LandingUpdate(localRef: "lease-side", localOid: bad,
          remoteRef: lease, remoteOid: ZeroOid)])
      checkpoint("lease, " & bad & ": " & l.reason)
      check l.kind == lvRefused
      check l.reason == "the update of " & lease & " " & NotIds
    # The remote's side too: an old value that is not an id.
    let r = judgeLandingPush(git, local, fileUrl(remote),
      @[LandingUpdate(localRef: "lease-side", localOid: leaseCommit,
        remoteRef: lease, remoteOid: "-x")])
    checkpoint("lease, remote -x: " & r.reason)
    check r.kind == lvRefused
    check r.reason == "the update of " & lease & " " & NotIds
