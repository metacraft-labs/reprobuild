## The dev-session control API listens on loopback only, judged by the
## address it bound, and `--http-allow-remote` is refused until the API has
## a TLS listener.
##
## The rules here are the pure halves: `refuseNonLoopbackBind` judges the
## command line before anything exists, and `refuseNonLoopbackBound` and
## `isLoopbackAddress` judge the address the socket reports after its bind.
## The program-level cases (the real `__repro-dev-session-http` helper and
## `repro up`, and a `localhost` mapped elsewhere in a namespace) are in
## `tests/e2e/dev-env/t_dev_session_control_api_refuses_unauthenticated_and_cross_origin_requests.nim`.
##
## MOCKS: NONE. Pure functions over strings, then one real bind: a socket
## bound to `127.0.0.1` reports an address the rule admits, so the rule is
## checked against what the OS actually reports, not only against strings
## written here.

import std/[net, strutils, unittest]

import repro_cli_support/dev_session_access

proc refusal(body: proc ()): string =
  try:
    body()
  except ValueError as e:
    return e.msg
  ""

suite "the control API listens only on a bound loopback address":
  test "the opt-in is refused, with or without a host":
    for host in ["127.0.0.1", "localhost", "0.0.0.0", "10.1.2.3", ""]:
      let why = refusal(proc () =
        refuseNonLoopbackBind(host & ":0", host, allowRemote = true))
      checkpoint(host & " -> " & why)
      check why.startsWith("refusing --http-allow-remote")
      check "TLS listener" in why

  test "a loopback host without the opt-in passes (control)":
    for host in ["127.0.0.1", "127.9.9.9", "::1", "[::1]", "localhost"]:
      check refusal(proc () =
        refuseNonLoopbackBind(host & ":0", host, allowRemote = false)) == ""

  test "a non-loopback host is refused and names why":
    for host in ["0.0.0.0", "::", "10.1.2.3", "example.com", ""]:
      let why = refusal(proc () =
        refuseNonLoopbackBind(host & ":0", host, allowRemote = false))
      checkpoint(host & " -> " & why)
      check why.startsWith("refusing --http ")
      check "is not a loopback address" in why
      check "TLS listener" in why

  test "only a loopback ADDRESS counts once bound, never a name":
    for address in ["127.0.0.1", "127.255.0.1", "::1", "[::1]",
                    "::ffff:127.0.0.1"]:
      check isLoopbackAddress(address)
    # Negative controls: a name, the wildcards, other addresses, a mapped
    # address outside 127/8, and an IPv6 address that only ends like one.
    for address in ["localhost", "", "0.0.0.0", "::", "10.77.0.1",
                    "::ffff:10.0.0.1", "::127.0.0.1", "fe80::1",
                    "128.0.0.1"]:
      check not isLoopbackAddress(address)

  test "the bound address decides, whatever the name was":
    let why = refusal(proc () =
      refuseNonLoopbackBound("localhost:0", "10.77.0.1"))
    check "it bound 10.77.0.1" in why
    check "not a loopback address" in why
    check refusal(proc () =
      refuseNonLoopbackBound("localhost:0", "127.0.0.1")) == ""

  test "what a real socket bound to 127.0.0.1 reports is admitted":
    let socket = newSocket(AF_INET)
    defer: socket.close()
    socket.bindAddr(Port(0), "127.0.0.1")
    let bound = socket.getLocalAddr()[0]
    checkpoint("bound: " & bound)
    check isLoopbackAddress(bound)
    check refusal(proc () = refuseNonLoopbackBound("127.0.0.1:0", bound)) == ""
