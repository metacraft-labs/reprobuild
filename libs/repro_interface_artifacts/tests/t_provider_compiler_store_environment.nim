## The provider compile declares `NIX_STORE=/nix/store` because of the C
## compiler it selected, never because of the caller's `NIX_STORE`.
##
## WHY IT MATTERS. Nix's ld-wrapper turns every `-L<dir>` holding a library
## the link uses into `-rpath <dir>`, and skips only the directories inside
## `$NIX_STORE`. A provider linked by a Nix compiler without that variable
## (or with a value that does not cover `/nix/store`) gets host directories
## such as `/usr/lib` in its RPATH ahead of the Nix glibc, loads the host's
## `libc.so.6` under the Nix loader and crashes before `main`. So the
## provider-compile edge declares the variable by value
## (`providerCompileLaunchEnv`), and the declaration is part of the edge's
## environment key.
##
## THE PROPERTY. The declaration is a function of the selected compiler: a
## compiler that resolves (through symlinks, e.g. a profile's `bin/cc`) to a
## file under `/nix/store/<derivation>/` declares exactly
## `NIX_STORE=/nix/store`; any other compiler declares no `NIX_STORE` at all.
## The caller's `NIX_STORE` -- absent, empty, or naming some other directory
## -- changes neither the declaration nor the edge's environment key
## (`repro_build_engine.actionEnvironmentKeyText` over the declared
## environment and the edge's passthrough names). Only the existing
## `/nix/store` layout is in scope; `NIX_STORE_DIR` is held absent so it
## cannot mask the value under test.
##
## What used to happen: the membership test asked `nixStoreDir()`, which
## prefers the caller's `NIX_STORE`. With `NIX_STORE=/opt/other-store` the
## Nix compiler was judged to be outside the store and the declaration was
## dropped (so the inherited `/opt/other-store` reached the wrapper); with
## `NIX_STORE=/nix` it declared `NIX_STORE=/nix`; and a non-Nix compiler
## under a caller-chosen `NIX_STORE` got a fabricated store declaration.
##
## No mocks: the production helper with the real compiler selection
## (`$REPRO_BOOTSTRAP_CC`, a real C compiler of this host) and the real key
## rendering. The Nix cases need a C compiler that lives in `/nix/store`
## (the development shell's `cc`); a host without one skips them with the
## reason. The non-Nix control uses a compiler outside the store: the host's
## own `cc` where there is one, else an owned executable file, which the
## helper only names and never runs. The process environment is mutated and
## restored, so this binary runs on its own.

