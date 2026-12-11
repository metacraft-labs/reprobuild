## The Windows HCR coordinator admits the agent pipe it opened only when the
## pipe's owner is the coordinator's own user (reprobuild-pm
## `spec/HCR/HCR-Overview.md` §5.2 "Who may use the channel", "Windows, the
## coordinator's end"; regression test for reprobuild-pm issue
## `issues/2026-11-18-windows-hcr-coordinator-does-not-check-the-agent-pipe-owner.md`).
##
## The attack: a pipe name is not an identity. Another local account creates
## `\\.\pipe\repro-hcr-<pid>` before the agent does; the agent's
## `FILE_FLAG_FIRST_PIPE_INSTANCE` then keeps it off the name, and a
## coordinator that checks nothing connects to the impostor and sends it the
## patch frames. Here the impostor is a real second local account: this
## thread impersonates its logon while it creates the pipe, so the kernel
## records that account as the owner, and the pipe's DACL admits this user so
## that only the owner check stands between the coordinator and the impostor.
##
## Real named pipes, real tokens, a real second local account and the
## production `connectHcrAgentWindowsPipe`; nothing is mocked. The impostor
## and the coordinator share this process, which is sound because a pipe's
## owner is fixed when its first instance is created, under whatever token
## the creating thread then holds.
##
## Every refusal is shown against a positive control: a pipe served
## under the descriptor the agent itself now uses (`O:<sid>D:P(A;;GA;;;<sid>)`,
## `repro_hcr_agent_windows.c`, `repro_hcr_current_user_pipe_security`), is
## admitted. Case (b) shows why the agent sets the owner explicitly: a pipe
## owned by `BUILTIN\Administrators`, which is what an elevated agent's pipe
## was before the descriptor carried `O:`, is refused.
##
## Cases (b) and (c) need a job identity in Administrators (to assign
## `BUILTIN\Administrators` as owner, and to create the account). They fail,
## never skip, when the job cannot.
##
## Red-then-green: with the owner check removed from
## `connectHcrAgentWindowsPipe`, cases (b) and (c) fail at "the coordinator
## connected to a pipe it does not own".

when not defined(windows):
  {.error: "windows_hcr_coordinator_admits_only_this_users_agent_pipe is a Windows gate".}

import std/[os, strutils, sysrand, unittest, widestrs]
import std/winlean

import repro_hcr_agent
from repro_core/peer_identity import currentUserSid, tokenUserSid,
  kernelObjectOwnerSid

# --- Win32 used only by the test -------------------------------------

proc ImpersonateLoggedOnUser(token: Handle): WINBOOL {.
  stdcall, dynlib: "advapi32", importc.}
proc RevertToSelf(): WINBOOL {.stdcall, dynlib: "advapi32", importc.}
proc LogonUserW(user, domain, password: WideCString; logonType,
                provider: int32; token: ptr Handle): WINBOOL {.
  stdcall, dynlib: "advapi32", importc.}
proc ConvertStringSecurityDescriptorToSecurityDescriptorW(
  sddl: WideCString; revision: int32; sd: ptr pointer; size: ptr int32):
  WINBOOL {.stdcall, dynlib: "advapi32", importc.}
proc LocalFree(p: pointer): pointer {.stdcall, dynlib: "kernel32", importc.}

type UserInfo1 {.pure.} = object
  name, password: WideCString
  passwordAge, priv: int32
  homeDir, comment: WideCString
  flags: int32
  scriptPath: WideCString

proc NetUserAdd(server: WideCString; level: int32; buf: pointer;
                parmErr: ptr int32): int32 {.
  stdcall, dynlib: "netapi32", importc.}
proc NetUserDel(server, user: WideCString): int32 {.
  stdcall, dynlib: "netapi32", importc.}

const
  LOGON32_LOGON_NETWORK = 3'i32
  LOGON32_PROVIDER_DEFAULT = 0'i32
  USER_PRIV_USER = 1'i32
  UF_SCRIPT = 0x0001'i32
  UF_DONT_EXPIRE_PASSWD = 0x10000'i32
  SDDL_REVISION_1 = 1'i32
  PIPE_REJECT_REMOTE_CLIENTS = 0x00000008'i32
  ERROR_BROKEN_PIPE = 109'i32
  AdministratorsSid = "S-1-5-32-544"

# --- Helpers ---------------------------------------------------------

proc hex(n: int): string =
  for b in urandom(n): result.add toHex(b, 2)

var nextPid = 0x7FFF0000 + int(urandom(1)[0]) * 256
proc freshPid(): int =
  ## A pid no process here has: only the pipe name is derived from it.
  inc nextPid
  nextPid

proc servePipe(pid: int; sddl: string): Handle =
  ## Create the first instance of the agent pipe name for `pid` under the
  ## calling thread's current token, as the agent does
  ## (`repro_hcr_agent_windows.c`): byte mode, first instance, remote
  ## clients rejected, the security descriptor `sddl`.
  var sd: pointer
  doAssert ConvertStringSecurityDescriptorToSecurityDescriptorW(
    newWideCString(sddl), SDDL_REVISION_1, addr sd, nil) != 0,
    "SDDL " & sddl & ": " & osErrorMsg(osLastError())
  defer: discard LocalFree(sd)
  var sa = SECURITY_ATTRIBUTES(nLength: int32(sizeof(SECURITY_ATTRIBUTES)),
    lpSecurityDescriptor: sd, bInheritHandle: 0)
  result = createNamedPipe(newWideCString(hcrAgentWindowsPipeName(pid)),
    PIPE_ACCESS_DUPLEX or FILE_FLAG_FIRST_PIPE_INSTANCE,
    PIPE_REJECT_REMOTE_CLIENTS, 1, 4096, 4096, 0, addr sa)
  doAssert result != INVALID_HANDLE_VALUE,
    "CreateNamedPipeW(" & hcrAgentWindowsPipeName(pid) & "): " &
      osErrorMsg(osLastError())

