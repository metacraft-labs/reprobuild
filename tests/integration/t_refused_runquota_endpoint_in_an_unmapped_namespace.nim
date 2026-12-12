## A RunQuota endpoint refused inside a user namespace that cannot name its
## owner or group is reported as exactly that, never with the new-login
## remedy that cannot work there.
##
## THE DEFECT. An Agent Harbor sandbox runs its session in a user
## namespace that maps only the session's own uid and primary gid
## (`/proc/self/uid_map`:
## `1013 1013 1`). Every other host account and group reads as the kernel's
## overflow id, 65534: the host endpoint directory `/run/runquota` (0750,
## `runquota:runquota`) reads `65534 65534 0750`, and the process's own
## unmapped supplementary groups read as 65534 too. `repro lock refresh` and
## the pre-push gate refused the solve with
##
##   cannot use the RunQuota daemon at /run/runquota/runquotad.sock: EACCES
##   (Permission denied); ... This process does not carry the group that may
##   connect to the socket (for example, its user was added to the group
##   after the session started); start a new login session.
##
## The group reading found "the group" (65534) among the process's groups,
## so it named none and fell back to the login hint. Inside the namespace a
## new login changes nothing and `sg` fails (`setgroups: Operation not
## permitted`), and the endpoint's owner cannot be verified as the daemon's.
##
## WHAT IS ASSERTED, through the real `build/bin/repro` run inside a real
## user namespace (`unshare --user --map-current-user`, the mapping the
## sandbox uses: this uid and this primary gid, nothing else):
##
## 1. A REAL group-only directory of this host, owned by another account,
##    whose group this user lacks (`/run/keys`, `/var/lib/docker`, ...,
##    found at run time, the arrangement of
##    `t_refused_runquota_endpoint_names_the_group_and_remedy`), as the
##    endpoint directory: inside the namespace its owner and group read as
##    the overflow ids (checked first, the premise), `connect` is refused
##    (`EACCES`), and the refusal says the namespace does not map the
##    endpoint's owner and group, offers neither a new login session nor
##    `sg`, and still names the explicit bypass.
## 2. A socket under /run in a directory another account owns, as the
##    endpoint, with the owner check naming this test's uid: the process
##    may connect, but the client's owner check refuses the directory,
##    whose owner reads as the overflow uid (the issue's state once the
##    process does carry the endpoint's group; on home-pc the host's real
##    `/run/runquota` refuses the same way). The refusal carries the same
##    unmapped-namespace hint instead of no remedy at all.
## 3. The classifier itself, on map texts and ids a test cannot otherwise
##    produce: an identity map of every id (the initial namespace) classifies
##    nothing; a sandbox map classifies the overflow owner and group and
##    nothing else; the hint names the path and the unmapped ids and offers
##    no new login and no `sg`.
##
## THE NAMESPACE IS REAL; NO MOCKS. Cases 1 and 2 need unprivileged user
## namespaces and `unshare(1)`; case 1 also a group-only directory of
## another account, case 2 a socket of another account under /run. Where
## the host lacks one, the case is skipped with that reason. Case 3 always
## runs.
##
## FALSIFYING MUTATION, measured 2026-12-12 on Linux (home-pc), the apps
## built by `just build` from reprobuild `agents` `e20ba19db` (unfixed):
## `repro lock refresh` under `unshare --user --map-current-user` with
## `RUNQUOTA_SOCKET=/run/keys/runquotad.sock` printed "EACCES (Permission
## denied) ... This process does not carry the group that may connect to the
## socket (for example, its user was added to the group after the session
## started); start a new login session." (case 1's assertions fail), and with
## the host's real `/run/runquota/runquotad.sock` it printed the trust-check
## refusal ("refusing a path owned by uid 65534") with no hint at all (case
## 2's). Case 3 does not compile there (the classifier does not exist).

