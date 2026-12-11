## NDE-G1: native GNOME compositor package impl module (Tier-1).
##
## Implements the spec at
## ``reprobuild-specs/ReproOS-Wayland-DEs-PoC.milestones.org`` §NDE-G1.
##
## This module is the build-time implementation backing the package
## declaration at
## ``recipes/packages/desktop-environments/gnome/repro.nim``. Mirrors the
## NDE-H1 (sway) + NDE0-K / NDE0-G / NDE0-D / NDE0-S layout: the DSL
## ``parsePackageDef`` macro at
## ``libs/repro_project_dsl/src/repro_project_dsl/macros_a.nim`` only
## recognises ``executable`` / ``library`` / ``uses`` / ``config`` /
## ``outputs`` section heads, so the spec'd ``files gdmConfig:`` and
## ``service displayManager:`` block forms don't yet work and the impl
## is exposed as ordinary Nim procs.
##
## ## What this package owns
##
## Per spec §NDE-G1, the native package replaces the Tier-2 surrogate's
## raw-heredoc gdm3 configuration with declarative, configurable-driven
## emissions. The file-emission outputs:
##
##   * ``/etc/gdm3/custom.conf`` — spec'd ``fs.configFile()`` emission
##     with INI-shaped content. The ``autoLogin`` / ``autoLoginUser`` /
##     ``waylandSession`` / ``disableInitialSetup`` configurables
##     propagate to the rendered content + the content-addressed store
##     path. This is the spec NDE-G1 acceptance literal: toggling
##     ``autoLogin`` from ``true`` to ``false`` re-keys only this
##     output.
##   * ``/etc/ld.so.conf.d/00-reproos-linux.conf`` — managedBlock
##     contribution (scope=system, packageName=gnome, blockId=libpaths,
##     priority=500). Lists the gnome-shell + mutter + gnome-session
##     store-path ``usr/lib/x86_64-linux-gnu/`` entries. v1 plants STUB
##     paths since the .debs aren't vendored yet (see honest deferrals);
##     the fingerprint hygiene + sentinel shape are spec-compatible so
##     the multi-contributor merge step (NDEM1) reads a forward-
##     compatible block.
##   * ``/usr/lib/systemd/system/gdm.service`` — Type=notify display-
##     manager unit that runs the gdm3 binary. Planted at the cascade-G
##     path (R9 systemd 257.9 dropped /lib/systemd/system from
##     UnitPath).
##   * ``/etc/wayland-sessions/gnome.desktop`` — XDG session entry file
##     with ``Name=GNOME``, ``Exec=/usr/local/bin/gnome-session``,
##     ``Type=Application``, ``DesktopNames=GNOME``,
##     ``X-GDM-SessionRegisters=true``. The display-manager greeter
##     reads this directory to populate the session-picker dropdown.
##
## ## What this package consumes
##
## Per spec NDE-G1 ``uses:`` — apt-jammy (snapshot + gdm/gnome-shell/
## mutter/gnome-settings-daemon/at-spi2-core/gnome-session debs) +
## systemd-session (PAM + user-session targets) + dbus-broker (system
## bus runtime) + graphics-stack (GL / Wayland prerequisites). v1 of
## NDE-G1 records the snapshot pin in every cache key but does NOT
## extract the .debs — that work tracks Tier-2 conventions. The native
## package ships the DECLARATIVE front end so downstream packages
## (NDEM1) can already ``uses: "gnome >=0.1.0"`` and consume the
## output handles.
##
## ## Reuse from NDE0-S
##
## NDE0-S's ``systemd_session.nim`` exports the minimal-viable
## ``configFile`` / ``managedBlock`` / ``ManagedFiles`` /
## ``DefaultStoreRoot`` / ``BlockScope`` helpers. This module imports
## them via the ``graphics_stack`` transitive re-export (so the
## cascade-G coordination + the NDE-spec-block triple-form sentinel
## shape stay aligned with the foundation packages and the sister
## NDE-H1 sway package).
##
## ## Honest deferrals
##
## * **gnome-shell / mutter / gdm3 .deb extraction is OUT of scope for
##   v1.** The ld.so.conf.d block lists stub store paths whose hash is
##   a pure function of the snapshot pin + bundle name (same pattern
##   NDE-H1 + NDE0-G use with ``bundleStubHash``). When the apt-jammy
##   ``debs:`` extraction path lands for compositor binaries, the stub
##   paths migrate to real content-addressed extracted directories; the
##   cache-key contract is preserved (the fingerprint hash changes only
##   when the snapshot or the bundle set does).
##
## * **agent-harbor integration is DEFERRED to NDA-placeholder.** GNOME-
##   on-ReproOS will eventually surface an agent-harbor extension /
##   Shell-extension pane. That requires the agent-harbor handshake
##   protocol which isn't merged yet; v1 of NDE-G1 emits no extension
##   configuration.
##
## * **Generation-switch atomic activation is NDEM1 work.** The spec
##   acceptance ("Switch generation → login screen behaviour changes
##   atomically") needs the system-generation switching layer (NDEM1)
##   to read this package's outputs and plant the live ``/etc/gdm3/``
##   symlinks. v1 emits the output handles; the consumer that turns
##   them into the live /etc/ tree is NDEM1.
##
## * **``files gdmConfig:`` + ``service displayManager:`` DSL blocks**:
##   pure DSL spec at this point. Semantics encoded directly in the
##   Nim helpers exported from this module.

import std/[algorithm, os, strutils]

import nimcrypto/sha2 as nc_sha2

import ../apt_jammy
import ../de_foundation/systemd_session
import ../de_foundation/graphics_stack

