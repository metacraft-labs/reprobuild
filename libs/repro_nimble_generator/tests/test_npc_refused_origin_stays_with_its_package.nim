## `test_npc_refused_origin_stays_with_its_package`
## (Nimble-Package-Catalog NPC-REQ6, the origin egress policy).
##
## An origin URL that carries a login is refused for its own package, and
## the login is printed and stored nowhere.
##
## 1. A generation whose source set has origins with a login, spelled three
##    ways, and one the engine cannot track, completes. Each of those
##    packages is observed as refused, and the packages beside them are
##    indexed.
## 2. The login is in no file of the generator's state and output, no
##    captured record and no refusal; nor is it after an indexed package's
##    origin moves to such a URL.
## 3. A package whose submodule URL carries a login is excluded, and the
##    login is only where the package's own source is kept as fetched.
## 4. A URL requirement with a login is not followed, whatever the policy
##    on unlisted sources, and the diagnostic does not show it.
## 5. The texts of the policy's errors and a stored refusal name the address
##    without the login, however it is spelled.
##
## A failure prints how often the login was found and in which files, not
## the login. Positive control: the same search finds it in a file that
## holds it.
##
## Falsifying mutation: declaring the origin as named (`destinationOf`
## returning ``url``) ends the whole generation and fails 1.
##
## No mock: real repositories behind the fixture's TLS listener, the
## production generator and its policy.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, strutils, tempfiles, unittest]

import repro_domain_types/nimble_index
import repro_nimble_generator
import repro_nimble_generator/capture
import repro_nimble_generator/egress
import repro_nimble_generator/fetch_work
import repro_nimble_index

import ./submodule_fixtures

const
  Planted = "pl4nted" & "S3cretValue"
  Reader = "pl4nted" & "Us3rName"
  Now = 1_790_000_000'u64

proc timesIn(text: string): int =
  ## How often ``text`` holds the user name or the password, in any case:
  ## a scheme, a host and an unlisted source's name are lower-cased.
  let lower = text.toLowerAscii()
  lower.count(Planted.toLowerAscii()) + lower.count(Reader.toLowerAscii())

proc holding(root: string): seq[string] =
  ## The files under ``root`` that hold the planted login, by name.
  for path in walkDirRec(root):
    let n = timesIn(readFile(path))
    if n > 0: result.add relativePath(path, root) & ": " & $n

proc sources(origins: seq[(string, string)]; mirror: string;
             unlisted = "refuse"): SourceSet =
  var text = "schema = \"reprobuild.nimble-source-set.v1\"\n\n[[mirror]]\nurl = " &
    mirror.escape() & "\n\n[policy]\nunlisted = " & unlisted.escape() & "\n"
  for (name, url) in origins:
    text.add "\n[[extra]]\nname = " & name.escape() & "\norigin = " &
      url.escape() & "\n"
  parseSourceSet(text, "s.toml")

