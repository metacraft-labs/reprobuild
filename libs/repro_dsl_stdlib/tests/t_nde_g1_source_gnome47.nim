## From-source GNOME 47 configuration module & NDEM1 integration unit tests.
##
## Verifies the real from-source GNOME 47 runtime emissions added to
## ``desktop_environments/gnome.nim`` and ``system/reproos_desktop.nim``:
##   * /etc/gdm/custom.conf (Wayland + optional autologin + cache isolation)
##   * /usr/lib/systemd/system/gdm.service (After=dbus/user-sessions + Alias)
##   * /usr/share/wayland-sessions/gnome.desktop (gnome-session / gnome-shell)
##   * /etc/pam.d/{gdm-password,gdm-autologin,gdm-launch-environment}
##   * /etc/dconf/profile/{user,gdm} & /etc/dconf/db/{local.d/00-reproos-gnome,gdm.d/00-reproos-gdm}
##   * Real source install-mirror paths in /etc/ld.so.conf.d/00-reproos-linux.conf
##   * NDEM1 generation-switch determinism with grmFromSource47

import std/[os, strutils, tempfiles, unittest]

import repro_dsl_stdlib/packages/desktop_environments/gnome
import repro_dsl_stdlib/packages/system/reproos_desktop
import repro_dsl_stdlib/packages/de_foundation/systemd_session

proc readStoreFile(handle: ManagedFiles): string =
  let p = handle.storePath / handle.relPath
  check fileExists(p)
  result = readFile(p)

proc sourceConfigWithRoot(storeRoot: string): GnomeSourceConfig =
  result = defaultSourceConfig()
  result.storeRoot = storeRoot

