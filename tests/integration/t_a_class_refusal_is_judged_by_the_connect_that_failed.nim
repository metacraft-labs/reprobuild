## A class refusal is judged by the connect that failed, under real accounts.
##
## WHY. When `RUNQUOTA_CLASS` names a class, every failure to reach it stops
## the build (`t_a_refused_class_socket_stops_the_build`). One kind of
## refusal depends on WHICH PROCESS connects: the kernel refusing the
## connect for the process's credentials (`EACCES`, `EPERM`). For that kind,
## and only that kind, the engine's classification says `byCredentials`:
## the per-user repro-daemon then declines a request it cannot serve under
## its own credentials, and the hint names the group the process lacks and
## how to get it (a new login, or `sg <group>`). So it must be read from the
## connect that actually failed, at the path that actually failed. This
## file holds the engine to that on a host whose accounts are real:
##
## * the_class_socket_of_a_group_the_process_lacks: the host's own case. A
##   class socket `0660` of group `ci`, and a client in the rendezvous group
##   but not in `ci`: `connect(2)` fails with `EACCES` by the group bits.
##   The probe is a class refusal at the class socket, by credentials, and
##   its hint names `ci`. (This case also held before the fix, by
##   coincidence: the engine asked `access(2)` about the class socket, which
##   happens to agree here. It is the positive control for the next two.)
## * the_shared_socket_that_refused_is_the_one_judged: a class with no
##   socket (`gpu`), so the client goes to the shared socket, which is made
##   owner-only and refuses the client by the kernel. The failure is at the
##   SHARED socket, by credentials. Mutation, and the engine before the fix:
##   it looked at the absent class socket (`ENOENT`), reported that path,
##   and said the refusal was not by credentials, so the per-user daemon
##   would not decline it.
## * a_class_build_without_the_rendezvous_group_is_told_which_group: the
##   per-user auto-start (`startAutoRunQuotaIfNeeded`) with the class named,
##   in a process that lacks the rendezvous group although its user is
##   listed in it (a session started before the user was added). Its `stat`
##   of the shared endpoint fails with `EACCES`, and its error names the
##   group, the directory that admits it, and `sg`. Mutation, and the engine
##   before the fix: the class rule rebuilt the failure without
##   `byCredentials`, and the error gave only the generic class hint.
##
## HOW IT RUNS. The test re-executes itself as the root of a user and mount
## namespace with this user's subordinate ids mapped (`unshare(1)`,
## `newuidmap(1)`), where the accounts below are real, distinct kernel
## credentials and `/etc/passwd` and `/etc/group` are bind-mounted over with
## them (and the host's nscd hidden, as glibc would otherwise ask it). As
## that root it starts a real `runquotad` as `rqd` on the host policy,
## exactly as a host provisions it: rendezvous directory `0750 rqd:rqgrp`,
## shared socket `0660`, `[reservation.ci]` with `socket-group = "ci"` and
## `socket-mode = "0660"`. Each client is this binary again, in its client
## role, started as an account through `setpriv(1)` with no capabilities,
## calling the engine's own probe and auto-start in its process. A scratch
## directory is bound over `/tmp` inside the namespace
## (`REPRO_TEST_ACCOUNTS_TMP`), so nothing lands in the machine's `/tmp`.
##
## | account     | uid  | groups in the process     | listed in         |
## |-------------|------|---------------------------|-------------------|
## | `rqd`       | 1001 | rqd, rqgrp, ci            | rqgrp, ci         |
## | `outsider`  | 1003 | outsider, rqgrp           | rqgrp             |
## | `latecomer` | 1004 | latecomer                 | rqgrp             |
##
## NO MOCKS: the kernel's own checks on a real daemon's real sockets under
## real credentials, and the engine's real code in the client.
##
## LINUX ONLY, and only where unprivileged user namespaces with subordinate
## ids are available; elsewhere every case is SKIPPED, saying why. Whether
## the kernel allows one is asked of it once, by a minimal probe of its own
## (`namespaceRefused`: `unshare --user --map-root-user true`), not read
## from the tools and the subordinate ids alone: a host that has both and
## still refuses the namespace (`user.max_user_namespaces=0`, an AppArmor
## or seccomp policy) skips every case naming the refusal, instead of
## failing each scenario for a reason that has nothing to do with class
## refusals. The probe runs in the C locale, so the refusal is recognised
## whatever locale the suite runs under. Only the kernel's refusal skips: a
## probe that fails any other way fails the case, and so does a scenario
## whose own command fails after the probe succeeded. The probe is NOT the scenarios' command, so a
## defect of that command (a missing `sg`, which it needs when this
## process's real gid is not its account's primary group) fails the cases
## instead of skipping them.