import std/[os, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_build_engine
import repro_test_support/reasoned_skip

const CanonicalStore = "/nix/store"

proc valuesOf(env: openArray[string]; name: string): seq[string] =
  for entry in env:
    if entry.startsWith(name & "="):
      result.add(entry[name.len + 1 .. ^1])

proc keyOf(env: openArray[string]): string =
  actionEnvironmentKeyText(env, @ProviderCompileEnvironmentPassthrough &
    @ProviderCompileIsolatedPassthrough)

proc resolved(path: string): string =
  try: expandFilename(path)
  except OSError: ""

proc nixStoreCompiler(): string =
  ## A real C compiler whose file lies under `/nix/store/<derivation>/`,
  ## named by the path the host selects it by (often a symlink), or "".
  for candidate in [getEnv("REPRO_BOOTSTRAP_CC"), getEnv("CC"), findExe("cc"),
                    findExe("gcc"), findExe("clang")]:
    if candidate.len > 0 and candidate.isAbsolute and
        resolved(candidate).startsWith(CanonicalStore & "/"):
      return candidate
  ""

proc hostNonNixCompiler(): string =
  for candidate in ["/usr/bin/cc", "/usr/bin/gcc", "/usr/bin/clang"]:
    let real = resolved(candidate)
    if real.len > 0 and not real.startsWith(CanonicalStore & "/"):
      return candidate
  ""

type ParentVariant = tuple[label: string; present: bool; value: string]

const NixCompilerVariants: array[5, ParentVariant] = [
  ("absent", false, ""),
  ("empty", true, ""),
  ("conflicting directory outside /nix/store", true, "/opt/other-store"),
  ("conflicting parent of /nix/store", true, "/nix"),
  ("conflicting sibling of /nix/store", true, "/nix/store-other"),
]

suite "the provider compile's NIX_STORE comes from its selected compiler":
  let saved = block:
    var s: seq[tuple[name, value: string; present: bool]]
    for name in ["NIX_STORE", "NIX_STORE_DIR", "REPRO_BOOTSTRAP_CC"]:
      s.add((name, getEnv(name), existsEnv(name)))
    s
  let scratch = createTempDir("repro-provider-store-env-", "")
  let home = scratch / "home"

  proc restore() =
    for item in saved:
      if item.present: putEnv(item.name, item.value)
      else: delEnv(item.name)

  proc launchEnvUnder(compiler: string; variant: ParentVariant): seq[string] =
    delEnv("NIX_STORE_DIR")
    putEnv("REPRO_BOOTSTRAP_CC", compiler)
    if variant.present: putEnv("NIX_STORE", variant.value)
    else: delEnv("NIX_STORE")
    providerCompileLaunchEnv(home)

  teardown:
    restore()

  test "a /nix/store compiler declares NIX_STORE=/nix/store whatever the caller's NIX_STORE":
    let cc = nixStoreCompiler()
    if cc.len == 0:
      skip("no C compiler under /nix/store on this host (outside a Nix " &
        "development shell): the Nix compiler cases need one")
    else:
      checkpoint "selected compiler: " & cc & " -> " & resolved(cc)
      let baseline = launchEnvUnder(cc, NixCompilerVariants[0])
      check valuesOf(baseline, "NIX_STORE") == @[CanonicalStore]
      for variant in NixCompilerVariants:
        let env = launchEnvUnder(cc, variant)
        checkpoint "parent NIX_STORE " & variant.label &
          (if variant.present: " (" & variant.value.escape & ")" else: "") &
          ": declared " & $valuesOf(env, "NIX_STORE")
        check valuesOf(env, "NIX_STORE") == @[CanonicalStore]
        let keyUnchanged = keyOf(env) == keyOf(baseline)
        check keyUnchanged

  test "a symlink outside the store that resolves into /nix/store selects the store too":
    let cc = nixStoreCompiler()
    if cc.len == 0:
      skip("no C compiler under /nix/store on this host (outside a Nix " &
        "development shell): the Nix compiler cases need one")
    else:
      let profileBin = scratch / "profile" / "bin"
      createDir(profileBin)
      let link = profileBin / "cc"
      createSymlink(resolved(cc), link)
      let baseline = launchEnvUnder(link, NixCompilerVariants[0])
      check valuesOf(baseline, "NIX_STORE") == @[CanonicalStore]
      for variant in NixCompilerVariants:
        let env = launchEnvUnder(link, variant)
        checkpoint "parent NIX_STORE " & variant.label &
          ": declared " & $valuesOf(env, "NIX_STORE")
        check valuesOf(env, "NIX_STORE") == @[CanonicalStore]
        let keyUnchanged = keyOf(env) == keyOf(baseline)
        check keyUnchanged

  test "a compiler outside /nix/store gets no store declaration, even one the caller's NIX_STORE covers":
    var cc = hostNonNixCompiler()
    if cc.len == 0:
      # Named, never run: the helper only resolves and declares paths.
      let toolDir = scratch / "host-tools" / "bin"
      createDir(toolDir)
      cc = toolDir / "cc"
      writeFile(cc, "")
      setFilePermissions(cc, {fpUserRead, fpUserWrite, fpUserExec})
    let real = resolved(cc)
    checkpoint "non-Nix compiler: " & cc & " -> " & real
    let covering = real.parentDir.parentDir
    let variants: seq[ParentVariant] = @NixCompilerVariants & @[
      ("covering the compiler's own directory", true, covering),
      ("covering the compiler's own directory, trailing slash", true,
        covering & "/")]
    let baseline = launchEnvUnder(cc, NixCompilerVariants[0])
    for variant in variants:
      let env = launchEnvUnder(cc, variant)
      checkpoint "parent NIX_STORE " & variant.label &
        (if variant.present: " (" & variant.value.escape & ")" else: "") &
        ": declared " & $valuesOf(env, "NIX_STORE")
      check valuesOf(env, "NIX_STORE").len == 0
      let keyUnchanged = keyOf(env) == keyOf(baseline)
      check keyUnchanged

  restore()
  removeDir(scratch)
