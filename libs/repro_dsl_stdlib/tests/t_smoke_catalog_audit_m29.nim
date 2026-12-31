## M29 Part B verification: provisioning catalog audit.
##
## Walks ``libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/*.nim`` and
## asserts:
##   1. Every M29-flagged "missing" entry now exists. This is the
##      provisioning-coverage gate — if a future cleanup accidentally
##      deletes one of these the harness fails before the runtime
##      ``ModuleNotFoundError`` / ``cargo: command not found`` surfaces
##      at a downstream M9 fixture.
##   2. Every catalog file declares SOME provisioning shape —
##      ``nixPackage`` or a ``tarball url`` arm — and (GM4b) none carries a
##      ``VersionedProvisioning`` record any more: archive realizations are
##      ``tarball`` realizations of the package, one representation. Entries that take the ``nixPackage
##      "nixpkgs#"`` route additionally carry a ``nixpkgsRev`` +
##      ``nixpkgsNarHash`` pin, which keeps the Nix CI gate's parser
##      (``scripts/verify-nix-catalog-attrs.sh``) able to extract every
##      such entry's selector + rev tuple; that gate skips the other
##      two shapes by design.
##   3. Every catalog file's nixpkgsRev + NarHash matches the canonical
##      pin used by the rest of the toolchain — so an entry isn't
##      pinned to a divergent revision by accident. (This is a design
##      decision: the catalog is treated as a single coherent snapshot;
##      future Ms can graduate to per-package pins by carving an
##      exception in this gate.)

import std/[json, os, osproc, strutils, unittest]

# The pin values come from the module the catalog itself imports. This test
# used to carry its own copy of both strings — a third copy alongside the 274
# in the entries — which could go stale against the catalog and still report
# green. There is now exactly one declaration, and this suite checks the
# entries against it rather than against a duplicate of it.
import repro_dsl_stdlib/nixpkgs_pin

from repro_test_support import nimSourceCodeOnly, nimSourceCommentsBlanked
import repro_test_support/reasoned_skip
# A package that moved to reprobuild-packages may leave a one-release stub
# module here whose only content is a compile error naming the new home. It
# is not a catalog entry, so the audit skips exactly those names.
from repro_project_dsl/reprobuild_packages_catalog import
  MovedPackageImportStubs

const
  PackagesRel = "libs" / "repro_dsl_stdlib" / "src" / "repro_dsl_stdlib" /
    "packages"

  # M29 deliverable (per
  # Standard-Provider-Implementation.milestones.org §M29): catalog entries
  # promoted from "missing" to "present" in this milestone.
  M29NewEntries = [
    "autoconf",
    "automake",
    "bun",
    "maturin",
    "npm",
    "pnpm",
    "pyproject_hooks",
  ]

proc repoRoot(): string =
  ## Locate the reprobuild repo root by walking up from this test
  ## file's location until we hit the directory that contains both
  ## ``libs/`` and ``apps/``. The test file lives at
  ## ``libs/repro_dsl_stdlib/tests/`` so ``../../..`` is the answer on
  ## the canonical layout, but resolve dynamically to stay robust against
  ## relocations.
  result = currentSourcePath.parentDir
  for _ in 0 ..< 8:
    if dirExists(result / "libs") and dirExists(result / "apps"):
      return result
    result = result.parentDir
  raiseAssert("could not locate reprobuild repo root from " & currentSourcePath)

proc packagesDir(): string =
  repoRoot() / PackagesRel