suite "From-source GNOME 47 configuration module":

  test "emits /etc/gdm/custom.conf with Wayland enabled and optional autologin":
    let root = createTempDir("gnome47_gdm_cfg_", "")
    defer: removeDir(root)

    var cfgInteractive = sourceConfigWithRoot(root)
    cfgInteractive.autoLogin = false
    let outsInteractive = materializeSourceGnome(cfgInteractive)
    check outsInteractive.gdmConfig.relPath == "etc/gdm/custom.conf"
    let interactiveText = readStoreFile(outsInteractive.gdmConfig)
    check "WaylandEnable=true" in interactiveText
    check "AutomaticLoginEnable=false" in interactiveText
    check "AutomaticLogin=" notin interactiveText
    check "InitialSetupEnable=false" in interactiveText

    var cfgAuto = sourceConfigWithRoot(root)
    cfgAuto.autoLogin = true
    cfgAuto.autoLoginUser = "demo"
    let outsAuto = materializeSourceGnome(cfgAuto)
    let autoText = readStoreFile(outsAuto.gdmConfig)
    check "WaylandEnable=true" in autoText
    check "AutomaticLoginEnable=true" in autoText
    check "AutomaticLogin=demo" in autoText

    # Cache-key isolation: toggling autologin re-keys ONLY gdmConfig.
    check outsInteractive.gdmConfig.storePath != outsAuto.gdmConfig.storePath
    check outsInteractive.ldConfBlock.storePath == outsAuto.ldConfBlock.storePath
    check outsInteractive.gdmService.storePath == outsAuto.gdmService.storePath
    check outsInteractive.sessionDesktopEntry.storePath == outsAuto.sessionDesktopEntry.storePath
    check outsInteractive.pamGdmPassword.storePath == outsAuto.pamGdmPassword.storePath
    check outsInteractive.pamGdmAutologin.storePath == outsAuto.pamGdmAutologin.storePath
    check outsInteractive.pamGdmLaunchEnvironment.storePath == outsAuto.pamGdmLaunchEnvironment.storePath
    check outsInteractive.dconfProfileUser.storePath == outsAuto.dconfProfileUser.storePath
    check outsInteractive.dconfProfileGdm.storePath == outsAuto.dconfProfileGdm.storePath
    check outsInteractive.dconfDefaults.storePath == outsAuto.dconfDefaults.storePath
    check outsInteractive.dconfGdmDefaults.storePath == outsAuto.dconfGdmDefaults.storePath

  test "emits /usr/lib/systemd/system/gdm.service with ordering and Alias":
    let root = createTempDir("gnome47_gdm_svc_", "")
    defer: removeDir(root)

    let outs = materializeSourceGnome(sourceConfigWithRoot(root))
    check outs.gdmService.relPath == "usr/lib/systemd/system/gdm.service"
    check not dirExists(outs.gdmService.storePath / "lib/systemd/system")
    let unitText = readStoreFile(outs.gdmService)
    check "After=dbus.service systemd-user-sessions.service" in unitText
    check "Requires=dbus.service" in unitText
    check "ExecStart=/usr/bin/gdm" in unitText
    check "Alias=display-manager.service" in unitText
    check "WantedBy=graphical.target" in unitText

  test "emits /usr/share/wayland-sessions/gnome.desktop for real gnome-session":
    let root = createTempDir("gnome47_session_", "")
    defer: removeDir(root)

    let outs = materializeSourceGnome(sourceConfigWithRoot(root))
    check outs.sessionDesktopEntry.relPath == "usr/share/wayland-sessions/gnome.desktop"
    let desktopText = readStoreFile(outs.sessionDesktopEntry)
    check "Name=GNOME" in desktopText
    check "Exec=/usr/bin/gnome-session" in desktopText
    check "TryExec=/usr/bin/gnome-shell" in desktopText
    check "DesktopNames=GNOME" in desktopText
    check "X-GDM-SessionRegisters=true" in desktopText

  test "emits portable Linux-PAM stacks for GDM":
    let root = createTempDir("gnome47_pam_", "")
    defer: removeDir(root)

    let outs = materializeSourceGnome(sourceConfigWithRoot(root))
    check outs.pamGdmPassword.relPath == "etc/pam.d/gdm-password"
    check outs.pamGdmAutologin.relPath == "etc/pam.d/gdm-autologin"
    check outs.pamGdmLaunchEnvironment.relPath == "etc/pam.d/gdm-launch-environment"

    let pamPass = readStoreFile(outs.pamGdmPassword)
    let pamAuto = readStoreFile(outs.pamGdmAutologin)
    let pamLaunch = readStoreFile(outs.pamGdmLaunchEnvironment)

    for pamText in [pamPass, pamAuto, pamLaunch]:
      check "#%PAM-1.0" in pamText
      check "@include" notin pamText
      check "pam_systemd.so" in pamText
    check "common-auth" in pamPass
    check "pam_permit.so" in pamAuto
    check "pam_permit.so" in pamLaunch

  test "emits dconf profiles and ReproOS defaults with pinned favorite-apps and disable-user-list=false":
    let root = createTempDir("gnome47_dconf_", "")
    defer: removeDir(root)

    let outs = materializeSourceGnome(sourceConfigWithRoot(root))
    check outs.dconfProfileUser.relPath == "etc/dconf/profile/user"
    check outs.dconfProfileGdm.relPath == "etc/dconf/profile/gdm"
    check outs.dconfDefaults.relPath == "etc/dconf/db/local.d/00-reproos-gnome"
    check outs.dconfGdmDefaults.relPath == "etc/dconf/db/gdm.d/00-reproos-gdm"

    let userProfile = readStoreFile(outs.dconfProfileUser)
    check "user-db:user" in userProfile
    check "system-db:local" in userProfile

    let gdmProfile = readStoreFile(outs.dconfProfileGdm)
    check "system-db:gdm" in gdmProfile

    let defaultsText = readStoreFile(outs.dconfDefaults)
    check "[org/gnome/desktop/background]" in defaultsText
    check "[org/gnome/desktop/interface]" in defaultsText
    check "[org/gnome/shell]" in defaultsText
    for appId in [
      "reproos-settings.desktop",
      "reproos-remix.desktop",
      "reproos-agent.desktop",
      "org.gnome.Console.desktop",
      "org.gnome.Nautilus.desktop",
    ]:
      check ("'" & appId & "'") in defaultsText
    check "disable-user-list=false" in defaultsText

    let gdmDefaultsText = readStoreFile(outs.dconfGdmDefaults)
    check "disable-user-list=false" in gdmDefaultsText

  test "emits real from-source install-mirror paths in ld.so.conf.d without jammy stubs":
    let root = createTempDir("gnome47_ldconf_", "")
    defer: removeDir(root)

    let outs = materializeSourceGnome(sourceConfigWithRoot(root))
    let ldText = readStoreFile(outs.ldConfBlock)
    check "# >>> repro:system:gnome:libpaths >>>" in ldText
    check "# <<< repro:system:gnome:libpaths <<<" in ldText
    check "/opt/repro/reprobuild-packages/packages/source/mutter/.repro/output/install/usr/lib/mutter-15" in ldText
    check "/opt/repro/reprobuild-packages/packages/source/gnome-shell/.repro/output/install/usr/lib/gnome-shell" in ldText
    check "/opt/repro/reprobuild-packages/packages/source/gdm/.repro/output/install/usr/lib" in ldText
    check "/opt/reproos-linux/store/" notin ldText

  test "byte-determinism across two independent store roots":
    let rootA = createTempDir("gnome47_det_a_", "")
    let rootB = createTempDir("gnome47_det_b_", "")
    defer:
      removeDir(rootA)
      removeDir(rootB)

    let outsA = materializeSourceGnome(sourceConfigWithRoot(rootA))
    let outsB = materializeSourceGnome(sourceConfigWithRoot(rootB))
    let pathsA = storePaths(outsA)
    let pathsB = storePaths(outsB)
    check pathsA.len == 11
    check pathsB.len == 11
    for i in 0 ..< pathsA.len:
      check extractFilename(pathsA[i]) == extractFilename(pathsB[i])

