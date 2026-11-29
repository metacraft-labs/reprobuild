## The record run keeps cargo off the host's certificate store, OpenSSL
## configuration and git configuration.
##
## Every cargo start sets up libgit2, `--offline` or not. Measured with the
## official cargo 1.94.0 and 1.97.1 under `strace -f`: that opens git's
## configuration (`/etc/gitconfig`) looking for `http.proxy`, searches the
## fixed certificate locations and reads the bundle it finds
## (`/etc/pki/tls/certs/ca-bundle.crt` on the measuring host), and has
## OpenSSL read its `openssl.cnf`. Each is a host file outside every logical
## root, so the plan edge's record could serve no other checkout or host.
## The record run is offline, so it trusts no certificate and has no proxy:
## it gives cargo an empty bundle, certificate directory and OpenSSL
## configuration in its scratch directory and an empty `CARGO_HTTP_PROXY`
## (`plan_run.hostTlsReadsAvoided`; Caching-Architecture.md § S6 (2)).
##
## WHAT IS CHECKED. The plan edge runs twice through the engine with its
## monitor (cargo draws entropy, so the second run is the one that records
## it), and the accesses stored beside its record hold no access to git's
## configuration, no read beneath a certificate location and no read of an
## `openssl.cnf`, while the probes of those locations show that cargo's
## certificate search did run. What stays is those probes. And every read
## the plan edge makes is of the workspace, the store root, the Nix store
## (the dev shell's toolchain, and the record wrapper's C library) or this
## tree's binaries: no other host file.
##
## Falsifying mutation: the record run not setting those variables
## (dropping `hostTlsReadsAvoided` from its private environment) puts the
## host's bundle read and the git configuration probe back. The bundle read
## needs a host that has one in a location the search tries, as every Linux
## host with a trust store does.
##
## MOCK POLICY: NO MOCKS. The real emitter, CLI lowering, engine, monitor,
## record wrapper, cargo and rustc (the dev shell's), and real `.crate` files
## in a real store root.

import std/[options, os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_local_store
import repro_test_support

import repro_standard_provider/conventions/rust_plan_mode

import ./rqe_cg5_mode_a_support
import ./rqe_cg5_plan_edge_support
import ./rqe_cg5_plan_fixture

const CertificateLocations = ["/var/ssl", "/usr/share/ssl", "/usr/local/ssl",
  "/usr/local/openssl", "/usr/local/etc/openssl", "/usr/local/share",
  "/usr/lib/ssl", "/usr/ssl", "/etc/openssl", "/etc/pki", "/etc/ssl",
  "/etc/certs", "/opt/etc/ssl"]
  ## The directories openssl-probe's certificate search tries
  ## (https://github.com/alexcrichton/openssl-probe, `cert_dirs_iter`).

proc under(path, dir: string): bool =
  path == dir or path.startsWith(dir & "/")

proc planAccesses(work: string): seq[InputAccesses] =
  ## The access sidecars under ``work`` (`InputAccessFileExt`), decoded.
  for path in walkDirRec(work):
    if path.endsWith(InputAccessFileExt):
      let raw = readFile(path)
      let decoded = decodeInputAccesses(raw.toOpenArrayByte(0, raw.high),
        path.extractFilename[0 ..< ^InputAccessFileExt.len])
      if decoded.isSome: result.add decoded.get

suite "the record run reads no host TLS or git configuration":

  test "test_rqe_cg5_record_run_reads_no_host_tls_or_git_config":
    let work = createTempDir("rqe-cg5-host-tls-", "")
    defer: removeTestTree(work)
    let reg = setupRegistry(work, smReal, withRegmid = true)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    lockWorkspace(ws, work, reg)
    let env = prepareModeAEnv(work, "rqe-cg5-host-tls")
    putEnv("REPRO_STORE_ROOT", reg.store)
    putEnv(ModeARegistrySwitch, "on")
    defer: delEnv(ModeARegistrySwitch)
    let roots = @[LogicalRoot(label: "project", path: ws, kind: lrkTracked)]
    let shared = work / "shared-cache"
    check runPlanEdges(env, ws, shared, roots).planResult.status ==
      asSucceeded
    let second = runPlanEdges(env, ws, shared, roots).planResult
    require second.status in {asSucceeded, asCacheHit, asUpToDate}

    let scratch = ws / PlanScratchRel
    # The plan edge's accesses: the sidecar that names the workspace's lock
    # (the fetch edges read none of the workspace).
    var plan: seq[InputAccesses]
    for accesses in planAccesses(work):
      if (ws / "Cargo.lock") in accesses.reads:
        plan.add accesses
    require plan.len >= 1
    var searched = false
    for accesses in plan:
      for path in accesses.reads & accesses.probes:
        checkpoint path
        check not path.endsWith("/gitconfig")
        check not path.endsWith("/.gitconfig")
      for path in accesses.reads:
        # The run's own configuration is in its scratch directory.
        check not path.endsWith("/openssl.cnf") or path.under(scratch)
        for dir in CertificateLocations:
          # `/usr/local/share` is searched for certificates, but on a host
          # that has it other programs' data is read there too.
          if dir != "/usr/local/share":
            check not path.under(dir)
      for path in accesses.probes:
        for dir in CertificateLocations:
          if path.under(dir): searched = true
    # And nothing else of the host is read either: every read is of the
    # workspace, the store root, the Nix store (the dev shell's toolchain
    # and the record wrapper's C library, which wait on M86's prerequisite
    # 3 and on where reprobuild's own images live) or this tree's binaries.
    for accesses in plan:
      for path in accesses.reads:
        # A read that found nothing (cargo's `.cargo/config` above the
        # workspace) is an absent probe in the portable record.
        let known = path.under(ws) or path.under(reg.store) or
          path.under("/nix/store") or path.under(ReproBuildBin) or
          not (fileExists(path) or dirExists(path))
        if not known:
          checkpoint "read outside the expected places: " & path
        check known
    # Positive control: cargo did set up libgit2, whose certificate search
    # probed the locations; it found the bundle the run gave it and read
    # nothing there.
    check searched