const AuditExemptions = [
  # ReproOS-Generations-And-Foreign-Packages C1/C2: the Tier-3
  # foreign-distro adapter modules live alongside the Tier-1 / Tier-2
  # catalog files but do NOT declare a per-package provisioning shape:
  # they are library code (DSL constructors + shared codec + apt-index
  # parser). The realize pipeline consumes the per-package metadata
  # from ``recipes/catalog/foreign/<distro>/<package>.json`` files the
  # C2 harvester emits, not from these .nim helpers. Exempt them
  # explicitly so the M29 audit doesn't falsely flag them as missing
  # provisioning.
  "foreign_common",
  "foreign_apt",
  "foreign_dnf",
  "foreign_pacman",
  "apt_index",
  # D2 / NDE0-A: more foreign-distro library code that lives alongside
  # the catalog but carries no per-package provisioning shape — the
  # ``dnf`` / ``pacman`` repo-index parsers (counterparts of the
  # already-exempt ``apt_index``) and the ``apt-jammy`` native adapter.
  # Their realize metadata comes from the C2 harvester's per-package
  # JSON, not from these .nim helpers, exactly like the entries above.
  "dnf_index",
  "pacman_index",
  "apt_jammy",
  # Bootstrap-And-Self-Build B4: ``python_unittest_runner`` is a
  # TestRunner-adapter wrapper; its provisioning is inherited from
  # ``python3.nim`` (the engine resolves the runner's execution path
  # via the python3 profile). The M29 audit predates B4 and was not
  # updated when the adapter landed without its own provisioning
  # shape. Exempt it here rather than retroactively contort the
  # adapter to declare a fake one.
  "python_unittest_runner",
  # M9.R.10a: stdlib aggregator modules. They re-export concrete package
  # stubs that carry provisioning, but do not represent standalone packages.
  "system_tools",
  "kf6_qt6_modules",
  # ReproOS-Add-On-Mode §2.3 / §8.3: ``apt_closure`` is the library for
  # ``package(apt, ...)`` closures in system units: the closure-lock codec,
  # the store realiser and the systemd unit binding. Like ``apt_index``
  # it declares no package of its own; the members it realises are pinned
  # by a closure lock that ``repro-harvest-apt --emit-lock`` generates, not
  # by a provisioning shape in this module.
  "apt_closure",
  # ``apt_deb_copy`` is the library beside ``apt_closure`` that keeps the
  # fleet's copies of a closure lock's ``.deb`` files obtainable from the
  # binary cache (publish, pin lines, verify). It declares no package of its
  # own either.
  "apt_deb_copy",
  # ``cargo`` is the wrapper over ``cargo_cli``, the module that declares
  # the package: it re-exports the package and adds the per-call target
  # directory handling of ``build`` / ``install`` / ``test``, and carries no
  # provisioning of its own. ``cargo_cli`` is audited as the entry.
  "cargo",
]

const CanonicalPinExemptions = [
  # M9.R.16.1/16.2: ``accountsservice`` is deliberately pinned to
  # nixpkgs release-24.11 tip (``5ab036a8...``) instead of the canonical
  # rolling rev (``addf7cf...``). The rolling rev ships accountsservice
  # built against glib 2.84+, which exports ``g_variant_builder_init_static``;
  # the ``glib2Source`` from-source recipe is pinned at 2.82.5 and does NOT
  # provide that symbol, so linking ``daemon/gdm-session-worker`` against the
  # rolling-rev accountsservice fails with ``undefined reference to
  # 'g_variant_builder_init_static'``. This is the "graduate to per-package
  # pins by carving an exception in this gate" path the suite header
  # anticipates: a single coherent snapshot for the rest of the catalog,
  # with this one ABI-driven divergence documented + exempted explicitly.
  "accountsservice",
  # ``node``, ``npm`` and ``npx`` resolve ``nixpkgs#nodejs`` at
  # ``NodeNixpkgsRev`` (nixos-26.05), whose ``nodejs`` is built with brotli
  # 1.2.1; the canonical rev's is built with 1.1.0. They reference the shared
  # ``NodeNixpkgsRev`` const rather than literals. Remove these three when
  # ``CanonicalNixpkgsRev`` moves to a commit whose ``nodejs`` is built with
  # brotli 1.2.1 or newer (see ``nixpkgs_pin``).
  "node",
  "npm",
  "npx",
  # ``nim`` is no longer here. From 2026-11-24 it was pinned to the snapshot
  # that carries Nim 2.2.10 (the operator's decision for recipe compilation),
  # and that snapshot's Nim wrapper built every C unit with ITS gcc and glibc,
  # not the canonical ones the rest of the catalog uses, so what it built
  # could not be loaded beside the catalog's other tools. The release is now
  # built by the canonical snapshot through the ``nix/nim-2.2.10`` expression.
]

iterator catalogFiles(): tuple[name, path: string] =
  for kind, path in walkDir(packagesDir()):
    if kind == pcFile and path.endsWith(".nim"):
      let name = splitFile(path).name
      if name in AuditExemptions: continue
      if name in MovedPackageImportStubs: continue
      yield (name: name, path: path)

