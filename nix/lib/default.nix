# The Reprobuild Nix helper library, exported as `reprobuild.lib`.
#
# Reprobuild is the source of truth and Nix a consumer (reprobuild-pm spec
# Gradual-Nix-To-Reprobuild-Migration.md §Principles P1, §The Nix helper
# library). Each consumer gets the same small set of readers instead of
# re-solving provisioning and parsing on its own:
#
#   readData           a plan-time data file, rows selected as the planner does
#   readIntent         a `repro home export` document (snapshot or IFD),
#                      evaluated for a target system and host
#   nixRealizationOf   canonical package -> nixpkgs attribute, from the pinned
#                      reprobuild-nix-packages contribution records
#   brewRealizationOf  canonical package -> Homebrew cask / formula token,
#                      from the pinned reprobuild-brew-packages contribution
#                      records (bridge records: Reprobuild never realizes them)
#   hostSystemManagement  who manages a host's system scope (here, or
#                      elsewhere with a pointer), from an export
#   profileBinPath     an evaluation's `profileBin` -> the absolute directory
#                      holding the launchers of the concerns Reprobuild
#                      applies, for the Nix side to put on PATH
#   profileSharePath   an evaluation's `profileShare` -> the absolute directory
#                      of the profile's shell-completion tree
#   completionInitTexts  a tree directory -> the Bash, Zsh and Fish text that
#                      makes each shell read it
#   homeManagerFacts   a Home Manager configuration -> host facts, the Nix
#                      side of `repro home compare` (homeEquivalenceCheck
#                      runs the comparison as a check)
#
# User documentation: docs/users/content/reference/nix-library.md, and the
# guides under docs/users/content/guides/machines/.
#
# Arguments (supplied by flake.nix; a non-flake consumer can call this file
# directly):
#   catalogs  -- `[ { name; records; } ]`, published contribution-records
#                documents (`provisioning-contributions.json`). Every reader
#                reads every catalog and takes the records of its own kind
#                (Nix, Homebrew), so one list serves both.
#   pkgsFor   -- system -> nixpkgs package set, for the IFD derivation
#   reproFor  -- system -> the `repro` package that runs in it
{
  catalogs ? [ ],
  pkgsFor ? (system: throw "reprobuild.lib: no package set for ${system} (IFD mode needs pkgsFor)"),
  reproFor ? (
    system: throw "reprobuild.lib: no repro package for ${system} (IFD mode needs reproFor)"
  ),
}:
let
  predicate = import ./predicate.nix;
  platforms = import ./platforms.nix;
  hostSelection = import ./hosts.nix;
  data = import ./data.nix { inherit predicate platforms hostSelection; };
  intent = import ./intent.nix { inherit predicate platforms hostSelection; };
  realizations = import ./realizations.nix { inherit catalogs; };
  sourceLib = import ./realization-sources.nix { inherit (realizations) lookup; };
  # `lookupCanonical` that also identifies a derivation a realization source
  # resolves to (nix/lib/realization-sources.nix), by store path, before the
  # catalog's name-based lookup.
  lookupCanonical =
    {
      pkgs,
      drv,
      index ? realizations.reverseIndex pkgs,
      realizationSources ? { },
    }:
    let
      viaSource =
        if realizationSources == { } then null else sourceLib.identify { sources = realizationSources; inherit drv; };
    in
    if viaSource != null then
      viaSource // { packageName = viaSource.name or null; }
    else
      realizations.lookupCanonical { inherit pkgs drv index; };
  brew = import ./brew.nix { inherit catalogs; };
  hostFacts = import ./host-facts.nix {
    realizations = realizations // {
      inherit lookupCanonical;
    };
    inherit reproFor;
    brew = {
      lookupToken = brew.lookupBrewToken;
    };
  };