# Re-export the symbols downstream consumers need so a ``uses: "gnome
# >=0.1.0"`` package can do everything from one import. Mirror of NDE-H1
# (sway) and NDE0-K's re-export discipline.
export apt_jammy.AptFiles
export systemd_session
export graphics_stack

# ---------------------------------------------------------------------------
# Version constants — part of every emitted-output fingerprint.
# ---------------------------------------------------------------------------

const
  NdeG1Version* = "0.1.0"

  ## Canonical package name segment for the NDE-spec-block sentinels.
  ## Matches the ``package`` form's registered name in
  ## ``recipes/packages/desktop-environments/gnome/repro.nim``.
  ## Sentinel format ``# >>> repro:system:gnome:<blockId> >>>`` —
  ## MUST NOT be ``sway`` / ``hyprland`` / ``plasma``.
  NdeG1PackageName* = "gnome"

  ## NDE-spec-block libpaths blockId. Matches NDE0-G + NDE-H1's
  ## canonical block-id every DE-stack package contributes to.
  NdeG1LibpathsBlockId* = "libpaths"

  ## NDE-spec-block priority for compositor packages. Per the spec
  ## worked example (Generated-Configuration-Files.md §"Worked
  ## example — /etc/ld.so.conf.d/"): "the three priority-500
  ## compositors then sort by package name". Lower numbers sort
  ## earlier in the (priority, packageName, blockId) order; foundation
  ## graphics-stack is priority=100; compositors are priority=500.
  NdeG1LibpathsPriority* = 500

  ## Path under the content-addressed store where the gdm3 daemon
  ## INI-config lands. Spec literal:
  ## ``fs.configFile(path = "/etc/gdm3/custom.conf", ...)``. The
  ## canonicalised in-store form drops the leading slash.
  NdeG1GdmConfigPath* = "etc/gdm3/custom.conf"

  ## Path under the content-addressed store where the gdm display-
  ## manager systemd unit lands. Cascade-G fix: ``usr/lib/systemd/system/``
  ## (R9 systemd 257.9 dropped the legacy /lib/systemd/system entry
  ## from UnitPath).
  NdeG1GdmServicePath* = "usr/lib/systemd/system/gdm.service"

  ## XDG session entry path. Display managers (gdm itself + sddm)
  ## scan ``/etc/wayland-sessions/`` for ``*.desktop`` entries to
  ## populate the session-picker dropdown.
  NdeG1SessionDesktopPath* = "etc/wayland-sessions/gnome.desktop"

  ## The libpaths host file path the managedBlock contribution lands
  ## under (shared with NDE0-G + NDE-H1's contributions; the multi-
  ## contributor merge at NDEM1 unions them).
  NdeG1LdConfPath* = "etc/ld.so.conf.d/00-reproos-linux.conf"

# ---------------------------------------------------------------------------
# sha256 helper (used to compose the stub bundle hashes for the
# ld.so.conf.d block; the main emissions go through NDE0-S's helpers
# which embed their own per-output Nde0sVersion in the hash).
# ---------------------------------------------------------------------------

proc sha256OfBytes(bytes: openArray[byte]): string =
  var ctx: nc_sha2.sha256
  ctx.init()
  ctx.update(bytes)
  let digest = ctx.finish()
  result = newStringOfCap(64)
  const Hex = "0123456789abcdef"
  for i in 0 ..< 32:
    let b = digest.data[i].uint8
    result.add(Hex[int(b shr 4)])
    result.add(Hex[int(b and 0x0f)])

proc sha256OfString(s: string): string =
  if s.len == 0:
    sha256OfBytes(default(array[0, byte]))
  else:
    sha256OfBytes(cast[ptr UncheckedArray[byte]](
      s[0].unsafeAddr).toOpenArray(0, s.len - 1))

# ---------------------------------------------------------------------------
# Configurables + outputs
# ---------------------------------------------------------------------------

type
  GnomeConfig* = object
    ## NDE-G1 configurables per the spec example. Defaults match the
    ## spec'd values: autoLogin=true, autoLoginUser="repro",
    ## waylandSession=true, disableInitialSetup=true, jammy snapshot
    ## pin.
    aptSnapshot*: string

    ## When ``true``, gdm logs the ``autoLoginUser`` in automatically
    ## at boot (skip the greeter password prompt). Default ``true``
    ## per spec NDE-G1 — the load-bearing acceptance toggles this from
    ## ``true`` to ``false`` to demonstrate the cache-key propagation
    ## contract: only ``/etc/gdm3/custom.conf`` re-keys.
    autoLogin*: bool

    ## Account used when ``autoLogin`` is ``true``. Default ``"repro"``
    ## (matches NDE0-S's ``defaultUser``). Bound into the
    ## ``AutomaticLogin=<user>`` line of /etc/gdm3/custom.conf.
    autoLoginUser*: string

    ## When ``true``, gdm advertises the Wayland session entry as the
    ## default. When ``false``, gdm falls back to the (deferred) Xorg
    ## session. Bound into ``WaylandEnable=true|false`` of
    ## /etc/gdm3/custom.conf.
    waylandSession*: bool

    ## When ``true``, suppress gnome-initial-setup on first boot (the
    ## "welcome" wizard that runs once per fresh user account). The
    ## ReproOS MVP uses a serial console + autologin user, so the
    ## wizard would block the boot acceptance gate.
    disableInitialSetup*: bool

    ## Root the helpers write into. Test harnesses override.
    storeRoot*: string

  GnomeOutputs* = object
    ## Output handles for every emitted file. Each is a separate
    ## content-addressed ``ManagedFiles`` so the cache keys are
    ## independent.
    ##
    ## **Invalidation matrix** (load-bearing for NDE-G1 acceptance):
    ##
    ##   * Toggling ``autoLogin`` / ``autoLoginUser`` /
    ##     ``waylandSession`` / ``disableInitialSetup`` → re-emits
    ##     ``gdmConfig`` only; leaves ``ldConfBlock`` + ``gdmService``
    ##     + ``sessionDesktopEntry`` cached.
    ##   * Toggling ``aptSnapshot`` → re-emits ``ldConfBlock`` only
    ##     (the bundle stub hashes embed the snapshot); leaves
    ##     ``gdmConfig`` + ``gdmService`` + ``sessionDesktopEntry``
    ##     cached.
    gdmConfig*:            ManagedFiles
    ldConfBlock*:          ManagedFiles
    gdmService*:           ManagedFiles
    sessionDesktopEntry*:  ManagedFiles