import std/[os, osproc, posix, streams, strtabs, strutils, tempfiles, unittest]

import repro_cli_support
import repro_core/process_env
import repro_core/process_streams
import repro_runquota
import repro_test_support/reasoned_skip

const
  InsideEnvVar = "REPRO_TEST_CLASS_ACCOUNTS_INSIDE"
    ## Set in the re-executed test: the scenario it runs as namespace root.
  ClientEnvVar = "REPRO_TEST_CLASS_ACCOUNTS_CLIENT"
    ## Set in a client: `probe` or `autostart`.
  BinEnvVar = "REPRO_TEST_CLASS_ACCOUNTS_RUNQUOTAD"
    ## The `runquotad` the namespace root copies in and starts.
  TmpEnvVar = "REPRO_TEST_ACCOUNTS_TMP"
    ## A directory bound over `/tmp` inside the namespace; unset: the
    ## machine's `/tmp`.

type Account = object
  name: string
  uid, gid: int
  groups: seq[int]
    ## The process's groups, primary included: what the kernel checks.

const
  RendezvousGid = 1500
  ClassGid = 2000
  Rqd = Account(name: "rqd", uid: 1001, gid: 1001,
    groups: @[1001, RendezvousGid, ClassGid])
  Outsider = Account(name: "outsider", uid: 1003, gid: 1003,
    groups: @[1003, RendezvousGid])
  Latecomer = Account(name: "latecomer", uid: 1004, gid: 1004,
    groups: @[1004])
    ## Listed in `rqgrp` by the group database, but its process does not
    ## carry the group.

proc oneLine(text: string): string =
  text.replace('\n', ' ').replace('\r', ' ').strip()

# ---------------------------------------------------------------------------
# The client role: the engine's own code, as whichever account started it.
# ---------------------------------------------------------------------------

proc clientRole(role: string): int =
  case role
  of "probe":
    let probe = probeRunQuotaEndpoint()
    echo "kind=" & $probe.kind
    echo "endpoint=" & probe.endpoint
    echo "byCredentials=" & $runQuotaRefusedByCredentials(probe)
    echo "run=" & $runQuotaUnleasedFallback(probe, strict = false).run
    echo "hint=" & oneLine(runQuotaFailureHint(probe))
  of "autostart":
    try:
      var started = startAutoRunQuotaIfNeeded(bypassRunQuota = false)
      echo "autostart=" & (if started == nil: "nothing" else: "started")
    except CatchableError as error:
      echo "autostart-error=" & oneLine(error.msg)
  else:
    echo "unknown role " & role
    return 2
  0

# ---------------------------------------------------------------------------
# The namespace root: the accounts, the daemon, the clients.
# ---------------------------------------------------------------------------

proc mountCall(source, target, fstype: cstring; flags: culong;
               data: pointer): cint {.importc: "mount",
  header: "<sys/mount.h>".}
const msBind = culong(4096)

proc umountCall(target: cstring; flags: cint): cint {.importc: "umount2",
  header: "<sys/mount.h>".}
const mntDetach = cint(2)

