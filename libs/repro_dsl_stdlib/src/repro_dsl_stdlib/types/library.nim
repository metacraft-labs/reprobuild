## DSL-port M9.R.2b — typed ``Library`` value layer.
##
## The stdlib's Layer-1 high-level constructors (``c_library`` /
## ``nim_library`` / multi-artifact ``meson_package.library(name)`` /
## etc.) and Layer-2 operation overloads (``link(kind = lokShared)``)
## return ``Library`` values. The package macro currently still injects
## ``DslArtifact`` placeholders for ``library <name>:`` declarations
## (M9.R.5 / a follow-up will move the slot type itself onto ``Library``
## via the package macro); for now recipe authors capture the
## constructor return value into a local ``let`` binding and the
## auto-lift mechanism reads the ``api:`` metadata via the explicit
## ``into = "<n>"`` parameter (see the per-constructor signatures).
##
## See [[file:Reprobuild-Standard-Library.md][Reprobuild-Standard-Library]]
## §"Typed-value layer" for the catalogue + the per-field contract.

import repro_project_dsl

type
  Library* = object
    ## DSL-port M9.R.2b typed-value layer record. Returned by the
    ## Layer-1 high-level constructors (``c_library``, ``nim_library``,
    ## ``MesonPackageResult.library``, ...) and the Layer-2 ``link``
    ## overload when the link target is a library.
    api*: LibraryApi
      ## Auto-lifted ``library <name>: api:`` block contents (M9.R.3
      ## landed the ``api:`` block; the constructor populates this slot
      ## by calling ``registeredLibraryApi(activePackageName,
      ## into)``). Empty (with ``declared == false``) when the
      ## surrounding library declaration has no ``api:`` block.
    install*: BuildActionDef
      ## The producing ``BuildEdge`` — typically a link or install
      ## edge whose ``call.subcommand`` is the per-compiler ``link``
      ## or ``install`` call.
    soname*: string
      ## Lifted from ``api.soname`` at construction time so consumers
      ## don't have to reach through ``api``. This is the BASE name
      ## (``foo``), not the full SONAME, which ``sharedLibrarySoname``
      ## derives from it and ``sover``. Empty when the ``api:`` block
      ## did not declare ``soname``.
    sover*: string
      ## Lifted from ``api.sover``. Empty when omitted from ``api:``.
    linkKind*: LibraryLinkKind
      ## Lifted from ``api.linkKind``. ``llkUnset`` when the ``api:``
      ## block omitted ``linkKind`` (or declared no ``api:`` block).
    linkTimeName*: BuildActionDef
      ## The edge that writes the link-time name ``lib<base>.so`` as a
      ## symlink to the file named by the SONAME, so ``-l<base>`` still
      ## resolves at link time. Default (empty ``id``) when the SONAME
      ## already is ``lib<base>.so`` or the library is not a shared ELF
      ## object -- there is then no second name to write.
    staticArchive*: BuildActionDef
      ## The edge that writes the static archive ``lib/lib<base>.a`` beside
      ## the shared library, when the ``api:`` block declares
      ## ``linkKind both``: a second edge over the same compile edges,
      ## while ``install`` is the shared library, the variant ``-l<base>``
      ## resolves to when both are present. The archive edge is anonymous:
      ## the implicit target name ``lib<base>`` stays with ``install``.
      ## Under a native clang it is not a registered edge yet (its ``id``
      ## is empty), so no archive is written.
      ## Default (empty ``id``) for any other ``linkKind``: under
      ## ``static`` the archive is ``install``.
    installPrefix*: string
      ## Relative path within the install destdir (e.g.
      ## ``"usr/lib"``). Empty when the producing edge is not a
      ## destdir-staged install action. It names where a staged install
      ## puts the library, not a directory any edge of this build writes,
      ## so a link never searches it.
    linkDir*: string
      ## The directory the library is written in by this build: the
      ## directory of ``install.outputs[0]``, where ``linkTimeName`` writes
      ## the link-time symlink too (``lib``, or ``lib@<triple>`` under a
      ## zig target). Every per-compiler link with this library in its
      ## ``deps`` passes it as ``-L``, so the ``-l`` names its ``api.links``
      ## declares find the file there (on an ELF target, where the file or
      ## its link-time symlink is ``lib<soname>.so``)
      ## (Reprobuild-Standard-Library.md, "Typed-value layer",
      ## ``LinkOptions``). Only ``c_library`` and ``nim_library`` set it;
      ## it is empty for every other ``Library`` (the meson, cmake and
      ## autotools slices), and a link then adds no ``-L`` for it.

proc sharedLibrarySoname*(soname, sover: string): string =
  ## The full ELF SONAME of a shared library whose ``api:`` block
  ## declares base name ``soname`` and SOVERSION ``sover``:
  ## ``lib<soname>.so``, plus ``.<sover>`` when ``sover`` is non-empty.
  ##
  ## A consumer linked against the library records this string as its
  ## ``DT_NEEDED`` and the dynamic loader opens a file of exactly this
  ## name, so the library is written under it and ``lib<soname>.so`` is
  ## only a link-time symlink (C-Cpp.md §"Mode A — Fine-grained build
  ## graph (primary)"; https://tldp.org/HOWTO/Program-Library-HOWTO/shared-libraries.html).
  result = "lib" & soname & ".so"
  if sover.len > 0:
    result.add("." & sover)

proc linkPrerequisites*(deps: openArray[Library]): seq[BuildActionDef] =
  ## The edges a link that names ``deps`` must run after: each library's
  ## producing ``install`` edge and, when it has one, its ``linkTimeName``
  ## edge. For a versioned SONAME the name ``-l`` looks for at link time is
  ## the symlink ``linkTimeName`` writes, not the file ``install`` writes,
  ## so ordering after only one of them still lets the link start before
  ## that name exists. Every link that passes ``-l`` for its deps (gcc,
  ## clang, ``zig cc``; not the ``zig ar`` archive path, which takes no
  ## deps) passes these as ``after``, so the ordering no longer depends on
  ## something else happening to schedule the library first. A default
  ## edge (empty ``id``) is skipped. Ordering is all this gives: the
  ## directory ``-L`` searches is ``linkDir``, which each link adds itself.
  for dep in deps:
    if dep.install.id.len > 0:
      result.add(dep.install)
    if dep.linkTimeName.id.len > 0:
      result.add(dep.linkTimeName)

proc newLibrary*(install: BuildActionDef;
                 api: LibraryApi = LibraryApi(declared: false);
                 installPrefix = ""): Library =
  ## Convenience constructor — populates the scalar lift-out fields
  ## from ``api`` so callers don't have to restate them.
  Library(
    api: api,
    install: install,
    soname: api.soname,
    sover: api.sover,
    linkKind: api.linkKind,
    installPrefix: installPrefix)