proc defaultConfig*(): GnomeConfig =
  ## The spec'd defaults. Tests use this then mutate one field at a
  ## time to exercise configurable propagation. Spec literal values:
  ## autoLogin=true, autoLoginUser="repro", waylandSession=true,
  ## disableInitialSetup=true, aptSnapshot=jammy/20260615.
  result = GnomeConfig(
    aptSnapshot:         "ubuntu/jammy/20260615T000000Z",
    autoLogin:           true,
    autoLoginUser:       "repro",
    waylandSession:      true,
    disableInitialSetup: true,
    storeRoot:           systemd_session.DefaultStoreRoot)

# ---------------------------------------------------------------------------
# Bundle stub hashes for the ld.so.conf.d block (v1 deferral).
#
# Same shape as NDE-H1's + NDE0-G's bundleStubHash: 16-char hex pure
# function of (snapshot, bundle-name) so toggling the snapshot or
# extending the bundle list invalidates the block content (and therefore
# its content-addressed store path).
# ---------------------------------------------------------------------------

const
  ## The 3 jammy bundle pins NDE-G1 contributes to /etc/ld.so.conf.d/.
  ## v1 lists gnome-shell (the user shell) + mutter (the Wayland
  ## compositor library) + gnome-session (the session manager). When
  ## the .deb extraction lands, these bundle names map to real
  ## package sets — see ``recipes/catalog/linux/gnome-shell.json`` /
  ## ``mutter.json`` / ``gnome-session.json`` for the planned shapes
  ## (catalogs not vendored yet; this is a forward-compatible stub).
  NdeG1Bundles* = [
    ("gnome-shell",   @["gnome-shell", "gdm3"]),
    ("mutter",        @["mutter", "libmutter-10-0"]),
    ("gnome-session", @["gnome-session", "gnome-session-bin"])]

proc bundleStubHash*(snapshot, bundleName: string): string =
  ## 16-char hex stub mirroring NDE-H1's + NDE0-G's ``bundleStubHash``
  ## shape: ``sha256(prefix + version + snapshot + bundleName)[0..15]``.
  let composed = "gnomeBundleStub" & NdeG1Version & snapshot & bundleName
  result = sha256OfString(composed)[0 ..< 16]

# ---------------------------------------------------------------------------
# Render the /etc/gdm3/custom.conf content.
# ---------------------------------------------------------------------------

proc boolToIni(b: bool): string =
  ## INI-style true/false (lowercase — gdm parses these
  ## case-insensitively but the spec literal in NDE-G1 uses lowercase).
  if b: "true" else: "false"

proc renderGdmConfig*(cfg: GnomeConfig): string =
  ## Emit gdm3's INI-format ``custom.conf`` with the configurable-
  ## bound ``[daemon]`` keys + the fixed ``[chooser]`` /
  ## ``[security]`` / ``[xdmcp]`` / ``[debug]`` /
  ## ``[InitialSetupEnable]`` sections.
  ##
  ## **Determinism**: section order is hand-authored (daemon →
  ## chooser → debug → security → xdmcp → InitialSetupEnable). Within
  ## each section, key order is hand-authored. A trailing newline is
  ## guaranteed for POSIX-clean shell behaviour.
  ##
  ## See spec NDE-G1 §"Fix scope" for the worked example. Spec
  ## fragment:
  ##
  ##   daemon:
  ##     WaylandEnable = "true"
  ##     AutomaticLoginEnable = $config.autoLogin
  ##     AutomaticLogin = config.autoLoginUser
  ##   chooser:
  ##     Multicast = "false"
  result = "# /etc/gdm3/custom.conf — generated by NDE-G1 native GNOME package.\n"
  result.add("# WARNING: regenerated on every system rebuild; manual edits will be lost.\n")
  result.add("# Source: " & NdeG1PackageName & " v" & NdeG1Version & "\n")
  result.add("# apt-jammy snapshot: " & cfg.aptSnapshot & "\n")
  result.add("\n")
  result.add("[daemon]\n")
  result.add("WaylandEnable=" & boolToIni(cfg.waylandSession) & "\n")
  result.add("AutomaticLoginEnable=" & boolToIni(cfg.autoLogin) & "\n")
  result.add("AutomaticLogin=" & cfg.autoLoginUser & "\n")
  result.add("\n")
  result.add("[chooser]\n")
  result.add("Multicast=false\n")
  result.add("\n")
  result.add("[debug]\n")
  result.add("Enable=false\n")
  result.add("\n")
  result.add("[security]\n")
  result.add("DisallowTCP=true\n")
  result.add("\n")
  result.add("[xdmcp]\n")
  result.add("Enable=false\n")
  result.add("\n")
  result.add("[InitialSetupEnable]\n")
  result.add("InitialSetupEnable=" & boolToIni(not cfg.disableInitialSetup) & "\n")

# ---------------------------------------------------------------------------
# Render the ld.so.conf.d managed-block content (NDE-G1 contribution).
# ---------------------------------------------------------------------------