suite "NDEM1 reproos-desktop with from-source GNOME 47":

  test "generation-switch determinism between Sway and from-source GNOME 47":
    let root = createTempDir("ndem1_source_gnome47_", "")
    defer: removeDir(root)

    var cfgGnome = defaultSourceReproosDesktopConfig()
    cfgGnome.storeRoot = root
    cfgGnome.desktopKind = @[dkSway, dkGnome]
    cfgGnome.activeAtBoot = dkGnome

    var cfgSway = cfgGnome
    cfgSway.activeAtBoot = dkSway

    let outsGnome1 = materializeReproosDesktop(cfgGnome)
    let outsGnome2 = materializeReproosDesktop(cfgGnome)
    let outsSway = materializeReproosDesktop(cfgSway)

    # Identical config -> identical generationId & storePaths.
    check outsGnome1.manifest.generationId == outsGnome2.manifest.generationId
    check outsGnome1.manifest.storePaths == outsGnome2.manifest.storePaths

    # Switching activeAtBoot Sway <-> GNOME changes generationId and ONLY DM symlink + GRUB entry.
    check outsGnome1.manifest.generationId != outsSway.manifest.generationId
    check outsGnome1.mergedLdConf.hashHex == outsSway.mergedLdConf.hashHex
    check readStoreFile(outsGnome1.displayManagerSymlink).strip() ==
          "/usr/lib/systemd/system/gdm.service"
    check readStoreFile(outsSway.displayManagerSymlink).strip() ==
          "/usr/lib/systemd/system/sway-session.service"

    # Merged ld.so.conf uses real source paths (no jammy stubs) in priority order.
    let merged = readStoreFile(outsGnome1.mergedLdConf)
    check "/opt/repro/reprobuild-packages/packages/source/mutter/.repro/output/install/usr/lib/mutter-15" in merged
    check merged.find("# >>> repro:system:graphics-stack:libpaths >>>") <
          merged.find("# >>> repro:system:gnome:libpaths >>>")
    check merged.find("# >>> repro:system:gnome:libpaths >>>") <
          merged.find("# >>> repro:system:sway:libpaths >>>")

    # Source GNOME mode produces distinct generationId and larger closure than legacy apt-jammy mode.
    var cfgLegacy = defaultReproosDesktopConfig()
    cfgLegacy.storeRoot = root
    cfgLegacy.desktopKind = @[dkSway, dkGnome]
    cfgLegacy.activeAtBoot = dkGnome
    let outsLegacy = materializeReproosDesktop(cfgLegacy)
    check outsGnome1.manifest.generationId != outsLegacy.manifest.generationId
    check outsGnome1.manifest.storePaths.len == outsLegacy.manifest.storePaths.len + 7
