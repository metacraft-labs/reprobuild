## Two executables of one package may share a basename, as a test build
## ``build/test-bin/ct`` beside the shipped ``build/bin/ct`` does. The
## basename rule names both edges ``ct``, and two edges of one package may
## not share an implicit name, so the second one raises "duplicate implicit
## target name 'ct'". Emitted inside ``withoutImplicitTargetNames`` the
## second edge is anonymous: both are built, and ``ct`` still selects the
## first.
##
## Nothing is mocked: each case makes real typed ``nim.c`` calls inside a
## ``build:`` frame and reads the action and target-export registries. The
## first case is the control: without the block the same two calls collide.

import std/[os, sequtils, strutils, unittest]

import repro_project_dsl
import repro_dsl_stdlib/packages/nim as nim_module

const
  Recipe = "executableVariantFixture"
  Shipped = "build/bin/ct"
  Variant = "build/test-bin/ct"

proc inBuild(body: proc()) =
  ## One ``build:`` frame for ``Recipe``, with empty registries. The recipe
  ## package owns the implicit names, as in a real build.
  resetBuildActionRegistry()
  resetBuildTargetRegistry()
  resetTargetExportRegistry()
  setCurrentOwningPackageOverride(Recipe)
  let state = beginBuildBlock(Recipe)
  try: body()
  finally:
    endBuildBlock(state)
    clearCurrentOwningPackageOverride()
    resetBuildTargetRegistry()

proc compileTo(output: string): BuildActionDef =
  ## Each compile gets a nimcache of its own: two edges must not share one,
  ## and the default would come from the basename they have in common.
  nim.c(source = "src/ct.nim", output = output,
        nimcache = "build/nimcache" / output)

proc exportsOf(name: string): seq[string] =
  ## The actions the target name ``name`` selects.
  registeredTargetExports().entries.filterIt(it.name == name).mapIt(
    it.actionId)

proc registered(id: string): BuildActionDef =
  ## The registered edge ``id``; a default edge when there is none.
  for action in registeredBuildActions():
    if action.id == id: return action

suite "an executable variant beside its namesake":

  test "control: without the block the two edges collide":
    inBuild(proc() =
      discard compileTo(Shipped)
      var message = ""
      try: discard compileTo(Variant)
      except ValueError as e: message = e.msg
      checkpoint("message: " & message)
      check message.startsWith("duplicate implicit target name 'ct' " &
        "within package '" & Recipe & "'"))

  test "inside the block the variant is a registered, anonymous edge":
    inBuild(proc() =
      let shipped = compileTo(Shipped)
      var variant: BuildActionDef
      withoutImplicitTargetNames:
        variant = compileTo(Variant)
      check variant.id != shipped.id
      check Shipped in registered(shipped.id).outputs
      check Variant in registered(variant.id).outputs
      check registered(shipped.id).targetNames == @["ct"]
      check registered(variant.id).targetNames.len == 0
      check exportsOf("ct") == @[shipped.id]
      check registeredTargetExports().entries.allIt(
        it.actionId != variant.id))

  test "the order of the two edges does not matter":
    inBuild(proc() =
      withoutImplicitTargetNames:
        discard compileTo(Variant)
      let shipped = compileTo(Shipped)
      check exportsOf("ct") == @[shipped.id])

  test "the anonymous edge can be named explicitly":
    inBuild(proc() =
      discard compileTo(Shipped)
      var variant: BuildActionDef
      withoutImplicitTargetNames:
        variant = compileTo(Variant)
      # The provider exports the declared targets once the body has run.
      registerExplicitTargetExport(target("ct-test-build", variant), Recipe)
      check exportsOf("ct-test-build") == @[variant.id])

  test "blocks nest, and one left by an exception still ends":
    inBuild(proc() =
      withoutImplicitTargetNames:
        withoutImplicitTargetNames:
          discard compileTo("build/inner/a")
        # The inner block's end must not end the outer one.
        discard compileTo("build/outer/b")
      expect IOError:
        withoutImplicitTargetNames:
          raise newException(IOError, "left early")
      let named = compileTo("build/bin/c")
      check exportsOf("a").len == 0
      check exportsOf("b").len == 0
      check exportsOf("c") == @[named.id])