proc renderLdConfBlockContent*(cfg: GnomeConfig): string =
  ## The block content between the NDE-spec-block sentinels. Lists the
  ## per-bundle store paths' ``usr/lib/x86_64-linux-gnu`` directories
  ## in deterministic order (bundles enumerated in the canonical order
  ## ``NdeG1Bundles``), preceded by a banner that records the resolved
  ## snapshot pin. The banner is what makes ``aptSnapshot`` propagate
  ## to the block content per the configurable-binding contract.
  result = "# NDE-G1: " & NdeG1PackageName & " libpaths contribution.\n"
  result.add("# apt-jammy snapshot: " & cfg.aptSnapshot & "\n")
  result.add("#\n")
  result.add("# Store lib dirs (one per bundle; activation step unions\n")
  result.add("# co-contributors per NDE-spec-block multi-contributor rules):\n")
  for bundle in NdeG1Bundles:
    let (bundleName, _) = bundle
    let h = bundleStubHash(cfg.aptSnapshot, bundleName)
    result.add("/opt/reproos-linux/store/" & h &
               "/usr/lib/x86_64-linux-gnu  # " & bundleName & "\n")

# ---------------------------------------------------------------------------
# Render the gdm display-manager systemd unit + the XDG session entry.
# ---------------------------------------------------------------------------

proc renderGdmService*(cfg: GnomeConfig): string =
  ## ``gdm.service`` content. Type=notify per upstream gdm conventions:
  ##
  ##   - Type=notify — gdm uses sd_notify(3) to signal ready; systemd
  ##     blocks dependent units until then.
  ##   - ExecStart=/usr/sbin/gdm3 — launches the display-manager
  ##     binary (Debian/Ubuntu package gdm3 ships at /usr/sbin/gdm3).
  ##   - After=systemd-user-sessions.service — gdm must come up only
  ##     after user-session activation infrastructure is alive.
  ##   - Requires=dbus.service — NDE0-D's system bus. gdm uses
  ##     accountsservice + logind via D-Bus.
  ##   - WantedBy=graphical.target — the activation layer plants the
  ##     .wants symlink so a graphical boot triggers gdm.
  ##
  ## The configurable ``cfg`` is recorded in a comment line so that
  ## v1's content has at least a documentary trail — but the unit
  ## content is identical across cfg variations (load-bearing for
  ## acceptance #10: gdmService stays cached when only gdmConfig
  ## configurables change).
  discard cfg  # explicitly unused — see docstring
  result = "# NDE-G1: gdm3 display-manager systemd unit.\n" &
           "[Unit]\n" &
           "Description=GNOME Display Manager\n" &
           "Documentation=man:gdm(1)\n" &
           "Conflicts=getty@tty1.service\n" &
           "After=systemd-user-sessions.service\n" &
           "After=getty@tty1.service\n" &
           "After=plymouth-quit.service\n" &
           "Requires=dbus.service\n" &
           "\n" &
           "[Service]\n" &
           "Type=notify\n" &
           "ExecStart=/usr/sbin/gdm3\n" &
           "Restart=always\n" &
           "IgnoreSIGPIPE=no\n" &
           "BusName=org.gnome.DisplayManager\n" &
           "\n" &
           "[Install]\n" &
           "WantedBy=graphical.target\n"

proc renderSessionDesktopEntry*(cfg: GnomeConfig): string =
  ## ``/etc/wayland-sessions/gnome.desktop`` content. XDG Desktop
  ## Entry Specification shape; display managers (gdm itself, plus
  ## sddm if installed alongside) read this directory to populate the
  ## session picker. ``X-GDM-SessionRegisters=true`` tells gdm the
  ## session registers itself with logind on startup (so gdm doesn't
  ## need to do that registration itself).
  ##
  ## v1's content is identical across cfg variations — the
  ## ``DesktopNames=GNOME`` line is the load-bearing identifier the
  ## activation layer uses to wire the session through. The cfg arg
  ## is taken for forward-compat with NDEM1's per-generation tagging.
  discard cfg  # explicitly unused — see docstring
  result = "[Desktop Entry]\n" &
           "Name=GNOME\n" &
           "Comment=This session logs you into GNOME\n" &
           "Exec=/usr/local/bin/gnome-session\n" &
           "TryExec=/usr/local/bin/gnome-session\n" &
           "Type=Application\n" &
           "DesktopNames=GNOME\n" &
           "X-GDM-SessionRegisters=true\n"

# ---------------------------------------------------------------------------
# Public materializer — emit every NDE-G1 output.
# ---------------------------------------------------------------------------

proc materializeGnome*(cfg: GnomeConfig): GnomeOutputs =
  ## Emit every NDE-G1 output. Each helper invocation is independent
  ## so the cache keys are per-output — see the docstring for
  ## ``GnomeOutputs`` for the full invalidation matrix.
  ##
  ## NB: ``gdm.service`` is planted at ``usr/lib/systemd/system/``
  ## (the cascade-G fix); it is NOT planted at ``lib/systemd/system/``.
  ## R9 systemd 257.9's default UnitPath dropped the legacy
  ## /lib/systemd/system entry, so anything planted there would be
  ## invisible at boot.

  result.gdmConfig = configFile(
    path = NdeG1GdmConfigPath,
    content = renderGdmConfig(cfg),
    storeRoot = cfg.storeRoot)

  result.ldConfBlock = managedBlock(
    path = NdeG1LdConfPath,
    scope = bsSystem,
    packageName = NdeG1PackageName,
    blockId = NdeG1LibpathsBlockId,
    content = renderLdConfBlockContent(cfg),
    priority = NdeG1LibpathsPriority,   # compositor sort key (=500)
    storeRoot = cfg.storeRoot)

  result.gdmService = configFile(
    path = NdeG1GdmServicePath,
    content = renderGdmService(cfg),
    storeRoot = cfg.storeRoot)

  result.sessionDesktopEntry = configFile(
    path = NdeG1SessionDesktopPath,
    content = renderSessionDesktopEntry(cfg),
    storeRoot = cfg.storeRoot)

