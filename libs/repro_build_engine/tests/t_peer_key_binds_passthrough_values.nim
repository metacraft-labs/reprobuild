## The LAN peer cache, in its default mode, binds the VALUES a process
## action's launch takes from the host -- its passthrough variables and,
## under an allowlisted or isolated launch on Windows, the host's system set
## -- in the key peers agree on (`passthroughValuesPeerKey`).
##
## Edge-Derived-Identities.md §3.4 item 5, its coordinator rider of
## 2026-10-27 (decision 13, C5: "a PUBLISHED record binds the value of every
## passthrough variable, and of every OS-essential variable the hermetic
## launch passes") and the owner's decision 20 as ruled on 2026-11-29 (A').
## Found by the independent review of M17 deliverable 7: the portable key
## bound the values, but with `REPRO_PORTABLE_CACHE` unset the peer cache
## keys peers on the LOCAL weak fingerprint, which binds passthrough names
## only, so host B with `FEATURE=b` was served host A's `FEATURE=a` result.
##
## The key must: differ between two values of a passthrough variable; equal
## the local weak fingerprint for an action that takes nothing from the host
## (no existing peer key moves for it); and, since decision 24 (2026-12-02),
## not move with the host's values of the OS-essential variables a closed
## launch pins (on POSIX it takes none of them from the host).
##
## MOCK POLICY: none. Real `BuildAction`s from the production constructor and
## the production key function; the host environment is the process's own.

import std/[os, unittest]

import repro_build_engine
import repro_core

proc edge(passthrough: seq[string]; isolated = false): BuildAction =
  result = action("peer.passthrough", ["/bin/true"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    envPassthrough = passthrough, isolateHostEnvironment = isolated)

suite "t_peer_key_binds_passthrough_values":
  test "two values of a passthrough variable are two peer keys":
    putEnv("REPRO_T_PEER_FEATURE", "a")
    let a = passthroughValuesPeerKey(edge(@["REPRO_T_PEER_FEATURE"]), false)
    putEnv("REPRO_T_PEER_FEATURE", "b")
    let b = passthroughValuesPeerKey(edge(@["REPRO_T_PEER_FEATURE"]), false)
    check a != b
    putEnv("REPRO_T_PEER_FEATURE", "a")
    check passthroughValuesPeerKey(edge(@["REPRO_T_PEER_FEATURE"]), false) == a

  test "a passthrough is bound as the launch resolves it, an env name without a value included":
    # The launch resolves a passthrough from the host unless the edge
    # declares a VALUE for exactly that name (`launchChildEnv`); an `env`
    # entry with no `=` declares none, so the host's value still reaches the
    # action and must be bound (found by the independent review: the key
    # used to treat such an entry as declared).
    var e = edge(@["REPRO_T_PEER_FEATURE"])
    e.env = @["REPRO_T_PEER_FEATURE"]
    putEnv("REPRO_T_PEER_FEATURE", "a")
    let a = passthroughValuesPeerKey(e, false)
    putEnv("REPRO_T_PEER_FEATURE", "b")
    check passthroughValuesPeerKey(e, false) != a
    # A declared VALUE is the action's own, keyed by the local key already;
    # the host's value does not reach it and is not bound.
    var declared = edge(@["REPRO_T_PEER_FEATURE"])
    declared.env = @["REPRO_T_PEER_FEATURE=fixed"]
    putEnv("REPRO_T_PEER_FEATURE", "a")
    let d = passthroughValuesPeerKey(declared, false)
    putEnv("REPRO_T_PEER_FEATURE", "b")
    check passthroughValuesPeerKey(declared, false) == d

  test "an action that takes nothing from the host keeps its local key":
    let plain = edge(@[])
    check passthroughValuesPeerKey(plain, false) == plain.weakFingerprint

  test "a host value a closed launch pins is in no peer key":
    # Decision 24 (2026-12-02) supersedes the 2026-11-29 rider (A') that
    # bound an unset OS-essential variable as `unset`: a closed launch pins
    # `TZ`, `HOME`, `USER` and the rest (`PinnedEssentialEnv`), so the
    # host's values, set or unset, are not taken and the peer key does not
    # move with them. On POSIX an isolated action that declares nothing
    # takes nothing from the host, so its peer key is its local key.
    # Falsifier: binding any of those host values makes a key move.
    when defined(posix):
      var saved: seq[(string, bool, string)] = @[]
      for name in ["TZ", "HOME", "USER", "LOGNAME", "LANG", "TMPDIR"]:
        saved.add((name, existsEnv(name), getEnv(name)))
      defer:
        for (name, had, value) in saved:
          if had: putEnv(name, value) else: delEnv(name)
      let isolated = edge(@[], isolated = true)
      delEnv("TZ")
      let unset = passthroughValuesPeerKey(isolated, false)
      putEnv("TZ", "UTC")
      putEnv("HOME", "/home/someone-else")
      putEnv("USER", "someone-else")
      putEnv("LOGNAME", "someone-else")
      putEnv("LANG", "de_DE.UTF-8")
      putEnv("TMPDIR", "/var/tmp/elsewhere")
      let set = passthroughValuesPeerKey(isolated, false)
      check unset == set
      check set == isolated.weakFingerprint
