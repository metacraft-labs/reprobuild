# `reprobuild.homeManagerModules.intent` -- a Home Manager module that applies
# a Reprobuild profile's evaluated intent, one category at a time.
#
# The profile (home.nim and its data files) stays the source of truth; this
# module reads its `repro home export` through `reprobuild.lib.readIntent`
# (a committed snapshot, or IFD) for this host and system, and translates the
# categories the host opts into (reprobuild-pm spec
# Gradual-Nix-To-Reprobuild-Migration.md §The Nix helper library, §The
# adoption ladder rung 2: Reprobuild owns the fact, Nix applies it):
#
#   reprobuild.intent.packages.enable     -> home.packages
#   reprobuild.intent.homebrew.enable     -> reprobuild.intent.homebrew.{casks,formulae}
#                                            (read by the host's Homebrew module;
#                                            Home Manager has no Homebrew option):
#                                            pkg.homebrewCask / pkg.homebrewFormula
#                                            resources, and the packages
#                                            `homebrew.realizationOf` claims
#                                            (default: reprobuild.lib.brewRealizationOf)
#   reprobuild.intent.files.enable        -> home.file
#   reprobuild.intent.environment.enable  -> home.sessionVariables / home.sessionPath
#
# Mapping rules: nix/lib/home-manager-mapping.nix. Entries that cannot be
# mapped are reported in `reprobuild.intent.unmapped` / `.uncategorized`, and
# FAIL the evaluation by default (an assertion naming each entry) --
# never dropped, and never merely warned about unless the configuration opts
# into that explicitly (`unmappedPolicy` / `uncategorizedPolicy = "warn"`;
# Core-Invariants.md §Unrecognised Input Is Rejected, Not Skipped). Entries
# of a category the host did not enable are excluded: that is the host's
# explicit opt-out, not input the module failed to recognise.
#
# Concern-scoped apply (Gradual-Nix-To-Reprobuild-Migration.md §Concern-scoped
# apply): when the host's `hosts:` entry declares the concerns Reprobuild
# applies (`evaluation.applies`), each category switch DEFAULTS to the
# complement -- on unless Reprobuild applies the category's concern
# (`categoryConcerns`: packages -> packages, homebrew -> applications,
# files -> files, environment -> environment) -- and stays overridable; an
# enabled category whose concern Reprobuild also applies is warned about
# (both sides would apply it). Uncategorized entries of a concern Reprobuild
# applies are excluded. Packages are routed by the concern Reprobuild's
# realization selection gives them (`evaluation.packages[].concern`, from the
# export's per-system classification): a host that gives Reprobuild
# `applications` and Nix `packages` (or the reverse) needs no application list
# on the Nix side (home-manager-mapping.nix). A host without a declaration:
# every switch defaults off, as before.
#
# The profile's commands (§Concern-scoped apply, "The profile's commands"):
# when Reprobuild applies `packages` or `applications` -- whose launchers it
# writes into its profile bin directory -- and Nix the environment, the
# evaluation carries `profileBin`, and the `environment` category puts that
# directory (`reprobuild.lib.profileBinPath`, resolved against
# home.homeDirectory / xdg.stateHome; output `reprobuild.intent.profileBin`)
# FIRST on home.sessionPath, so a command Reprobuild installs wins over a
# copy of the same command another tool (a Homebrew cask's link) still
# leaves on PATH. Shell startup code that re-prepends such a directory after
# hm-session-vars.sh (`eval "$(brew shellenv)"`, path_helper) must
# re-prepend this one after it.
#
# The profile's shell completion (the home-profile design,
# "Shell Completion Of Profile Packages" §2a): on the same hosts the
# evaluation carries `profileShare`, the stable directory of the active
# generation's completion tree (output `reprobuild.intent.profileShare`), and
# the `environment` category makes the shells read it with the text
# `reprobuild.lib.completionInitTexts` gives -- the text `repro home apply`
# writes where it applies the environment itself: into
# programs.bash.initExtra and programs.zsh.initContent (effective where Home
# Manager manages that shell; the Zsh text runs before Home Manager's own
# compinit), and into xdg.configFile."fish/conf.d/repro-home-completion.fish",
# which every fish reads. A Bash Home Manager does not manage still finds the
# tree through bash-completion's PATH lookup next to `profileBin`.
#
# User documentation: docs/users/content/reference/nix-library.md (options and
# functions) and the guide
# docs/users/content/guides/machines/drive-home-manager-from-a-profile.md.
{ reprobuildLib }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.reprobuild.intent;
  mapping = import ../lib/home-manager-mapping.nix { inherit lib; };

  result = reprobuildLib.readIntent (
    {
      inherit (cfg) host system;
    }
    // lib.optionalAttrs (cfg.snapshot != null) { inherit (cfg) snapshot; }
    // lib.optionalAttrs (cfg.profileDir != null) { inherit (cfg) profileDir; }
    // lib.optionalAttrs (cfg.buildSystem != null) { inherit (cfg) buildSystem; }
    // lib.optionalAttrs (cfg.nixos != null) { inherit (cfg) nixos; }
    // lib.optionalAttrs (cfg.packagesCatalog != null) { inherit (cfg) packagesCatalog; }
    // lib.optionalAttrs (cfg.catalogClones != null) { inherit (cfg) catalogClones; }
  );

  # The concerns Reprobuild applies on this host, or null when its entry
  # declares none (then nothing is derived from it).
  applies = result.evaluation.applies or null;
  reprobuildApplies = concern: applies != null && lib.elem concern applies;
  complementDefault = name: applies != null && !(reprobuildApplies mapping.categoryConcerns.${name});

  # Realization sources: refused, by throwing, when a mapping names
  # a package that is no canonical package, one the profile selects on no
  # host, or is malformed. Forced by every output of `mapped`.
  sourceProblems = reprobuildLib.realizationSourceProblems {
    sources = cfg.realizationSources;
    inherit (result) document;
  };
  checkedSources =
    if sourceProblems == [ ] then
      cfg.realizationSources
    else
      throw "reprobuild.intent.realizationSources: ${toString (builtins.length sourceProblems)} refused mapping(s):\n  ${lib.concatStringsSep "\n  " sourceProblems}";

  mapped = mapping.mapIntent {
    realizationSources = checkedSources;
    inherit (result) evaluation;
    inherit pkgs;
    inherit (cfg) system;
    concerns = result.document.concerns or null;
    categories = {
      packages = cfg.packages.enable;
      homebrew = cfg.homebrew.enable;
      files = cfg.files.enable;
      environment = cfg.environment.enable;
    };
    inherit (reprobuildLib) lookupNixRealization resolveRealizationSource;
    brewRealizationOf = cfg.homebrew.realizationOf;
  };

  # Where the launchers of the concerns Reprobuild applies are, when Nix
  # owns the environment (null otherwise).
  profileBin = reprobuildLib.profileBinPath {
    inherit (result) evaluation;
    inherit (config.home) homeDirectory;
    xdgStateHome = config.xdg.stateHome;
  };

  # Where the shell-completion tree of the active generation is, on the same
  # hosts (null otherwise, or when the export predates it).
  profileShare = reprobuildLib.profileSharePath {
    inherit (result) evaluation;
    inherit (config.home) homeDirectory;
    xdgStateHome = config.xdg.stateHome;
  };
  completionTexts =
    if profileShare == null then
      {
        bash = "";
        zsh = "";
        fish = "";
      }
    else
      reprobuildLib.completionInitTexts profileShare;
  activateCompletion = cfg.environment.enable && profileShare != null;

  describe = e: "${e.category}: ${e.id}: ${e.reason}";
  policyMessages =
    policy: what: entries:
    lib.optional (entries != [ ]) {
      inherit policy;
      message = "reprobuild.intent: ${toString (builtins.length entries)} ${what} for host ${cfg.host} on ${cfg.system}:\n  ${
        lib.concatMapStringsSep "\n  " describe entries
      }";
    };
  reports =
    policyMessages cfg.unmappedPolicy
      "intent entries of enabled categories could not be mapped onto Home Manager"
      mapped.unmapped
    ++
      policyMessages cfg.uncategorizedPolicy
        "intent entries have no Home Manager category (Reprobuild applies them, or nothing does)"
        mapped.uncategorized;

  category =
    name: description:
    lib.mkOption {
      type = lib.types.submodule {
        options.enable = lib.mkOption {
          type = lib.types.bool;
          default = complementDefault name;
          defaultText = lib.literalMD "on exactly when the host's `hosts:` entry declares `applies:` and does not list `${mapping.categoryConcerns.${name}}`";
          description = "Whether to enable ${description}.";
        };
      };
      default = { };
    };

  # Both sides would apply the concern: the switch was turned on although the
  # declaration gives the concern to Reprobuild.
  bothApply = lib.filter (name: cfg.${name}.enable && reprobuildApplies mapping.categoryConcerns.${name}) (
    lib.attrNames mapping.categoryConcerns
  );