# ---------------------------------------------------------------------------
# Convenience: list every output's store paths in a stable order.
# ---------------------------------------------------------------------------

proc storePaths*(outs: GnomeOutputs): seq[string] =
  ## Stable enumeration of every emitted store path. Sort discipline
  ## matches the spec'd activation order: gdmConfig first (the gdm
  ## daemon's INI configuration), then ldConfBlock (the link-path
  ## contribution the ldconfig oneshot reads), then gdmService (the
  ## systemd display-manager unit), then sessionDesktopEntry (the
  ## display-manager session-picker entry).
  result = @[
    outs.gdmConfig.storePath,
    outs.ldConfBlock.storePath,
    outs.gdmService.storePath,
    outs.sessionDesktopEntry.storePath]

proc sortedStorePaths*(outs: GnomeOutputs): seq[string] =
  ## Lexicographically-sorted variant for byte-cmp scenarios.
  result = storePaths(outs)
  result.sort(cmp[string])


# ===========================================================================
# From-source GNOME 47 runtime configuration mode (ReproOS native).
#
# Replaces the legacy apt-jammy stub bundle hashes with real from-source
# GNOME 47 runtime paths and declarative config emissions:
#   * /etc/gdm/custom.conf
#   * /usr/lib/systemd/system/gdm.service
#   * /usr/share/wayland-sessions/gnome.desktop
#   * /etc/pam.d/{gdm-password,gdm-autologin,gdm-launch-environment}
#   * /etc/dconf/profile/{user,gdm}
#   * /etc/dconf/db/local.d/00-reproos-gnome
#   * /etc/dconf/db/gdm.d/00-reproos-gdm
#   * /etc/ld.so.conf.d/00-reproos-linux.conf (real source install-mirror dirs)
#
# Preserves 100% backward compatibility with the v1 NDE-G1 API above.
# ===========================================================================

const
  NdeG1SourceVersion* = "47.0"

  NdeG1SourceGdmConfigPath* = "etc/gdm/custom.conf"
  NdeG1SourceGdmServicePath* = "usr/lib/systemd/system/gdm.service"
  NdeG1SourceSessionDesktopPath* = "usr/share/wayland-sessions/gnome.desktop"
  NdeG1SourcePamGdmPasswordPath* = "etc/pam.d/gdm-password"
  NdeG1SourcePamGdmAutologinPath* = "etc/pam.d/gdm-autologin"
  NdeG1SourcePamGdmLaunchEnvPath* = "etc/pam.d/gdm-launch-environment"
  NdeG1SourceDconfProfileUserPath* = "etc/dconf/profile/user"
  NdeG1SourceDconfProfileGdmPath* = "etc/dconf/profile/gdm"
  NdeG1SourceDconfDefaultsPath* = "etc/dconf/db/local.d/00-reproos-gnome"
  NdeG1SourceDconfGdmDefaultsPath* = "etc/dconf/db/gdm.d/00-reproos-gdm"

  DefaultSourceRecipesRoot* = "/opt/repro/reprobuild-packages/packages/source"

  DefaultReproosWallpaperUri* =
    "file:///usr/share/backgrounds/reproos/reproos-default.svg"
  DefaultReproosWallpaperUriDark* =
    "file:///usr/share/backgrounds/reproos/reproos-default-dark.svg"
  DefaultReproosGtkTheme* = "Adwaita"
  DefaultReproosIconTheme* = "Adwaita"
  DefaultReproosColorScheme* = "prefer-dark"

  DefaultReproosFavoriteApps* = @[
    "reproos-settings.desktop",
    "reproos-remix.desktop",
    "reproos-agent.desktop",
    "org.gnome.Console.desktop",
    "org.gnome.Nautilus.desktop",
  ]

  ## Ordered from-source GNOME 47 runtime packages whose install-mirror lib
  ## directories are contributed to ``/etc/ld.so.conf.d/00-reproos-linux.conf``.
  NdeG1SourceLibPackages* = [
    "mutter",
    "gdm",
    "gnome-shell",
    "gnome-session",
    "gnome-settings-daemon",
    "gnome-desktop",
    "gtk4",
    "libadwaita",
    "gjs",
    "mozjs128",
    "dconf",
    "graphene",
    "gcr",
    "colord",
    "accountsservice",
    "polkit",
    "at-spi2-core",
    "evolution-data-server",
    "vte",
    "pipewire",
    "wireplumber",
  ]

