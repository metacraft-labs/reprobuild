## The Nimble index generator names a registry, a mirror and a submodule
## without the credentials their URLs carry.
##
## A registry remote, a required mirror and a submodule can carry a token in
## their query. The refusal of such a registry, a generation that does not find
## its source objects on a mirror, a transfer stopped at a limit and a submodule
## cycle all quote that URL, and the generator prints it to a CI log. Each case
## raises one of these messages with a credential-bearing URL and checks that
## it still names the host and never the secret.
##
## No mocks: the production generator, over real HTTPS and `git http-backend`,
## with the resolver and dialer of `generator_fixtures`.
##
## Not covered here: "registry ... could not be fetched" and "registry ... has
## no packages.json" (`generator.nim`). The network policy audit refuses a
## registry URL with a login or a query before either is built (the first case
## below), so neither can hold a credential and a mutant that drops their
## redaction is equivalent. The redaction stays in case the audit's rule is
## relaxed.
##
## Falsifiable: quote the URL itself in any one message and its case shows the
## secret.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[net, options, os, strutils, tables, tempfiles, unittest]

import repro_nimble_generator
import repro_nimble_generator/[edge_objects, egress, origin_git, submodules]

import ./generator_fixtures

const
  Planted = "PLANTED-SECRET"
  Token = "?token=" & Planted

template shows(said, why: string) =
  let text = said
  checkpoint(text)
  check why in text
  check "?token=***" in text
  check Planted notin text

suite "nimble generator messages redact url credentials":

  test "a registry remote with a query is refused without the credential":
    let f = newFixture("generator-redact-registry")
    var said = ""
    try:
      discard generate(f.genConfig(parseSourceSet(sourceSetText(
        f.url("nim-lang/packages.git") & Token, repeat('a', 40)), "s.toml"),
        1_790_000_000, createTempDir("generator-redact-", "") / "state"))
    except GeneratorError as e: said = e.msg
    said.shows("nim-lang/packages.git")

  test "a required mirror without the sources is named without the credential":
    let f = newFixture("generator-redact-mirror")
    let work = createTempDir("generator-redact-", "")
    let w = f.newRepo("owner/solo.git")
    discard w.commit(@[nimbleFile("solo"), file("src/solo.nim", "\n")])
    w.tag("v1.0.0")
    w.publish()
    let reg = f.newRepo("nim-lang/packages.git")
    let regCommit = reg.commit(@[packagesJson(@[("solo",
      f.url("owner/solo.git"))])])
    reg.publish()
    var cfg = f.genConfig(parseSourceSet(sourceSetText(
      f.url("nim-lang/packages.git"), regCommit,
      mirror = f.url("mirror") & Token), "s.toml"), 1_790_000_000,
      work / "state", outputDir = work / "out")
    # The mirror is a location the configuration names: reached directly.
    cfg.mirrorAccess = some(EgressPolicy(limits: DefaultLimits,
      caFile: f.cert, resolver: proc(host: string): seq[IpAddress] {.gcsafe.} =
        @[parseIpAddress("127.0.0.1")]))
    var said = ""
    try: discard generate(cfg)
    except GeneratorError as e: said = e.msg
    said.shows("are not on every required mirror")
    check not dirExists(work / "out")

  test "a transfer stopped at a limit names the origin without the credential":
    let work = createTempDir("generator-redact-", "")
    var limits = DefaultLimits
    limits.maxBytes = 1
    var said = ""
    try:
      discard runBounded(OriginGit(gitBin: findExe("git")), @["version"],
        work, work / "home", limits, url = "https://host.invalid/r" & Token)
    except EgressError as e: said = e.msg
    said.shows("the transfer passed 1 bytes")

  test "a submodule URL with a query is refused and named without the credential":
    let loopUrl = "https://forge.test/nim/loop.git" & Token
    let commit = repeat('a', 40)
    proc linked(path: string): FetchedTree =
      FetchedTree(entries: @[TreeEntry(kind: teGitlink, mode: "160000",
        oid: commit, path: path)], hasGitmodules: true,
        gitmodules: "[submodule \"l\"]\n\tpath = " & path & "\n\turl = " &
          loopUrl & "\n")
    let looped = linked("again")
    let c = composeSource(linked("vendor/loop"), "",
      "https://forge.test/nim/top.git", repeat('b', 40),
      proc(url, identity, commit: string): SubmoduleLookup =
        SubmoduleLookup(state: slReady, tree: looped))
    check c.failure.failure == sfEgress
    (c.failure.url & ": " & c.failure.detail).shows("has a query")

  test "a refused port is not quoted: it can be a password cut short":
    # `/` ends the authority, so the start of the password would read as the
    # port; an `@` after it says that it is a password.
    var said = ""
    try: discard parseOriginUrl("https://user:" & Planted & "/x@host.invalid/r")
    except EgressError as e:
      said = e.msg & e.refusal.detail & e.refusal.url
    checkpoint(said)
    check "carries credentials" in said
    check Planted notin said
    said = ""
    try: discard parseOriginUrl("https://host.invalid:12x/r")
    except EgressError as e: said = e.refusal.detail
    check said == "the port is not a number"