# NEITHER READER RETURNS RAW TEXT, AND THE TWO ARE NOT INTERCHANGEABLE.
#
# A catalog entry is a Nim file whose doc comment usually EXPLAINS its
# provisioning fan-out by naming the very arms this suite scans for. MEASURED
# (DA-8): all three provisioning arms were deleted from ``nsis.nim`` — the
# ``nixPackage``, the ``scoopApp`` and the ``tarball`` — leaving only its
# header comment, which lists them; "every catalog entry declares a
# provisioning shape" stayed GREEN at 5/5 over an entry that declares none.
# Two entries (``nsis``, ``rustup``) carry such a comment today, so the audit
# was not fail-closed even though no entry had yet reached the state that
# turns it red.

proc readCatalogCode(path: string): string =
  ## Comments AND literals blanked. The mode for a needle that is a CODE
  ## spelling — ``nixPackage``, ``VersionedProvisioning(``, ``tarball url``
  ## are all DSL calls, never quoted text — so blanking literals costs
  ## nothing and also stops a URL or a description string from matching.
  nimSourceCodeOnly(readFile(path))

proc readCatalogLiterals(path: string): string =
  ## Comments blanked, literals KEPT. The mode for the pin case below, whose
  ## needles ARE literals (``"nixpkgs#``, and the two ``notin`` assertions
  ## that spell out the pin's hex). Blanking literals there would delete the
  ## subject of every one of them; leaving comments in would let a sentence
  ## quoting an old pin redden a file that no longer carries it.
  nimSourceCommentsBlanked(readFile(path))