var boundTargets: seq[string] = @[]
  ## The bind mounts this namespace root made over the account database and
  ## nscd, undone before the scratch root is removed (a bound source
  ## directory cannot be removed while the bind stands).

proc bindOver(source, target: string) =
  if mountCall(source.cstring, target.cstring, nil, msBind, nil) != 0:
    raise newException(OSError, "bind-mounting " & source & " over " &
      target & ": " & $strerror(errno))
  boundTargets.add(target)

proc unbindAll() =
  for i in countdown(boundTargets.high, 0):
    discard umountCall(boundTargets[i].cstring, mntDetach)
  boundTargets.setLen(0)

proc chownTo(path: string; uid, gid: int) =
  if posix.chown(path.cstring, Uid(uid), Gid(gid)) != 0:
    raise newException(OSError, "chown " & path & ": " & $strerror(errno))

proc openMode(path: string; mode: int) =
  if posix.chmod(path.cstring, Mode(mode)) != 0:
    raise newException(OSError, "chmod " & path & ": " & $strerror(errno))

proc prepareAccounts(root: string) =
  ## The account database of the table above, bound over the host's inside
  ## this mount namespace, with the host's nscd hidden (glibc asks it before
  ## the files, and it answers from the host's).
  let passwd = root / "passwd"
  let group = root / "group"
  var users = "root:x:0:0:root:/root:/bin/sh\n" &
    "nobody:x:65534:65534:nobody:/:/bin/sh\n"
  for account in [Rqd, Outsider, Latecomer]:
    users.add(account.name & ":x:" & $account.uid & ":" & $account.gid &
      ":" & account.name & ":/:/bin/sh\n")
  writeFile(passwd, users)
  writeFile(group, "root:x:0:\nnobody:x:65534:\n" &
    "rqd:x:1001:\noutsider:x:1003:\nlatecomer:x:1004:\n" &
    "rqgrp:x:" & $RendezvousGid & ":rqd,outsider,latecomer\n" &
    "ci:x:" & $ClassGid & ":rqd\n")
  for path in [passwd, group]:
    openMode(path, 0o644)
  bindOver(passwd, "/etc/passwd")
  bindOver(group, "/etc/group")
  let empty = root / "no-nscd"
  createDir(empty)
  for dir in ["/run/nscd", "/var/run/nscd"]:
    if dirExists(dir):
      bindOver(empty, expandFilename(dir))
  for (name, gid) in [("rqgrp", RendezvousGid), ("ci", ClassGid)]:
    let entry = getgrnam(name.cstring)
    if entry == nil or int(entry.gr_gid) != gid:
      raise newException(OSError, "group " & name & " does not resolve " &
        "after the account database was replaced")

proc startAs(account: Account; exe: string; args: openArray[string];
             env: StringTableRef; options = {poStdErrToStdOut}): Process =
  ## `exe` with `account`'s uid, gid and groups, and no capabilities.
  var groups: seq[string] = @[]
  for gid in account.groups: groups.add($gid)
  var full = @["--reuid=" & $account.uid, "--regid=" & $account.gid,
    "--groups=" & groups.join(","), "--inh-caps=-all", "--", exe]
  for arg in args: full.add(arg)
  startProcess(findExe("setpriv"), args = full, env = env, options = options)

type Host = object
  root, bin, run, socket, state: string
  daemon: Process
  log: string

proc hostEnv(host: Host): StringTableRef =
  ## The host policy every process of this host is given: the rendezvous
  ## group and the daemon's account, by name and number.
  result = newEnvTable()
  result["PATH"] = getEnv("PATH")
  result["RUNQUOTA_ENDPOINT_SCOPE"] = "host"
  result["RUNQUOTA_ENDPOINT_GROUP"] = "rqgrp"
  result["RUNQUOTA_ENDPOINT_OWNER_UID"] = $Rqd.uid
  result["RUNQUOTA_SOCKET"] = host.socket
  result["RUNQUOTA_CGROUP_ROOT"] = "off"
  result["RUNQUOTA_MEMORY_CAP"] = "none"