type
  GnomeRuntimeMode* = enum
    ## Selects whether GNOME config emissions target the legacy v1 apt-jammy
    ## contract (default, preserving all NDE-G1/NDEM1 v1 invariants) or real
    ## from-source GNOME 47 Wayland runtime paths.
    grmAptJammy = "apt-jammy"
    grmFromSource47 = "from-source-47"

  GnomeSourceConfig* = object
    ## Declarative configuration for real from-source GNOME 47 + GDM on Wayland.
    sourceRecipesRoot*: string
      ## In-guest root of from-source install mirrors
      ## (default ``/opt/repro/reprobuild-packages/packages/source``).
    autoLogin*: bool
      ## Optional GDM autologin for live/demo user (default ``false``).
    autoLoginUser*: string
      ## Account used when ``autoLogin`` is ``true`` (default ``"repro"``).
    waylandSession*: bool
      ## Enable Wayland sessions in GDM (default ``true``).
    disableInitialSetup*: bool
      ## Suppress gnome-initial-setup wizard on first login (default ``true``).
    disableUserList*: bool
      ## Whether GDM login screen hides the user list (default ``false``).
    wallpaperUri*: string
      ## Light-mode desktop background URI.
    wallpaperUriDark*: string
      ## Dark-mode desktop background URI.
    gtkTheme*: string
      ## Default GTK theme name.
    iconTheme*: string
      ## Default icon theme name.
    colorScheme*: string
      ## GNOME interface color-scheme (e.g. ``"prefer-dark"`` / ``"default"``).
    favoriteApps*: seq[string]
      ## Pinned dock / dash desktop IDs for ``org.gnome.shell.favorite-apps``.
    gdmExecPath*: string
      ## Executable launched by ``gdm.service`` (default ``"/usr/bin/gdm"``).
    sessionExecPath*: string
      ## Session binary in ``gnome.desktop`` (default ``"/usr/bin/gnome-session"``).
    shellTryExecPath*: string
      ## Compositor/shell TryExec in ``gnome.desktop`` (default ``"/usr/bin/gnome-shell"``).
    storeRoot*: string
      ## Content-addressed store root for emitted files.

  GnomeSourceOutputs* = object
    ## Independent content-addressed ``ManagedFiles`` handles for every real
    ## from-source GNOME 47 runtime configuration output.
    gdmConfig*:               ManagedFiles
    ldConfBlock*:             ManagedFiles
    gdmService*:              ManagedFiles
    sessionDesktopEntry*:     ManagedFiles
    pamGdmPassword*:          ManagedFiles
    pamGdmAutologin*:         ManagedFiles
    pamGdmLaunchEnvironment*: ManagedFiles
    dconfProfileUser*:        ManagedFiles
    dconfProfileGdm*:         ManagedFiles
    dconfDefaults*:           ManagedFiles
    dconfGdmDefaults*:        ManagedFiles

proc defaultSourceConfig*(): GnomeSourceConfig =
  ## Canonical defaults for a real from-source GNOME 47 Wayland desktop.
  result = GnomeSourceConfig(
    sourceRecipesRoot:   DefaultSourceRecipesRoot,
    autoLogin:           false,
    autoLoginUser:       "repro",
    waylandSession:      true,
    disableInitialSetup: true,
    disableUserList:     false,
    wallpaperUri:        DefaultReproosWallpaperUri,
    wallpaperUriDark:    DefaultReproosWallpaperUriDark,
    gtkTheme:            DefaultReproosGtkTheme,
    iconTheme:           DefaultReproosIconTheme,
    colorScheme:         DefaultReproosColorScheme,
    favoriteApps:        DefaultReproosFavoriteApps,
    gdmExecPath:         "/usr/bin/gdm",
    sessionExecPath:     "/usr/bin/gnome-session",
    shellTryExecPath:    "/usr/bin/gnome-shell",
    storeRoot:           systemd_session.DefaultStoreRoot)

proc toSourceConfig*(cfg: GnomeConfig;
                     sourceRecipesRoot = DefaultSourceRecipesRoot;
                     disableUserList = false): GnomeSourceConfig =
  ## Lift a v1 ``GnomeConfig`` into a from-source ``GnomeSourceConfig`` while
  ## carrying forward ``autoLogin``, ``autoLoginUser``, ``waylandSession``,
  ## ``disableInitialSetup``, and ``storeRoot``.
  result = defaultSourceConfig()
  result.sourceRecipesRoot = sourceRecipesRoot
  result.autoLogin = cfg.autoLogin
  result.autoLoginUser = cfg.autoLoginUser
  result.waylandSession = cfg.waylandSession
  result.disableInitialSetup = cfg.disableInitialSetup
  result.disableUserList = disableUserList
  result.storeRoot = cfg.storeRoot

proc gvariantQuote(s: string): string =
  ## Single-quote a GVariant string literal for dconf keyfiles.
  let escaped = s.replace("\\", "\\\\").replace("'", "\\'")
  result = "'" & escaped & "'"

proc gvariantStringArray(items: seq[string]): string =
  var parts: seq[string] = @[]
  for item in items:
    parts.add(gvariantQuote(item))
  result = "[" & parts.join(", ") & "]"

proc renderSourceGdmConfig*(cfg: GnomeSourceConfig): string =
  ## Render ``/etc/gdm/custom.conf`` for from-source GDM 47 on Wayland.
  result = "# /etc/gdm/custom.conf — generated by ReproOS GNOME 47 source module.\n"
  result.add("# Source: " & NdeG1PackageName & " v" & NdeG1SourceVersion & " (from-source)\n")
  result.add("\n")
  result.add("[daemon]\n")
  result.add("WaylandEnable=" & boolToIni(cfg.waylandSession) & "\n")
  result.add("AutomaticLoginEnable=" & boolToIni(cfg.autoLogin) & "\n")
  if cfg.autoLogin and cfg.autoLoginUser.len > 0:
    result.add("AutomaticLogin=" & cfg.autoLoginUser & "\n")
  result.add("InitialSetupEnable=" & boolToIni(not cfg.disableInitialSetup) & "\n")
  result.add("\n")
  result.add("[security]\n")
  result.add("DisallowTCP=true\n")
  result.add("\n")
  result.add("[xdmcp]\n")
  result.add("Enable=false\n")
  result.add("\n")
  result.add("[chooser]\n")
  result.add("Multicast=false\n")
  result.add("\n")
  result.add("[debug]\n")
  result.add("Enable=false\n")