proc receivedNothing(server: Handle): bool =
  ## After the coordinator has closed its end: the server end holds no
  ## bytes, so no frame (not even a hello-ack) was written to it.
  var buf: array[1, byte]
  var got: int32
  let ok = readFile(server, addr buf[0], 1, addr got, nil)
  let err = osLastError().int32
  checkpoint "server read: ok=" & $ok & " got=" & $got & " err=" & $err
  ok == 0 and got == 0 and err == ERROR_BROKEN_PIPE

proc refusedAs(pid: int; owner: string): bool =
  ## Whether `connectHcrAgentWindowsPipe(pid)` refuses with a message that
  ## names both the pipe's owner and this user.
  try:
    var c = connectHcrAgentWindowsPipe(pid, timeoutMs = 1_000)
    c.close()
    checkpoint "the coordinator connected to a pipe it does not own (owner " &
      owner & ")"
    false
  except HcrAgentPeerError as e:
    checkpoint e.msg
    owner in e.msg and currentUserSid() in e.msg

proc agentDescriptor(sid: string): string =
  ## The descriptor `repro_hcr_current_user_pipe_security` builds.
  "O:" & sid & "D:P(A;;GA;;;" & sid & ")"

let ownSid = currentUserSid()

proc admitted(): bool =
  ## Positive control on a fresh name: the agent's own descriptor is admitted.
  ## (No frame is written: `writeAgentMessage` flushes, which waits for this
  ## same thread to read the server end.)
  let pid = freshPid()
  let server = servePipe(pid, agentDescriptor(ownSid))
  defer: discard closeHandle(server)
  doAssert kernelObjectOwnerSid(server) == ownSid
  try:
    var c = connectHcrAgentWindowsPipe(pid, timeoutMs = 1_000)
    c.close()
    true
  except CatchableError as e:
    checkpoint "positive control refused: " & e.msg
    false

# --- Cases -----------------------------------------------------------

suite "Windows HCR coordinator — only this user's agent pipe is admitted":

  test "(a) a pipe this user owns, under the agent's descriptor, is admitted (positive control)":
    check admitted()

  test "(b) a pipe owned by BUILTIN\\Administrators is refused":
    # What an elevated agent's pipe was before its descriptor set `O:`.
    let pid = freshPid()
    let server = servePipe(pid,
      "O:BAD:P(A;;GA;;;" & ownSid & ")(A;;GA;;;BA)")
    defer: discard closeHandle(server)
    check kernelObjectOwnerSid(server) == AdministratorsSid
    check refusedAs(pid, AdministratorsSid)
    check receivedNothing(server)
    check admitted()

  # Last, so a job identity that cannot create accounts fails this case
  # without hiding the others' verdicts.
  test "(c) an impostor pipe created first by another local user is refused":
    let user = "rhc" & hex(4)
    let password = "Rh!" & hex(12) & "a9Z"
    var info = UserInfo1(name: newWideCString(user),
      password: newWideCString(password), priv: USER_PRIV_USER,
      flags: UF_SCRIPT or UF_DONT_EXPIRE_PASSWD)
    var parmErr: int32
    let added = NetUserAdd(nil, 1, addr info, addr parmErr)
    checkpoint "NetUserAdd(" & user & ") = " & $added & " (5 = access denied: " &
      "the job identity is not an Administrator; this case needs one)"
    check added == 0
    if added == 0:
      try:
        var token: Handle
        let logged = LogonUserW(newWideCString(user), newWideCString("."),
          newWideCString(password), LOGON32_LOGON_NETWORK,
          LOGON32_PROVIDER_DEFAULT, addr token)
        checkpoint "LogonUserW: " &
          (if logged == 0: osErrorMsg(osLastError()) else: "ok")
        check logged != 0
        if logged != 0:
          defer: discard closeHandle(token)
          let impostorSid = tokenUserSid(token)
          check impostorSid != ownSid
          let pid = freshPid()
          # The impostor's pipe admits this user, so the DACL does not refuse
          # the coordinator: only the owner check can.
          doAssert ImpersonateLoggedOnUser(token) != 0,
            "ImpersonateLoggedOnUser: " & osErrorMsg(osLastError())
          var server: Handle
          try:
            server = servePipe(pid, "D:P(A;;GA;;;" & impostorSid &
              ")(A;;GA;;;" & ownSid & ")")
          finally:
            doAssert RevertToSelf() != 0, "RevertToSelf failed"
          defer: discard closeHandle(server)
          check kernelObjectOwnerSid(server) == impostorSid
          check refusedAs(pid, impostorSid)
          check receivedNothing(server)
          check admitted()
      finally:
        check NetUserDel(nil, newWideCString(user)) == 0