in
{
  inherit (data) readData;
  inherit (realizations) nixRealizationOf;
  readIntent = intent.mkReadIntent { inherit pkgsFor reproFor; };

  # `profileBinPath { evaluation, homeDirectory, xdgStateHome ? <home>/.local/state }`
  # -> the absolute profile bin directory of a host where Reprobuild applies
  # `packages` / `applications` and Nix the environment (the evaluation's
  # `profileBin`), or null (nix/lib/intent.nix).
  inherit (intent) profileBinPath;

  # `profileSharePath { evaluation, homeDirectory, xdgStateHome ? <home>/.local/state }`
  # -> the absolute directory of the active generation's shell-completion
  # tree on such a host (the evaluation's `profileShare`), or null; and
  # `completionInitTexts <dir>` -> `{ bash; zsh; fish; }`, the text that makes
  # each shell read it (nix/lib/intent.nix).
  inherit (intent) profileSharePath completionInitTexts;

  # `hostSystemManagement { host, snapshot ? null, document ? null }` ->
  # `{ host, managed = "here" | "elsewhere", managedBy }`: who manages a
  # host's system scope, read from an export without evaluating a target
  # system (GM10; nix/lib/intent.nix). A system switch asks it before taking
  # over a host.
  inherit (intent) hostSystemManagement;

  # The reverse of nixRealizationOf, for the equivalence report:
  # `{ pkgs, drv }` -> `{ found, name, attribute, packageName }` or
  # `{ found = false; reason; packageName; }` (nix/lib/realizations.nix).
  # `realizationSources ? { }` (realization-sources.nix) first identifies a
  # derivation that a source resolves to, by store path, as that canonical name.
  lookupNixPackageName = lookupCanonical;

  # Realization sources (nix/lib/realization-sources.nix):
  # `resolveRealizationSource { name, source }` -> `{ found, drv, label }` or
  # `{ found = false; reason; }`; `realizationSourceProblems { sources,
  # document }` -> the refusals for a mapping (a name that is no canonical
  # package, a canonical package the document selects on no host, a malformed
  # source), empty when there are none.
  resolveRealizationSource = { name, source }: sourceLib.resolve name source;
  realizationSourceProblems =
    { sources ? { }, document }:
    sourceLib.problems {
      inherit sources;
      catalogNames = realizations.catalogPackageNames;
      selectedNames = intent.selectedPackageNames document;
    };

  # Host facts (nix/lib/host-facts.nix; user guide
  # docs/users/content/guides/machines/compare-with-home-manager.md):
  # `homeManagerFacts` -- the Nix side of `repro home compare`, a derivation
  # writing the facts of a Home Manager configuration; `homeEquivalenceCheck`
  # -- a check derivation comparing it with `repro home facts` of a profile.
  inherit (hostFacts) homeManagerFacts homeEquivalenceCheck reprobuildFacts;

  # Non-throwing form of nixRealizationOf: `{ found, attribute, attrPath,
  # record, catalog }` or `{ found = false; reason; }`.
  lookupNixRealization = realizations.lookup;

  # Homebrew (nix/lib/brew.nix). `brewRealizationOf { name, system }` ->
  # null | `{ kind, token, tap }` is the Home Manager intent module's
  # `homebrew.realizationOf` hook; `lookupBrewRealization name` and
  # `lookupBrewToken { kind ? "cask", token }` are the non-throwing,
  # reporting forms (canonical name -> token, token -> canonical name);
  # `brewRecords` lists every record.
  inherit (brew)
    brewRealizationOf
    lookupBrewRealization
    lookupBrewToken
    brewRecords
    ;

  # Evaluate an already-read export document (an attribute set) for a target
  # system and host -- what readIntent does after reading. Throws when the
  # document cannot describe the system.
  evaluateExport =
    doc: system: host:
    intent.evaluate doc system host;

  # The derivation readIntent's IFD mode imports.
  inherit (intent) exportDerivation;

  # The built-in predicate grammar: `validate source` ->
  # `{ ok, ast }` / `{ ok = false, class, message }`; `holds facts source`.
  predicates = {
    inherit (predicate) validate holds evaluate;
    factsFor = platforms.factsFor;
    factsWith = platforms.factsWith;
  };
  targetSystems = platforms.systems;

  # Failure-as-value forms used by the library's own tests.
  internal = {
    inherit (data) readDataResult;
    inherit (intent) refusalReason hostRefusalReason;
  };
}