proc renderSourceGdmService*(cfg: GnomeSourceConfig): string =
  ## Render ``/usr/lib/systemd/system/gdm.service`` for from-source GDM 47.
  ## Ordered after ``dbus.service`` and ``systemd-user-sessions.service`` with
  ## ``Alias=display-manager.service`` and ``WantedBy=graphical.target``.
  let execPath =
    if cfg.gdmExecPath.len > 0: cfg.gdmExecPath else: "/usr/bin/gdm"
  result = "# ReproOS from-source GNOME 47 display-manager systemd unit.\n"
  result.add("[Unit]\n")
  result.add("Description=GNOME Display Manager\n")
  result.add("Documentation=man:gdm(1)\n")
  result.add("Conflicts=getty@tty1.service\n")
  result.add("After=dbus.service systemd-user-sessions.service getty@tty1.service plymouth-quit.service\n")
  result.add("Requires=dbus.service\n")
  result.add("\n")
  result.add("[Service]\n")
  result.add("Type=dbus\n")
  result.add("BusName=org.gnome.DisplayManager\n")
  result.add("ExecStart=" & execPath & "\n")
  result.add("Restart=always\n")
  result.add("RestartSec=1s\n")
  result.add("IgnoreSIGPIPE=no\n")
  result.add("Environment=LANG=C.UTF-8\n")
  result.add("\n")
  result.add("[Install]\n")
  result.add("Alias=display-manager.service\n")
  result.add("WantedBy=graphical.target\n")

proc renderSourceSessionDesktopEntry*(cfg: GnomeSourceConfig): string =
  ## Render ``/usr/share/wayland-sessions/gnome.desktop`` pointing to the real
  ## from-source ``gnome-session`` / ``gnome-shell`` binaries.
  let sessionExec =
    if cfg.sessionExecPath.len > 0: cfg.sessionExecPath
    else: "/usr/bin/gnome-session"
  let shellTryExec =
    if cfg.shellTryExecPath.len > 0: cfg.shellTryExecPath
    else: "/usr/bin/gnome-shell"
  result = "[Desktop Entry]\n"
  result.add("Name=GNOME\n")
  result.add("Comment=This session logs you into GNOME on Wayland\n")
  result.add("Exec=" & sessionExec & "\n")
  result.add("TryExec=" & shellTryExec & "\n")
  result.add("Type=Application\n")
  result.add("DesktopNames=GNOME\n")
  result.add("X-GDM-SessionRegisters=true\n")

proc renderSourcePamGdmPassword*(): string =
  ## Portable Linux-PAM policy for ``/etc/pam.d/gdm-password``.
  result = "#%PAM-1.0\n"
  result.add("auth       required    pam_env.so\n")
  result.add("auth       include     common-auth\n")
  result.add("account    required    pam_nologin.so\n")
  result.add("account    include     common-account\n")
  result.add("password   include     common-password\n")
  result.add("session    required    pam_loginuid.so\n")
  result.add("session    optional    pam_keyinit.so force revoke\n")
  result.add("session    include     common-session\n")
  result.add("session    optional    pam_systemd.so\n")
  result.add("session    optional    pam_env.so\n")

proc renderSourcePamGdmAutologin*(): string =
  ## Portable Linux-PAM policy for ``/etc/pam.d/gdm-autologin``.
  result = "#%PAM-1.0\n"
  result.add("auth       required    pam_env.so\n")
  result.add("auth       required    pam_permit.so\n")
  result.add("account    required    pam_nologin.so\n")
  result.add("account    include     common-account\n")
  result.add("password   required    pam_deny.so\n")
  result.add("session    required    pam_loginuid.so\n")
  result.add("session    optional    pam_keyinit.so force revoke\n")
  result.add("session    include     common-session\n")
  result.add("session    optional    pam_systemd.so\n")
  result.add("session    optional    pam_env.so\n")

proc renderSourcePamGdmLaunchEnvironment*(): string =
  ## Portable Linux-PAM policy for ``/etc/pam.d/gdm-launch-environment``.
  result = "#%PAM-1.0\n"
  result.add("auth       required    pam_env.so\n")
  result.add("auth       required    pam_permit.so\n")
  result.add("account    required    pam_permit.so\n")
  result.add("password   required    pam_deny.so\n")
  result.add("session    optional    pam_keyinit.so force revoke\n")
  result.add("session    include     common-session\n")
  result.add("session    optional    pam_systemd.so\n")
  result.add("session    optional    pam_env.so\n")

proc renderSourceDconfProfileUser*(): string =
  ## Render ``/etc/dconf/profile/user`` so GNOME reads system defaults from
  ## ``/etc/dconf/db/local``.
  result = "user-db:user\n"
  result.add("system-db:local\n")

proc renderSourceDconfProfileGdm*(): string =
  ## Render ``/etc/dconf/profile/gdm`` so GDM greeter reads system overrides
  ## from ``/etc/dconf/db/gdm``.
  result = "user-db:user\n"
  result.add("system-db:gdm\n")
  result.add("file-db:/usr/share/gdm/greeter-dconf-defaults\n")

proc renderSourceDconfDefaults*(cfg: GnomeSourceConfig): string =
  ## Render ``/etc/dconf/db/local.d/00-reproos-gnome`` configuring ReproOS
  ## wallpaper/theme, pinned ``favorite-apps``, and ``disable-user-list``.
  result = "# /etc/dconf/db/local.d/00-reproos-gnome — ReproOS GNOME 47 defaults.\n"
  result.add("\n")
  result.add("[org/gnome/desktop/background]\n")
  result.add("picture-uri=" & gvariantQuote(cfg.wallpaperUri) & "\n")
  result.add("picture-uri-dark=" & gvariantQuote(cfg.wallpaperUriDark) & "\n")
  result.add("picture-options='zoom'\n")
  result.add("\n")
  result.add("[org/gnome/desktop/interface]\n")
  result.add("gtk-theme=" & gvariantQuote(cfg.gtkTheme) & "\n")
  result.add("icon-theme=" & gvariantQuote(cfg.iconTheme) & "\n")
  result.add("color-scheme=" & gvariantQuote(cfg.colorScheme) & "\n")
  result.add("\n")
  result.add("[org/gnome/shell]\n")
  result.add("favorite-apps=" & gvariantStringArray(cfg.favoriteApps) & "\n")
  result.add("welcome-dialog-last-shown-version=" &
             gvariantQuote(NdeG1SourceVersion) & "\n")
  result.add("\n")
  result.add("[org/gnome/login-screen]\n")
  result.add("disable-user-list=" & boolToIni(cfg.disableUserList) & "\n")