when defined(linux):
  import std/[os, osproc, posix, strutils, tempfiles, unittest]

  import repro_runquota
  import repro_test_support
  import repro_test_support/reasoned_skip

  const
    CommandTimeoutMs = 300_000
    NewLoginHint = "start a new login session"
    UnmappedLead = "runs in a user namespace that does not map the"
    Bypass = "REPROBUILD_NO_RUNQUOTA=1"
    Overflow = 65534

  let repoRoot = getCurrentDir()

  proc publicReproBin(): string =
    repoRoot / "build" / "bin" / "repro"

  proc carriesGid(gid: Gid): bool =
    if getegid() == gid: return true
    let count = getgroups(0, nil)
    if count <= 0: return false
    var groups = newSeq[Gid](int(count))
    let got = getgroups(count, cast[ptr array[0..255, Gid]](addr groups[0]))
    for i in 0 ..< max(int(got), 0):
      if groups[i] == gid: return true

  proc groupOnlyDirectoryNotMine(): string =
    ## A directory of this host that only its group may search, owned by
    ## another account, whose group this process does not carry; "" when
    ## the host has none.
    for root in ["/run", "/var/lib", "/var", "/etc"]:
      if not dirExists(root): continue
      for kind, path in walkDir(root):
        if kind != pcDir: continue
        var info: Stat
        if lstat(path.cstring, info) != 0: continue
        let mode = int(info.st_mode) and 0o777
        if (mode and 0o010) == 0 or (mode and 0o001) != 0: continue
        if info.st_uid == geteuid() or carriesGid(info.st_gid): continue
        var inner: Stat
        if lstat(cstring(path / "runquotad.sock"), inner) == 0 or
            errno != EACCES:
          continue
        return path

  proc foreignSocketUnderRun(): string =
    ## A socket one level below a directory of /run that another account
    ## owns and that group and others cannot write (`/run/dbus`,
    ## `/run/systemd/journal`, ...); "" when there is none.
    for kind, directory in walkDir("/run"):
      if kind != pcDir: continue
      var info: Stat
      if lstat(directory.cstring, info) != 0: continue
      if info.st_uid == geteuid() or
          (int(info.st_mode) and 0o022) != 0:
        continue
      try:
        for entryKind, entry in walkDir(directory):
          var entryInfo: Stat
          if lstat(entry.cstring, entryInfo) == 0 and
              S_ISSOCK(entryInfo.st_mode) and entry.len < 100:
            return entry
      except OSError:
        discard

  proc inNamespace(argv: seq[string];
                   env: seq[(string, string)] = @[]): CmdResult =
    ## `argv` inside a new user namespace that maps only this uid and this
    ## primary gid.
    var overrides: seq[tuple[name, value: string]]
    for (k, v) in env: overrides.add((k, v))
    runShell(shellCommand(@["unshare", "--user", "--map-current-user",
      "--"] & argv, overrides), repoRoot, CommandTimeoutMs)

  proc userNamespacesWork(): bool =
    findExe("unshare").len > 0 and
      inNamespace(@["true"]).code == 0

  let tempRoot = createTempDir("rqns-", "", "/tmp")

  for key in ["RUNQUOTA_STRICT", "REPROBUILD_NO_RUNQUOTA",
              "RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_CLASS"]:
    delEnv(key)

  suite "a RunQuota endpoint an unmapped namespace cannot name":
    test "lock refresh inside a namespace that maps only this user":
      let directory = groupOnlyDirectoryNotMine()
      if not userNamespacesWork():
        skip("unprivileged user namespaces (`unshare --user " &
          "--map-current-user`) are not available on this host")
      elif directory.len == 0:
        skip("this host has no group-only directory owned by another " &
          "account with a group this user lacks, and a non-root test " &
          "cannot make one")
      else:
        # The premise, measured inside the namespace rather than assumed:
        # the directory's owner and group read as the overflow ids there.
        let seen = inNamespace(@["stat", "-c", "%u %g", directory])
        checkpoint seen.output
        require seen.code == 0
        require seen.output.strip == $Overflow & " " & $Overflow
        let project = tempRoot / "nsproj"
        createDir(project)
        writeFile(project / "repro.nim",
          "import repro_project_dsl\n\npackage unmappedProbe:\n  discard\n")
        let socket = directory / "runquotad.sock"
        let run = inNamespace(@[publicReproBin(), "lock", "refresh", project],
          @[("RUNQUOTA_SOCKET", socket),
            ("RUNQUOTA_ENDPOINT_OWNER_UID", $geteuid()),
            ("RUNQUOTA_ENDPOINT_GROUP", $getegid()),
            ("RUNQUOTAD_BIN", requireRunQuotaDaemonBin(repoRoot))])
        checkpoint run.output
        check run.code != 0
        check socket in run.output
        check UnmappedLead in run.output
        check ("owner (uid " & $Overflow & ")") in run.output
        check ("group (gid " & $Overflow & ") of " & directory) in run.output
        check NewLoginHint notin run.output.toLowerAscii
        check "under `sg " notin run.output
        check Bypass in run.output

    test "lock refresh, an endpoint the namespace shows as an unmapped owner's":
      # The trust-check branch: once the process does carry the endpoint's
      # group, `connect` would pass, and the refusal comes from the client's
      # owner check instead, because the directory's owner reads as the
      # overflow uid. Measured on home-pc with the host's real
      # `/run/runquota`; here a socket of another account under /run stands
      # in for it, so the case does not need a RunQuota install.
      let socket = foreignSocketUnderRun()
      if not userNamespacesWork():
        skip("unprivileged user namespaces (`unshare --user " &
          "--map-current-user`) are not available on this host")
      elif socket.len == 0:
        skip("this host has no socket under /run in a directory another " &
          "account owns")
      else:
        let seen = inNamespace(@["stat", "-c", "%u", socket.parentDir])
        checkpoint seen.output
        require seen.code == 0
        require seen.output.strip == $Overflow
        let project = tempRoot / "trustproj"
        createDir(project)
        writeFile(project / "repro.nim",
          "import repro_project_dsl\n\npackage unmappedTrust:\n  discard\n")
        let run = inNamespace(@[publicReproBin(), "lock", "refresh", project],
          @[("RUNQUOTA_SOCKET", socket),
            ("RUNQUOTA_ENDPOINT_OWNER_UID", $geteuid()),
            ("RUNQUOTA_ENDPOINT_GROUP", $getegid()),
            ("RUNQUOTAD_BIN", requireRunQuotaDaemonBin(repoRoot))])
        checkpoint run.output
        check run.code != 0
        check "trust check" in run.output
        check UnmappedLead in run.output
        check ("owner (uid " & $Overflow & ")") in run.output
        check NewLoginHint notin run.output.toLowerAscii
        check Bypass in run.output

    test "the classifier and its hint":
      const
        Initial = "         0          0 4294967295\n"
        Sandbox = "      1013       1013          1\n"
      # The initial namespace maps every id: the overflow id is an account.
      check not classifyUnmappedEndpointPath("/run/runquota", Overflow,
        Overflow, Initial, Initial, Overflow, Overflow).found
      # Ids the sandbox maps, or that are not the overflow id, are names.
      check not classifyUnmappedEndpointPath("/run/runquota", 1013, 100,
        Sandbox, "       100        100          1\n", Overflow,
        Overflow).found
      check not classifyUnmappedEndpointPath("/run/runquota", 977, 962,
        Sandbox, Sandbox, Overflow, Overflow).found
      # Unreadable /proc (empty maps) or overflow ids: nothing classified.
      check not classifyUnmappedEndpointPath("/run/runquota", Overflow,
        Overflow, "", "", Overflow, Overflow).found
      check not classifyUnmappedEndpointPath("/run/runquota", Overflow,
        Overflow, Sandbox, Sandbox, -1, -1).found
      # Only the group unmapped (an owner the namespace maps).
      let groupOnly = classifyUnmappedEndpointPath("/run/runquota", 1013,
        Overflow, Sandbox, Sandbox, Overflow, Overflow)
      check groupOnly.found
      check not groupOnly.ownerUnmapped
      check groupOnly.groupUnmapped
      # The issue's reading: `65534 65534 750 /run/runquota`.
      let both = classifyUnmappedEndpointPath("/run/runquota", Overflow,
        Overflow, Sandbox, Sandbox, Overflow, Overflow)
      check both.found
      check both.ownerUnmapped and both.groupUnmapped
      let hint = runQuotaUnmappedEndpointHint(both)
      checkpoint hint
      check UnmappedLead in hint
      check "owner (uid 65534) or group (gid 65534) of /run/runquota" in hint
      check NewLoginHint notin hint.toLowerAscii
      check "RUNQUOTA_ENDPOINT_OWNER_UID" in hint
      check "under `sg " notin hint
      check "cannot be verified as the daemon's account" in hint
      let groupHint = runQuotaUnmappedEndpointHint(groupOnly)
      check "map the group (gid 65534) of /run/runquota" in groupHint
      check "owner (uid" notin groupHint
      # An owner the namespace maps is checked as usual: no owner clause.
      check "cannot be verified" notin groupHint