in
{
  options.reprobuild.intent = {
    enable = lib.mkEnableOption "applying a reprobuild profile's evaluated intent through Home Manager";

    host = lib.mkOption {
      type = lib.types.str;
      description = "The host the profile is evaluated for (its `hosts:` entry selects the activities).";
    };
    system = lib.mkOption {
      type = lib.types.str;
      default = pkgs.stdenv.hostPlatform.system;
      defaultText = lib.literalExpression "pkgs.stdenv.hostPlatform.system";
      description = "The target system the guards are evaluated for (a `repro home export --target` name).";
    };
    nixos = lib.mkOption {
      type = lib.types.nullOr lib.types.bool;
      default = null;
      example = true;
      description = "Whether this host is NixOS, for the profile's `nixos` guards. A Linux target's system name does not say whether it is NixOS, since Home Manager configurations exist for both, so it is stated here. `null` leaves it unstated: a profile whose guards reach `nixos` then fails the evaluation instead of reading it as `false`.";
    };
    snapshot = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "A committed `repro home export` document (snapshot mode). Kept current with `repro home export --check`.";
    };
    profileDir = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "The profile directory, for import-from-derivation mode (used when `snapshot` is `null`).";
    };
    packagesCatalog = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "For import-from-derivation mode: a `reprobuild-packages` checkout that the sandboxed `repro home export` reads package definitions from (`$REPROBUILD_PACKAGES_ROOT`). The export needs it to tell which packages are applications on a host whose `hosts:` entry declares `applies:`. Without it, every package that catalog defines is `unresolved`. Ignored in snapshot mode.";
    };
    catalogClones = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "For import-from-derivation mode: a directory laid out as the shared clone root (`github.com/<owner>/<repo>.git`, a bare clone holding each pinned commit). The sandboxed `repro home export` reads the catalogs the profile imports (`repro-catalogs.toml`) from it (`$REPRO_WORKSPACE_CLONES`). Without it, an export of a profile with imports is refused. Ignored in snapshot mode.";
    };
    buildSystem = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "For import-from-derivation mode: the system that runs `repro home export`. This is the evaluator's system, not the target's. Defaults to `builtins.currentSystem` where the evaluation exposes it.";
    };

    realizationSources = lib.mkOption {
      type = lib.types.attrsOf lib.types.raw;
      default = { };
      example = lib.literalExpression ''
        {
          nil = { nixpkgs = inputs.nixpkgs-unstable.legacyPackages.''${pkgs.stdenv.hostPlatform.system}; };
          grok = { packages = inputs.llm-agents.packages.''${pkgs.stdenv.hostPlatform.system}; };
          reprobuild = { derivation = inputs.reprobuild.packages.''${pkgs.stdenv.hostPlatform.system}.default; };
        }
      '';
      description = ''
        Where the Nix realization of a canonical package comes from when it is not this configuration's nixpkgs, by canonical name. A source is `{ nixpkgs = <package set>; attribute ? null; }`, `{ packages = <package set>; attribute ? null; }` (a flake's `packages.<system>`), or `{ derivation = <derivation>; }`. Without `attribute`, a `nixpkgs` source takes the attribute the catalog names, and a `packages` source takes the canonical name. A mapping is realization, never selection: it decides where a package the profile selects comes from, not whether a host gets it. A mapping for a name that is not a canonical package, and one for a canonical package the profile selects on no host, fail the evaluation. A selected package with neither a mapping nor a catalog record is still unmapped.
      '';
    };

    packages = category "packages" "`home.packages` from the intent's packages (nixpkgs attributes from the `reprobuild-nix-packages` catalog)";
    files = category "files" "`home.file` from `fs.userFile` resources";
    environment = category "environment" "`home.sessionVariables` and `home.sessionPath` from `env.userVariable` and `env.userPath` resources";
    homebrew = lib.mkOption {
      type = lib.types.submodule {
        options = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = complementDefault "homebrew";
            defaultText = lib.literalMD "on exactly when the host's `hosts:` entry declares `applies:` and does not list `applications`";
            description = "Whether to enable Homebrew token lists from `pkg.homebrewCask` and `pkg.homebrewFormula` resources and from Homebrew-realized packages.";
          };
          realizationOf = lib.mkOption {
            type = lib.types.functionTo (lib.types.nullOr (lib.types.attrsOf lib.types.str));
            # The pinned Homebrew contribution catalog (reprobuild-brew-packages),
            # read by `reprobuild.lib.brewRealizationOf`.
            default = reprobuildLib.brewRealizationOf;
            defaultText = lib.literalExpression "reprobuild.lib.brewRealizationOf";
            description = "A function that takes `{ name, system }` and returns the Homebrew realization of that canonical package: `null`, or `{ kind = \"cask\" | \"formula\"; token; tap; }`. The default, `reprobuild.lib.brewRealizationOf`, reads the Homebrew contribution catalog the reprobuild flake pins (`reprobuild-brew-packages`). There a cask claims a package on darwin systems, and a formula claims one on darwin and Linux. A package the function claims goes to the token lists instead of `home.packages`. Set it to `_: null` to claim nothing.";
          };
          casks = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            readOnly = true;
            description = "Cask tokens the intent asks for (output).";
          };
          formulae = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            readOnly = true;
            description = "Formula tokens the intent asks for (output).";
          };
        };
      };
      default = { };
    };

    unmappedPolicy = lib.mkOption {
      type = lib.types.enum [
        "error"
        "warn"
      ];
      default = "error";
      description = "What an entry of an enabled category that cannot be mapped does. It fails the evaluation (an assertion, the default) or, as an explicit opt-in, warns.";
    };
    uncategorizedPolicy = lib.mkOption {
      type = lib.types.enum [
        "error"
        "warn"
      ];
      default = "error";
      description = "What an entry no category covers (config overrides, resource kinds Home Manager has no option for) does. It fails the evaluation (an assertion, the default) or, as an explicit opt-in while reprobuild applies those entries, warns.";
    };

    evaluation = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      description = "The evaluated intent (output): what `repro home export --target` reports for this host and system.";
    };
    profileBin = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      readOnly = true;
      description = "The directory holding the launchers of the concerns reprobuild applies on this host (output). It is set when the host's `hosts:` entry gives reprobuild `packages` or `applications` and leaves `environment` to Nix, and is `null` otherwise. The `environment` category puts it first on `home.sessionPath`.";
    };
    profileShare = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      readOnly = true;
      description = "The directory of the active generation's shell-completion tree (output). Set on the same hosts as `profileBin`, when the export publishes it, and `null` otherwise. The `environment` category makes Bash and Zsh read it through `programs.bash.initExtra` and `programs.zsh.initContent` (only where Home Manager manages that shell) and Fish through `fish/conf.d/repro-home-completion.fish`.";
    };
    unmapped = lib.mkOption {
      type = lib.types.listOf (lib.types.attrsOf lib.types.str);
      readOnly = true;
      description = "Entries of enabled categories that could not be mapped (output): `{ category, id, reason }`.";
    };
    uncategorized = lib.mkOption {
      type = lib.types.listOf (lib.types.attrsOf lib.types.str);
      readOnly = true;
      description = "Entries no category covers (output): `{ category, id, reason }`.";
    };
  };

  config = lib.mkIf cfg.enable {
    reprobuild.intent = {
      inherit (result) evaluation;
      inherit profileBin profileShare;
      # Forcing the source check here makes a refused mapping fail the
      # evaluation even for a host whose profile selects no package.
      unmapped = builtins.seq checkedSources mapped.unmapped;
      inherit (mapped) uncategorized;
      homebrew = {
        inherit (mapped) casks formulae;
      };
    };

    home.packages = lib.mkIf cfg.packages.enable mapped.packages;
    home.file = lib.mkIf cfg.files.enable mapped.files;
    home.sessionVariables = lib.mkIf cfg.environment.enable mapped.sessionVariables;
    home.sessionPath = lib.mkIf cfg.environment.enable (
      lib.mkMerge [
        (lib.mkBefore (lib.optional (profileBin != null) profileBin))
        mapped.sessionPath
      ]
    );
    # The profile's shell completion: before Home Manager's own fpath entries
    # (order 520) and compinit (570), so a compinit that runs after it scans
    # the tree too.
    programs.bash.initExtra = lib.mkIf activateCompletion completionTexts.bash;
    programs.zsh.initContent = lib.mkIf activateCompletion (lib.mkOrder 515 completionTexts.zsh);
    xdg.configFile."fish/conf.d/repro-home-completion.fish" = lib.mkIf activateCompletion {
      text = completionTexts.fish;
    };

    assertions = map (r: {
      assertion = false;
      inherit (r) message;
    }) (lib.filter (r: r.policy == "error") reports);
    warnings =
      map (r: r.message) (lib.filter (r: r.policy == "warn") reports)
      ++ map (
        name:
        "reprobuild.intent: category `${name}` is enabled for host ${cfg.host}, but its `hosts:` entry declares that Reprobuild applies `${mapping.categoryConcerns.${name}}` there (applies: ${builtins.toJSON applies}): both sides apply it"
      ) bothApply;
  };
}