proc renderSourceDconfGdmDefaults*(cfg: GnomeSourceConfig): string =
  ## Render ``/etc/dconf/db/gdm.d/00-reproos-gdm`` for the GDM greeter.
  result = "# /etc/dconf/db/gdm.d/00-reproos-gdm — ReproOS GDM greeter defaults.\n"
  result.add("\n")
  result.add("[org/gnome/login-screen]\n")
  result.add("disable-user-list=" & boolToIni(cfg.disableUserList) & "\n")
  result.add("enable-password-authentication=true\n")

proc renderSourceLdConfBlockContent*(cfg: GnomeSourceConfig): string =
  ## Render the real from-source GNOME 47 ``/etc/ld.so.conf.d/`` managedBlock
  ## content. Lists the real install-mirror library paths for every GNOME 47
  ## source package (including ``mutter-15`` private libraries) rather than
  ## legacy apt-jammy stub hashes.
  let root =
    if cfg.sourceRecipesRoot.len > 0: cfg.sourceRecipesRoot.strip(leading = false, chars = {'/'})
    else: DefaultSourceRecipesRoot
  result = "# NDE-G1 (from-source GNOME " & NdeG1SourceVersion & "): " &
           NdeG1PackageName & " libpaths contribution.\n"
  result.add("# source-recipes-root: " & root & "\n")
  for pkg in NdeG1SourceLibPackages:
    let libDir = root & "/" & pkg & "/.repro/output/install/usr/lib"
    result.add(libDir & "\n")
    if pkg == "mutter":
      result.add(libDir & "/mutter-15\n")
    elif pkg == "gnome-shell":
      result.add(libDir & "/gnome-shell\n")

proc materializeSourceGnome*(cfg: GnomeSourceConfig): GnomeSourceOutputs =
  ## Emit every real from-source GNOME 47 runtime configuration file into its
  ## own content-addressed store path.
  result.gdmConfig = configFile(
    path = NdeG1SourceGdmConfigPath,
    content = renderSourceGdmConfig(cfg),
    storeRoot = cfg.storeRoot)

  result.ldConfBlock = managedBlock(
    path = NdeG1LdConfPath,
    scope = bsSystem,
    packageName = NdeG1PackageName,
    blockId = NdeG1LibpathsBlockId,
    content = renderSourceLdConfBlockContent(cfg),
    priority = NdeG1LibpathsPriority,
    storeRoot = cfg.storeRoot)

  result.gdmService = configFile(
    path = NdeG1SourceGdmServicePath,
    content = renderSourceGdmService(cfg),
    storeRoot = cfg.storeRoot)

  result.sessionDesktopEntry = configFile(
    path = NdeG1SourceSessionDesktopPath,
    content = renderSourceSessionDesktopEntry(cfg),
    storeRoot = cfg.storeRoot)

  result.pamGdmPassword = configFile(
    path = NdeG1SourcePamGdmPasswordPath,
    content = renderSourcePamGdmPassword(),
    storeRoot = cfg.storeRoot)

  result.pamGdmAutologin = configFile(
    path = NdeG1SourcePamGdmAutologinPath,
    content = renderSourcePamGdmAutologin(),
    storeRoot = cfg.storeRoot)

  result.pamGdmLaunchEnvironment = configFile(
    path = NdeG1SourcePamGdmLaunchEnvPath,
    content = renderSourcePamGdmLaunchEnvironment(),
    storeRoot = cfg.storeRoot)

  result.dconfProfileUser = configFile(
    path = NdeG1SourceDconfProfileUserPath,
    content = renderSourceDconfProfileUser(),
    storeRoot = cfg.storeRoot)

  result.dconfProfileGdm = configFile(
    path = NdeG1SourceDconfProfileGdmPath,
    content = renderSourceDconfProfileGdm(),
    storeRoot = cfg.storeRoot)

  result.dconfDefaults = configFile(
    path = NdeG1SourceDconfDefaultsPath,
    content = renderSourceDconfDefaults(cfg),
    storeRoot = cfg.storeRoot)

  result.dconfGdmDefaults = configFile(
    path = NdeG1SourceDconfGdmDefaultsPath,
    content = renderSourceDconfGdmDefaults(cfg),
    storeRoot = cfg.storeRoot)

proc storePaths*(outs: GnomeSourceOutputs): seq[string] =
  ## Stable enumeration of every emitted from-source GNOME 47 store path.
  result = @[
    outs.gdmConfig.storePath,
    outs.ldConfBlock.storePath,
    outs.gdmService.storePath,
    outs.sessionDesktopEntry.storePath,
    outs.pamGdmPassword.storePath,
    outs.pamGdmAutologin.storePath,
    outs.pamGdmLaunchEnvironment.storePath,
    outs.dconfProfileUser.storePath,
    outs.dconfProfileGdm.storePath,
    outs.dconfDefaults.storePath,
    outs.dconfGdmDefaults.storePath]

proc sortedStorePaths*(outs: GnomeSourceOutputs): seq[string] =
  ## Lexicographically-sorted variant for byte-comparison tests.
  result = storePaths(outs)
  result.sort(cmp[string])