suite "a refused origin stays with its package":
  test "the generation completes, and the login is nowhere":
    let f = newFixture("refused-origin")
    let work = createTempDir("npc-refused-origin-", "")
    for name in ["good", "moved"]:
      let r = f.newRepo("nim/" & name & ".git")
      discard r.commit(@[nimbleFile(name), file("src/" & name & ".nim",
        "discard\n")])
      r.tag("v1.0.0")
      r.publish()
    let host = f.url("nim/good.git")["https://".len .. ^1]
    let refused = @[
      ("login", "https://" & Reader & ":" & Planted & "@" & host),
      ("slash", "https://" & Reader & ":pa/" & Planted & "@" & host),
      ("scplike", Reader & ":" & Planted & "@forge.test:nim/good.git"),
      ("untrackable", "https://" & host.replace("good.git", "a%zz.git"))]
    let good = ("good", f.url("nim/good.git"))

    var cfg = f.genConfig(sources(refused & @[good,
      ("moved", f.url("nim/moved.git"))], work / "mirror"), Now, work / "state",
      outputDir = work / "gen1")
    let first = generate(cfg)
    check first.built.hasPackage("good")
    check first.built.hasPackage("moved")
    for (name, _) in refused:
      checkpoint name
      check not first.built.hasPackage(name)
      check first.built.observationOf(name).state == osRefused

    # The policy's grammar accepts that path and the engine's does not, so
    # nothing may be asked of it.
    for line in f.requests: check "%zz" notin line

    # An indexed package's origin moves to a URL with a login.
    var cfg2 = f.genConfig(sources(refused & @[good,
      ("moved", "https://" & Reader & ":" & Planted & "@" &
        f.url("nim/moved.git")["https://".len .. ^1])], work / "mirror"), Now + 86400,
      work / "state", previous = work / "gen1", outputDir = work / "gen2")
    let second = generate(cfg2)
    check second.built.hasPackage("good")
    check second.built.observationOf("moved").state == osRefused

    for g in [first, second]:
      for r in g.refusals:
        check timesIn(r.refusal.url & r.refusal.detail) == 0
      var lines = ""
      for r in capturesOfGeneration(g, Now): lines.add captureLine(r)
      check lines.len > 0
      check timesIn(lines) == 0
    let found = holding(work)
    checkpoint found.join("\n")
    check found.len == 0

    # A registry with a login fails the generation; the text is clean.
    # One with a query is not contacted either.
    let asked = f.requests.len
    check asked > 0
    for registry in [refused[0][1], good[1] & "?token=" & Planted]:
      var failure = ""
      try:
        discard generate(f.genConfig(parseSourceSet(sourceSetText(
          registry, repeat("0", 40)), "s.toml"), Now, work / "registry"))
      except CatchableError as e: failure = e.msg
      check failure.len > 0
      check timesIn(failure) == 0
      check f.requests.len == asked
    check holding(work).len == 0

    writeFile(work / "control.txt", refused[0][1])
    check holding(work) == @["control.txt: 2"]
    removeDir(work)

  test "a submodule's login stays in the package's own source":
    let f = newFixture("refused-submodule")
    let work = createTempDir("npc-refused-submodule-", "")
    let (_, commit) = f.served("nim/part.git", @[file("part.nim", "discard\n")])
    discard f.served("nim/whole.git", @[nimbleFile("whole"),
      file("src/whole.nim", "discard\n"),
      gitmodules(@[("part", "https://" & Reader & ":" & Planted & "@" &
        f.url("nim/part.git")["https://".len .. ^1])]),
      gitlinkTo("part", commit)], tags = @["v1.0.0"])
    discard f.served("nim/asked.git", @[nimbleFile("asked"),
      file("src/asked.nim", "discard\n"),
      gitmodules(@[("part", f.url("nim/part.git") & "?token=" & Planted)]),
      gitlinkTo("part", commit)], tags = @["v1.0.0"])
    let g = generate(f.genConfig(sources(@[("whole", f.url("nim/whole.git")),
      ("asked", f.url("nim/asked.git"))], work / "mirror"),
      Now, work / "state", outputDir = work / "gen1"))
    check g.built.recordOf("whole", "v1.0.0").isNone
    check g.built.recordOf("asked", "v1.0.0").isNone
    for e in g.executed: check timesIn(e.subject) == 0
    # The archive and the blobs of the fetched source, and their copies in
    # the engine's cache, are the package's own bytes.
    var elsewhere, own: seq[string]
    var kept = 0
    for path in walkDirRec(work):
      if path.endsWith(".tar") or path.endsWith(".blobs"):
        own.add readFile(path)
    for line in holding(work):
      let path = line.rsplit(": ", maxsplit = 1)[0]
      if readFile(work / path) in own: inc kept
      else: elsewhere.add line
    checkpoint elsewhere.join("\n")
    check elsewhere.len == 0
    check holding(work / "gen1").len == 0
    check kept > 0
    for r in g.refusals:
      check timesIn(r.refusal.url & r.refusal.detail) == 0
    removeDir(work)

  test "a URL requirement with a login is not followed":
    let f = newFixture("refused-requirement")
    let work = createTempDir("npc-refused-requirement-", "")
    let host = f.url("nim/part.git")["https://".len .. ^1]
    discard f.served("nim/needs.git", @[nimbleFile("needs", @[
      "https://" & Reader & ":" & Planted & "@" & host,
      "https://" & host & "?token=" & Planted]),
      file("src/needs.nim", "discard\n")], tags = @["v1.0.0"])
    for policy in ["refuse", "allow"]:
      checkpoint policy
      let g = generate(f.genConfig(sources(@[("needs",
        f.url("nim/needs.git"))], work / "mirror" / policy, policy), Now,
        work / policy))
      check g.built.hasPackage("needs")
      let told = g.diagnostics.join("\n")
      check "is not indexed" in told
      check timesIn(told) == 0
      for e in g.executed: check timesIn(e.subject) == 0
    removeDir(work)

  test "the texts name the address without the login":
    for url in ["https://" & Reader & ":" & Planted & "@forge.test/x.git",
        "https://" & Planted & "@forge.test/x.git",
        "https://" & Reader & ":pa/" & Planted & "@forge.test/x.git",
        "https://" & Reader & ":" & Planted & "?@forge.test/x.git",
        "https://" & Planted & "?@forge.test/x.git",
        "https://" & Reader & ":12/" & Planted & "@forge.test/x.git",
        "https://a@b:" & Planted & "?c@forge.test/x.git",
        "https://" & Reader & "@forge.test/x.git?token=" & Planted,
        "http://" & Reader & ":" & Planted & "@forge.test/x.git",
        "https://" & Reader & "_:12/" & Planted & "@forge.test/x.git",
        "https://forge.test/x.git#" & Planted,
        Reader & ":" & Planted & "@forge.test://x.git",
        Reader & ":pa/" & Planted & "@forge.test:x.git",
        "//" & Planted & "@forge.test/x.git",
        Reader & ":" & Planted & "@forge.test:x.git"]:
      var text = ""
      try: discard parseOriginUrl(url)
      except EgressError as e: text = e.msg & e.refusal.url & e.refusal.detail
      check text.len > 0
      check timesIn(text) == 0
      check timesIn(shownOrigin(url)) == 0
      let answer = createTempDir("npc-refused-answer-", "") / "answer"
      try: refuse(erCredentials, url, "x")
      except EgressError as e:
        writeRefused(fkSubmodule, url, repeat("0", 40), answer, e.refusal)
      check readFile(answer).len > 0
      check timesIn(readFile(answer)) == 0
      removeDir(parentDir(answer))
    check timesIn(shownOrigin("//" & Reader & ":" & Planted &
      "@forge.test/x.git")) == 0
    check shownOrigin("https://forge.test/a@b.git") ==
      "https://forge.test/a@b.git"
    for path in ["../a@b.git", "./a:b@c", "/a/b@c", "a/b@c"]:
      check shownOrigin(path) == path
    check shownOrigin("https://forge.test/x?subdir=y") ==
      "https://forge.test/x?subdir=y"
    check shownOrigin("https://a:b@forge.test/x.git") ==
      "https://***@forge.test/x.git"
    check shownOrigin("git@forge.test:x.git") == "***@forge.test:x.git"