proc startHost(root: string): Host =
  ## The rendezvous provisioned as the install step would, and `runquotad`
  ## started as `rqd` with class `ci` declared.
  result.root = root
  result.bin = root / "bin"
  createDir(result.bin)
  openMode(result.bin, 0o755)
  for source in [getEnv(BinEnvVar), getAppFilename()]:
    let target = result.bin / source.extractFilename
    copyFile(source, target)
    openMode(target, 0o755)
  result.state = root / "state"
  createDir(result.state)
  chownTo(result.state, Rqd.uid, Rqd.gid)
  openMode(result.state, 0o700)
  result.run = root / "run"
  createDir(result.run)
  chownTo(result.run, Rqd.uid, RendezvousGid)
  openMode(result.run, 0o750)
  result.socket = result.run / "runquotad.sock"
  let hostFile = root / "host.toml"
  writeFile(hostFile, "schema = \"runquota.host-config.v1\"\n" &
    "[reservation.ci]\ncpu-milli = 1000\nlend = false\n" &
    "socket-group = \"ci\"\nsocket-mode = \"0660\"\n")
  openMode(hostFile, 0o644)
  result.log = root / "daemon.log"
  writeFile(result.log, "")
  chownTo(result.log, Rqd.uid, Rqd.gid)
  let env = result.hostEnv()
  env["HOME"] = result.state
  # Its output goes to a file `sh` opens as `rqd` before `exec`ing it: a
  # pipe nobody drains would block the daemon.
  result.daemon = startAs(Rqd, findExe("sh"), ["-c",
    "log=$1; shift; exec \"$@\" >>\"$log\" 2>&1", "sh", result.log,
    result.bin / "runquotad", "--socket", result.socket,
    "--host-config", hostFile,
    "--host-identity-file", result.state / "host-id",
    "--estimate-db", result.state / "est.sqlite", "--no-write-stats",
    "--ambient-sample-interval-millis", "0",
    "--memory-pressure-source", "unavailable",
    "--cpu-pressure-file", result.state / "cpu-pressure",
    "--cpu-milli", "2000", "--memory-bytes", $(8'u64 shl 30)], env,
    options = {})
  let classSocket = result.run / "class-ci.sock"
  for _ in 0 ..< 1200:
    if fileExists(classSocket) or symlinkExists(classSocket) or
        not result.daemon.running:
      break
    var info: Stat
    if lstat(classSocket.cstring, info) == 0:
      break
    sleep(25)
  var info: Stat
  if lstat(classSocket.cstring, info) != 0:
    raise newException(OSError, "runquotad did not create " & classSocket &
      ":\n" & readFile(result.log))

proc stop(host: var Host) =
  if host.daemon != nil:
    if host.daemon.running:
      host.daemon.terminate()
    discard host.daemon.waitForExit(30_000)
    host.daemon.close()
    host.daemon = nil

proc client(host: Host; account: Account; role, className: string): string =
  ## This binary in its client role, as `account`, with `RUNQUOTA_CLASS`.
  let env = host.hostEnv()
  env[ClientEnvVar] = role
  env["RUNQUOTA_CLASS"] = className
  let home = host.root / ("home-" & account.name)
  createDir(home)
  chownTo(home, account.uid, account.gid)
  openMode(home, 0o700)
  env["HOME"] = home
  env["TMPDIR"] = home
  env["XDG_RUNTIME_DIR"] = home
  env["RUNQUOTA_USER_ENDPOINT_DIR"] = home / "rq"
  env["REPROBUILD_AUTO_RUNQUOTA"] = "1"
  env["RUNQUOTAD_BIN"] = host.bin / "runquotad"
  let process = startAs(account, host.bin / getAppFilename().extractFilename,
    [], env)
  process.inputStream.close()
  result = drainStream(process.outputStream)
  discard process.waitForExit()
  process.close()

proc insideMain(scenario: string): int =
  let tmp = getEnv(TmpEnvVar)
  if tmp.len > 0:
    createDir(tmp)
    openMode(tmp, 0o1777)
    # Not `bindOver`: this bind stays for the namespace's whole life, so the
    # scratch root below is removed from the scratch directory.
    if mountCall(tmp.cstring, "/tmp", nil, msBind, nil) != 0:
      raise newException(OSError, "bind-mounting " & tmp & " over /tmp: " &
        $strerror(errno))
  let root = createTempDir("rqcr-", "", "/tmp")
  openMode(root, 0o755)
  var host: Host
  try:
    prepareAccounts(root)
    host = startHost(root)
    case scenario
    of "class_socket_group":
      echo host.client(Outsider, "probe", "ci")
    of "shared_socket_refuses":
      openMode(host.socket, 0o600)
      echo host.client(Outsider, "probe", "gpu")
      openMode(host.socket, 0o660)
    of "auto_start_hint":
      echo host.client(Latecomer, "autostart", "ci")
      echo host.client(Latecomer, "probe", "ci")
    else:
      echo "unknown scenario " & scenario
      return 2
    echo "socket=" & host.socket
    echo "classSocket=" & host.run / "class-ci.sock"
    echo "run=" & host.run
    0
  except CatchableError as error:
    echo "the scenario raised: " & error.msg
    echo (try: readFile(root / "daemon.log") except IOError: "")
    1
  finally:
    host.stop()
    unbindAll()
    removeDir(root)

if existsEnv(ClientEnvVar):
  quit(clientRole(getEnv(ClientEnvVar)))
if existsEnv(InsideEnvVar):
  quit(insideMain(getEnv(InsideEnvVar)))

# ---------------------------------------------------------------------------
# The test: enter the namespace, run one scenario, read what it printed.
# ---------------------------------------------------------------------------

proc subordinateStart(file, user: string; id: int): tuple[start, count: int] =
  result = (start: -1, count: 0)
  if not fileExists(file):
    return
  for line in readFile(file).splitLines():
    let fields = line.strip().split(':')
    if fields.len == 3 and (fields[0] == user or fields[0] == $id):
      try:
        return (start: parseInt(fields[1]), count: parseInt(fields[2]))
      except ValueError:
        discard

proc namespaceCommand(payload: openArray[string]): seq[string] =
  ## The command that runs `payload` as the root of a user and mount
  ## namespace with this user's subordinate ids mapped: what every scenario
  ## enters, and what the availability probe tries once with `true`.
  let entry = getpwuid(getuid())
  let user = $entry.pw_name
  let uids = subordinateStart("/etc/subuid", user, int(getuid()))
  let gids = subordinateStart("/etc/subgid", user, int(getgid()))
  let count = min(min(uids.count, gids.count), 65536) - 1
  result = @[findExe("unshare"), "--user", "--map-root-user",
    "--map-users=1:" & $uids.start & ":" & $count,
    "--map-groups=1:" & $gids.start & ":" & $count,
    "--setgroups=allow", "--mount", "--fork", "--"]
  result.add payload
  # `newuidmap(1)` refuses a caller whose real gid is not its account's
  # primary group (a shell under `sg`): start `unshare` under `sg <primary>`.
  # A missing `sg` is this test's own fault, never a reason to skip.
  if getgid() != entry.pw_gid:
    let primary = getgrgid(entry.pw_gid)
    let sg = findExe("sg")
    if sg.len == 0:
      raise newException(OSError, "this process's real gid is not its " &
        "account's primary group, and `sg` (to start `unshare` under the " &
        "primary group, as `newuidmap(1)` requires) is not on PATH")
    result = @[sg, $primary.gr_name, "-c",
      "exec " & quoteShellCommand(result)]

var namespaceProbe: tuple[done: bool, refused: string]
  ## The one-shot probe's answer (`namespaceRefused`).

const KernelRefusals = [
  ## What `unshare(1)` prints when the KERNEL refuses this user a user
  ## namespace, and nothing else, in the C locale the probe runs it in.
  ## util-linux reports a failing `unshare(2)` as `err(EXIT_FAILURE,
  ## _("unshare failed"))`, an id-map write as `_("write failed %s")` and
  ## the setgroups open as `_("cannot open %s")`, each followed by
  ## `strerror(errno)` (sys-utils/unshare.c,
  ## https://github.com/util-linux/util-linux/blob/master/sys-utils/unshare.c);
  ## it has no message of its own for any errno, so the errno's C-locale
  ## text is what tells them apart. `unshare(2)` refuses a user namespace
  ## with `EPERM` (unprivileged user namespaces switched off, a seccomp
  ## policy), `ENOSPC` (`user.max_user_namespaces` reached, or 0), `EINVAL`
  ## (a kernel built without `CONFIG_USER_NS`) or `EUSERS` (the nesting
  ## limit of 32 user namespaces reached)
  ## (https://man7.org/linux/man-pages/man2/unshare.2.html); and a
  ## namespace given without the capability to write its own id map
  ## (Ubuntu's `kernel.apparmor_restrict_unprivileged_userns=1`) fails the
  ## writes.
  "unshare failed: Operation not permitted",
  "unshare failed: No space left on device",
  "unshare failed: Invalid argument",
  "unshare failed: Too many users",
  "write failed /proc/self/uid_map: Operation not permitted",
  "write failed /proc/self/gid_map: Operation not permitted",
  "write failed /proc/self/setgroups: Operation not permitted",
  "cannot open /proc/self/setgroups: Permission denied"]

proc namespaceRefused(): string =
  ## "" when this host's kernel lets this user have a user namespace, else
  ## the kernel's refusal. ONE minimal attempt, made once per process,
  ## independent of the scenarios' own command (`namespaceCommand`):
  ## `unshare --user --map-root-user true`, the least any scenario needs.
  ## The tools and the subordinate ids being present does not mean the
  ## kernel allows it (`KernelRefusals` lists how it says no).
  ##
  ## ONLY THAT REFUSAL SKIPS. The probe answering anything else (it could
  ## not start, it failed for another reason) raises, and the case fails:
  ## a probe made of the scenarios' own command skipped every case whenever
  ## that command was broken (a missing `sg`, a wrong id map), which is a
  ## defect of this test, not of the host. And a probe that succeeds says
  ## nothing about the scenario: a scenario whose command then fails fails
  ## its case (`runScenario`'s exit status is checked).
  if namespaceProbe.done:
    return namespaceProbe.refused
  # Not resolved through its symlink: coreutils' `true` is a link to the
  # multi-call binary, which run by its own name is not `true`.
  let command = @[findExe("unshare"), "--user", "--map-root-user",
    findExe("true", followSymlinks = false)]
  # IN THE C LOCALE: `KernelRefusals` are util-linux's untranslated texts,
  # and under another locale (`LC_ALL=de_DE.UTF-8`: "unshare fehlgeschlagen:
  # Auf dem Gerät ist kein Speicherplatz mehr verfügbar") the kernel's
  # refusal matched none of them and failed every case instead of skipping
  # it. `LANGUAGE` is dropped too, though GNU gettext ignores it under C.
  let env = inheritedEnvTable()
  for key in ["LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG"]:
    env.del(key)
  env["LC_ALL"] = "C"
  let process = startProcess(command[0], args = command[1 .. ^1], env = env,
    options = {poStdErrToStdOut})
  let output = drainStream(process.outputStream).strip()
  let code = process.waitForExit()
  process.close()
  if code == 0:
    namespaceProbe = (done: true, refused: "")
    return ""
  for refusal in KernelRefusals:
    if refusal in output:
      namespaceProbe = (done: true, refused: "this host's kernel does " &
        "not let this user have a user namespace (" &
        quoteShellCommand(command) & " exited " & $code & ": " &
        output.replace('\n', ' ') & ")")
      return namespaceProbe.refused
  # Not remembered: every case asks again, and fails for the same reason.
  raise newException(OSError, "the user-namespace probe " &
    quoteShellCommand(command) & " failed, but not with a refusal by the " &
    "kernel (exit " & $code & "): " & output.replace('\n', ' '))

proc accountsUnavailable(): string =
  when not defined(linux):
    return "the accounts are arranged with Linux user namespaces"
  else:
    for tool in ["unshare", "setpriv", "newuidmap", "newgidmap", "true"]:
      if findExe(tool).len == 0:
        return tool & " is not installed"
    let entry = getpwuid(getuid())
    if entry == nil:
      return "this user has no passwd entry"
    let user = $entry.pw_name
    if subordinateStart("/etc/subuid", user, int(getuid())).count < 3000 or
        subordinateStart("/etc/subgid", user, int(getgid())).count < 3000:
      return "this user has no subordinate id range of at least 3000 ids"
    namespaceRefused()

type Scenario = object
  code: int
  output: string

proc field(s: Scenario; name: string; occurrence = 0): string =
  var seen = 0
  for line in s.output.splitLines():
    if line.startsWith(name & "="):
      if seen == occurrence:
        return line[name.len + 1 .. ^1]
      inc seen
  ""

proc requireRunQuotaDaemonBinary(): string =
  ## The `runquotad` to run as `rqd`: `RUNQUOTAD_BIN`, else the one on PATH.
  result = getEnv("RUNQUOTAD_BIN")
  if result.len == 0:
    result = findExe("runquotad")
  doAssert result.len > 0, "no runquotad: set RUNQUOTAD_BIN"

proc runScenario(name: string): Scenario =
  let runquotad = requireRunQuotaDaemonBinary()
  var env = inheritedEnvTable()
  env[InsideEnvVar] = name
  env[BinEnvVar] = runquotad
  let command = namespaceCommand([getAppFilename()])
  let process = startProcess(command[0], args = command[1 .. ^1], env = env,
    options = {poStdErrToStdOut})
  result.output = drainStream(process.outputStream)
  result.code = process.waitForExit()
  process.close()
  checkpoint "scenario " & name & " exit " & $result.code & ":\n" &
    result.output

suite "a class refusal is judged by the connect that failed":
  setup:
    let unavailable = accountsUnavailable()

  test "the_class_socket_of_a_group_the_process_lacks":
    if unavailable.len > 0:
      skip("the accounts cannot be arranged here: " & unavailable)
    else:
      let s = runScenario("class_socket_group")
      check s.code == 0
      check s.field("kind") == "refClassRefused"
      check s.field("endpoint") == s.field("classSocket")
      check s.field("byCredentials") == "true"
      check s.field("run") == "false"
      check "does not carry the group `ci`" in s.field("hint")

  test "the_shared_socket_that_refused_is_the_one_judged":
    if unavailable.len > 0:
      skip("the accounts cannot be arranged here: " & unavailable)
    else:
      let s = runScenario("shared_socket_refuses")
      check s.code == 0
      check s.field("kind") == "refClassRefused"
      check s.field("endpoint") == s.field("socket")
      check s.field("byCredentials") == "true"
      check s.field("run") == "false"

  test "a_class_build_without_the_rendezvous_group_is_told_which_group":
    if unavailable.len > 0:
      skip("the accounts cannot be arranged here: " & unavailable)
    else:
      let s = runScenario("auto_start_hint")
      check s.code == 0
      let error = s.field("autostart-error")
      check s.field("socket") in error
      check "does not carry the group `rqgrp`" in error
      check ("sg rqgrp") in error
      # The probe of the same process says the same of the class socket.
      check s.field("kind") == "refClassRefused"
      check s.field("byCredentials") == "true"
      check "does not carry the group `rqgrp`" in s.field("hint")