suite "M29 Part B — catalog audit":

  test "all M29-flagged missing entries now exist":
    let dir = packagesDir()
    check dirExists(dir)
    for entry in M29NewEntries:
      let path = dir / (entry & ".nim")
      checkpoint "entry: " & entry
      check fileExists(path)

  test "every catalog entry declares a provisioning shape":
    # Every entry must declare ONE of:
    #   * ``nixPackage`` (the M21/M29 nix-first shape — pinned to either
    #     a ``"nixpkgs#..."`` selector OR a local ``expressionFile``);
    #   * a ``tarball url = ...`` arm (the pinned-URL + digest shape;
    #     94 entries already carry one, and PMC-1's ``chocolatey.nim``
    #     is the first to carry ONLY one, because a Windows package
    #     manager has no nixpkgs attribute and no Scoop manifest to
    #     harvest).
    # Either is valid provisioning; the audit just requires SOMETHING is
    # there. (M67 introduced files like ``maven.nim`` / ``gradle.nim`` /
    # ``zig.nim`` that shipped ONLY a ``VersionedProvisioning`` catalog;
    # GM4b turned those records into ``tarball`` arms of a ``package``
    # block, and a file that still carried one now FAILS here — the
    # retired second representation must not come back.)
    #
    # A tarball-only entry is a shape the project already anticipates
    # elsewhere, not a hole this audit is papering over:
    # ``scripts/verify-nix-catalog-attrs.sh`` skips such files by name
    # ("no nixpkgs# selector or rev (likely tarball/scoop)"), and the
    # DSL accepts ``tarball`` as one of its five provisioning arms
    # (``macros_a.nim``: ``["path", "nix", "tarball", "scoop",
    # "from-source"]``). The audit simply had never met an entry whose
    # only arm was ``tarball`` before.
    var seen = 0
    for entry in catalogFiles():
      let body = readCatalogCode(entry.path)
      checkpoint "entry: " & entry.name & " (" & entry.path & ")"
      let hasNixPackage = "nixPackage " in body
      let hasVersionedProvisioning = "VersionedProvisioning(" in body or
        "initVersionedProvisioning(" in body
      let hasTarball = "tarball url" in body
      check not hasVersionedProvisioning
      check hasNixPackage or hasTarball
      inc seen
    # Sanity: the catalog can't have shrunk to nothing.
    check seen >= 60

  test "every nixpkgs# entry references the canonical pin, not a copy of it":
    # Catalog hygiene: every entry that uses the ``nixpkgs#`` selector form
    # resolves against the same nixpkgs snapshot, so the Nix CI gate can probe
    # the whole catalog against a single flake input. Entries pinned to a local
    # expression (``expressionFile = ...``) are exempt — they're self-contained.
    #
    # This check used to compare 274 pasted copies of two strings against the
    # expected literals, because the DSL could not accept a `const` in a
    # provisioning setter. It can now, and the entries reference
    # `CanonicalNixpkgsRev` / `CanonicalNixpkgsNarHash` from
    # ``repro_dsl_stdlib/nixpkgs_pin``.
    #
    # So the question this test asks has changed, and got smaller. It is no
    # longer "are these 274 strings still equal to each other" — that is now
    # unrepresentable, which is the whole point. It is "does every entry go
    # through the shared const", i.e. has someone re-introduced a literal.
    # A pasted literal is the regression; catching it early is what keeps the
    # guarantee structural rather than conventional.
    var nodePinned = 0
    for entry in catalogFiles():
      let body = readCatalogLiterals(entry.path)
      if "\"nixpkgs#" notin body:
        # Local expression (stylus-style) — skip the rev pin check.
        continue
      if entry.name in ["node", "npm", "npx"]:
        # Their exemption holds only while each of them goes through
        # ``NodeNixpkgsRev``; one that fell back to a literal or to the
        # canonical rev would leave the exemption covering nothing.
        checkpoint "entry: " & entry.name & " (" & entry.path & ")"
        check entry.name in CanonicalPinExemptions
        check "nixpkgsRev = NodeNixpkgsRev" in body
        check "nixpkgsNarHash = NodeNixpkgsNarHash" in body
        check "nixpkgsRev = CanonicalNixpkgsRev" notin body
        check "nixpkgsRev = \"" notin body
        # Node's Windows archives (zip and 7z) keep node.exe, npm.cmd and
        # npx.cmd at their root and have no ``bin/`` directory, so a Windows
        # arm that names a ``bin/`` executable can never be realized.
        for arm in body.split("tarball url")[1 .. ^1]:
          if "os = \"windows\"" in arm:
            checkpoint "windows arm: " & arm.strip().splitLines()[0]
            check "Path = \"bin/" notin arm
            check "Executable = \"bin/" notin arm
        inc nodePinned
      if entry.name in CanonicalPinExemptions:
        # Graduated per-package pin (see CanonicalPinExemptions) — a
        # documented divergence from the coherent snapshot. These write their
        # own literals, or reference a pin of their own (``NodeNixpkgsRev``,
        # checked above), so they are exempt from the
        # must-reference-the-const rule too.
        continue
      checkpoint "entry: " & entry.name & " (" & entry.path & ")"
      check "nixpkgsRev = CanonicalNixpkgsRev" in body
      check "nixpkgsNarHash = CanonicalNixpkgsNarHash" in body
      # The literal must be GONE, not merely accompanied by the const. A file
      # carrying both would drift silently the next time the pin is bumped —
      # exactly the failure this suite exists to prevent.
      check "nixpkgsRev = \"" & CanonicalNixpkgsRev & "\"" notin body
      check "nixpkgsNarHash = \"" & CanonicalNixpkgsNarHash & "\"" notin body
    check nodePinned == 3

  test "the shared pin module holds well-formed values":
    # Cheap shape check on the single declaration everything now depends on.
    # A truncated rev or a narHash missing its algorithm prefix would fail at
    # realization with a hash error, far from the edit that caused it.
    check CanonicalNixpkgsRev.len == 40
    check CanonicalNixpkgsRev.allCharsInSet(HexDigits)
    check CanonicalNixpkgsNarHash.startsWith("sha256-")
    check NodeNixpkgsRev.len == 40
    check NodeNixpkgsRev.allCharsInSet(HexDigits)
    check NodeNixpkgsNarHash.startsWith("sha256-")

  test "no duplicate catalog entries (case-folded basename)":
    var seen: seq[string] = @[]
    for entry in catalogFiles():
      let key = entry.name.toLowerAscii
      checkpoint "entry: " & entry.name
      check key notin seen
      seen.add(key)

  test "each stdlib Nix expression is a pure locked flake or re-evaluated":
    # Edge-Derived-Identities.md § 5.3 (campaign M19 deliverable 1). A Nix
    # evaluation is cacheable only as a PURE LOCKED FLAKE: its source tree and
    # its locked inputs are all it can read, so they are its complete
    # evidence. Every other expression is re-evaluated on every build. Every
    # stdlib expression is a flake (the deliverable as widened on
    # 2026-11-29), and the re-evaluated list is empty; every stdlib
    # `expressionFile` must be in exactly one of the two lists, so a new one
    # cannot arrive unclassified.
    #
    # A flake here must have a `flake.lock` that locks every input it
    # declares by NAR hash, with nixpkgs at the canonical pin (the one
    # `nixpkgs_pin` declares and `nix/nixpkgs.nix` fetches): all of them
    # share one nixpkgs. Its `flake.nix` imports nixpkgs with an explicit empty
    # `config` and `overlays` (the channel through which `NIXPKGS_CONFIG`,
    # `~/.config/nixpkgs` and overlays reached the old `import … {}`), and
    # reaches nothing outside its directory: a `path:` flake's source is its
    # directory, and pure evaluation could not read `../nixpkgs.nix`.
    const
      PureFlakeExpressions = [
        "appimagetool-1.9.1",
        "appimage-runtime-20251108",
        "python3-with-modules-1.0.0",
        "stylus-0.64.0",
        "go-1.25.4",
        "python3-opentelemetry-1.34.0",
        "rust-1.94.0",
        "rust-1.97.1",
        "rust-1.98.1",
        "nim-2.2.10",
      ]
      # § 5.3 mode 2: not flakes, re-evaluated on every build; only their
      # realisation is cached. A stdlib expression added here is a
      # regression of M19 deliverable 1, which emptied the list.
      ReEvaluatedExpressions: array[0, string] = []
    #
    # These are exact rules on files the stdlib owns, not heuristics: each
    # flake has ONE input, spelled one way, and imports nixpkgs one way. A
    # flake that needs something else changes this test with it. Whether the
    # flake really evaluates in pure mode is M19's
    # `t_stdlib_nix_flakes_evaluate_pure`, which runs Nix; this audit runs
    # none.
    let nixDir = packagesDir() / "nix"
    const CanonicalInputLine =
      "inputs.nixpkgs.url = \"github:NixOS/nixpkgs/" & CanonicalNixpkgsRev &
      "\";"
    const CanonicalImport =
      "import nixpkgs { inherit system; config = { }; overlays = [ ]; }"

    # Every `expressionFile = "<literal>"` in every catalog module, however
    # it is spaced or wrapped (the DSL takes only a string literal there,
    # `macros_a.nim`). A declaration this cannot read fails the test, so a
    # new spelling extends the parser instead of going unclassified.
    var declared: seq[string] = @[]
    for path in walkDirRec(packagesDir()):
      if not path.endsWith(".nim"):
        continue
      let name = splitFile(path).name
      if name in AuditExemptions or name in MovedPackageImportStubs:
        continue
      let body = readCatalogLiterals(path)
      var at = 0
      while true:
        let i = body.find("expressionFile", at)
        if i < 0:
          break
        at = i + "expressionFile".len
        var j = at
        while j < body.len and body[j] in Whitespace: inc j
        if j >= body.len or body[j] != '=':
          continue  # a mention, not a declaration (`expressionFile*:` etc.)
        inc j
        while j < body.len and body[j] in Whitespace: inc j
        checkpoint "expressionFile in " & path & " at " & $i
        require j < body.len and body[j] == '"'
        let close = body.find('"', j + 1)
        require close > j
        var value = body[j + 1 ..< close]
        if value.startsWith("./"):
          value = value[2 .. ^1]
        checkpoint "expressionFile value: " & value
        require value.startsWith("nix/")
        let parts = value.split('/')
        require parts.len == 3 and parts[2] == "default.nix"
        if parts[1] notin declared:
          declared.add(parts[1])
        at = close
    checkpoint "declared expression directories: " & $declared
    # Both lists name exactly the expressions the stdlib declares.
    for dir in declared:
      checkpoint "expression: " & dir
      check (dir in PureFlakeExpressions) != (dir in ReEvaluatedExpressions)
    for dir in PureFlakeExpressions:
      check dir in declared
    for dir in ReEvaluatedExpressions:
      check dir in declared
      # Mode 2 has no flake: one beside it would be taken for mode 1 by the
      # engine (§ 5.3, "The engine detects a flake beside the expression
      # file") without passing the checks below.
      check not fileExists(nixDir / dir / "flake.nix")
      check not fileExists(nixDir / dir / "flake.lock")

    proc nixCode(path: string): string =
      # The file without its whole-line `#` comments, which may name
      # `../nixpkgs.nix` in prose. Trailing `#` comments and `/* */` blocks
      # are not stripped; a block comment is refused outright below.
      for line in readFile(path).splitLines():
        if not line.strip().startsWith("#"):
          result.add(line & "\n")

    for dir in PureFlakeExpressions:
      checkpoint "pure flake: " & dir
      let flakeNix = nixDir / dir / "flake.nix"
      let flakeLock = nixDir / dir / "flake.lock"
      require fileExists(flakeNix)
      require fileExists(flakeLock)
      require fileExists(nixDir / dir / "package.nix")
      let flakeText = nixCode(flakeNix)
      # One input, the canonical nixpkgs; nothing else is an input.
      check flakeText.count("inputs") == 1
      check CanonicalInputLine in flakeText
      check "outputs = { self, nixpkgs }:" in flakeText
      # nixpkgs imported once, with nothing from the environment.
      check flakeText.count("import nixpkgs") == 1
      check CanonicalImport in flakeText
      # The flake's own tree, nothing outside it, and not the mode-2 shim
      # (which imports `../nixpkgs.nix`): no `..` in any form, in any Nix
      # file the flake's source carries except `default.nix` itself.
      # Recursively: a `.nix` file in a subdirectory is part of the flake's
      # source too.
      for source in walkDirRec(nixDir / dir):
        if not source.endsWith(".nix") or
            source == nixDir / dir / "default.nix":
          continue
        checkpoint "source: " & source
        let code = nixCode(source)
        check ".." notin code
        check "/*" notin code
        check "default.nix" notin code
      let lock = parseJson(readFile(flakeLock))
      let nodes = lock["nodes"]
      let rootName = lock["root"].getStr()
      let rootInputs = nodes[rootName]{"inputs"}
      require rootInputs != nil
      # The lock locks exactly the input the flake declares, by NAR hash,
      # and was made for THIS `flake.nix`: its `original` is the declared
      # URL (a lock left over from another URL is stale, and pure
      # evaluation with `--no-update-lock-file` refuses it).
      check rootInputs.len == 1
      require rootInputs.hasKey("nixpkgs")
      require rootInputs["nixpkgs"].kind == JString
      let node = nodes[rootInputs["nixpkgs"].getStr()]
      let locked = node{"locked"}
      let original = node{"original"}
      require locked != nil and original != nil
      for (field, want) in [("type", "github"), ("owner", "NixOS"),
                            ("repo", "nixpkgs"), ("rev", CanonicalNixpkgsRev)]:
        checkpoint "field: " & field
        check original{field}.getStr() == want
        check locked{field}.getStr() == want
      check original.len == 4
      check locked{"narHash"}.getStr() == CanonicalNixpkgsNarHash

    # The Rust releases share one builder, and a flake cannot read a file
    # outside its directory (a relative `path:` input is locked with no NAR
    # hash and resolves outside the store copy), so each release carries a
    # copy of it. The copies are one file: a fix made to one copy only would
    # make the releases' toolchains differ in more than their version.
    var rustBuilder = ""
    var rustReleases = 0
    for dir in PureFlakeExpressions:
      if not dir.startsWith("rust-"):
        continue
      checkpoint "rust builder: " & dir
      let builder = nixDir / dir / "release.nix"
      require fileExists(builder)
      check "import ./release.nix" in nixCode(nixDir / dir / "package.nix")
      if rustReleases == 0:
        rustBuilder = readFile(builder)
      else:
        check readFile(builder) == rustBuilder
      inc rustReleases
    check rustReleases >= 2
    # No shared builder is left beside the flakes for a copy to drift from.
    check not fileExists(nixDir / "rust-release.nix")

  test "every file of a stdlib Nix expression is tracked, not git-ignored":
    # `.gitignore` ignores everything under `libs/*/src/` that it does not
    # re-allow by extension. An expression's own files beside its
    # `default.nix` (the patches `nix/nim-2.2.10` applies, for instance)
    # then evaluate and build in the checkout that wrote them and are
    # silently left out of the commit, so every other checkout fails to
    # instantiate the package. Asked of git itself, so a new extension
    # cannot slip past a list kept here.
    let git = findExe("git")
    if git.len == 0 or not dirExists(repoRoot() / ".git") and
        not fileExists(repoRoot() / ".git"):
      skip("not a git checkout, or no git on PATH: nothing can be ignored")
    else:
      var files: seq[string] = @[]
      for path in walkDirRec(packagesDir() / "nix"):
        files.add(path.relativePath(repoRoot()))
      check files.len > 0
      # `check-ignore` names every ignored path it is given and exits 0 when
      # it names one, 1 when it names none, 128 on an error.
      let (output, code) = execCmdEx(quoteShellCommand(
        @[git, "-C", repoRoot(), "check-ignore", "--no-index", "--"] & files))
      checkpoint "git check-ignore exit " & $code & ":\n" & output
      check code == 1
      check output.strip().len == 0
