## ``npm`` — Node Package Manager, ships in the ``nodejs`` Nix package
## alongside ``node`` and ``npx``.
##
## Dispatched by the JS/TS convention (M16/M21) for:
##   * ``npm ci`` — M21 A1 deterministic dependency install when the
##     project ships ``package-lock.json``.
##   * ``npm install`` — M24 Mode B crude fallback when a bundler config
##     (vite / webpack / rollup / parcel / next / nuxt) drives the
##     build script.
##   * ``npm run build`` — M24 Mode B build dispatch.
##
## Listed in M29 (Provisioning catalog cleanup) so the JS/TS dispatch
## path has a closed-set catalog footprint matching the existing
## ``node`` + ``npx`` entries.
##
## ## Why the POSIX arms declare a script and a launcher
##
## In every POSIX Node tarball ``bin/npm`` is a relative SYMLINK to
## ``../lib/node_modules/npm/bin/npm-cli.js``, and tarball realization refuses
## a declared executable reached through a symlink
## (``executableInStorePath(..., rejectSymlinks = true)``). The arms used to
## declare ``bin/npm``, so provisioning downloaded the archive, verified its
## digest, extracted it and then refused with "extracted tarball lacks
## executable bin/npm" — about an archive that contains that entry — and
## `npm` resolved from the ambient PATH instead. (Restoring the declaration
## today refuses with "declares executable bin/npm, which is present but
## reached through a symlink"; naming the two cases apart landed with the
## sweep below.)
## Nothing caught it, because every catalog check read the recipe's TEXT; the
## catalog conformance sweep that now does is what found it
## (reprobuild-pm/issues/2026-09-24-no-conformance-check-runs-against-stdlib-tarball-arms.md).
##
## So the arms declare the CLI script itself and ask realize for the launcher
## pair npm's own installer would generate, exactly as the ``gemini-cli``
## vendor contribution does: ``executableAlias`` supplies the name and
## ``launcher = "node"`` the interpreter, so ``npm`` and ``npm.cmd`` are
## written into ``lib/node_modules/npm/bin/`` and that directory is what goes
## on PATH.
##
## ``prune`` is load-bearing, not tidying. Realize skips an alias whose
## name already exists, and upstream ships its own ``npm`` and ``npm.cmd``
## in that very directory — cygwin/mingw shell scripts that derive their CLI
## path from ``process.execPath`` of whichever ``node`` the PATH resolves,
## i.e. from the AMBIENT node's install prefix. Left in place they would win
## the name and run somebody else's npm out of the pinned prefix. Pruning runs
## before the executable probe and before the alias write, so the launcher
## realize writes is what ends up there.
##
## Upstream's ``npx`` and ``npx.cmd`` are pruned for the same reason even
## though this package does not declare them. A realized prefix reaches PATH
## as a DIRECTORY, so everything in it is offered, not just the command the
## package exports — and this directory is shared with ``npx.nim``'s arms,
## whose own prefix is where a working ``npx`` comes from. Leaving upstream's
## copy here would put a second, broken ``npx`` on PATH whenever a recipe uses
## both, and which one wins would be decided by prefix order. Each arm
## therefore prunes BOTH tools' upstream launchers, so the directory it
## contributes offers exactly the one command it declares.
##
## ``node`` is therefore a REQUIREMENT of this package that the package cannot
## express: the launcher resolves its interpreter from PATH, so a recipe that
## uses ``npm`` must declare ``node`` as well. Resolving it from PATH rather
## than baking a store path in keeps the prefix relocatable and lets the
## consuming activation decide which node runs.
##
## The Windows arm is unaffected: the Node zip ships ``npm.cmd`` at the prefix
## root as a regular file.

import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

package npm:
  provisioning:
    # Node's own nixpkgs pin (``NodeNixpkgsRev``), not the canonical one.
    # Back to ``CanonicalNixpkgsRev`` when that pin's ``nodejs`` is built
    # with brotli 1.2.1 or newer (see ``nixpkgs_pin``).
    nixPackage "nixpkgs#nodejs", executablePath = "bin/npm",
      nixpkgsRev = NodeNixpkgsRev,
      nixpkgsNarHash = NodeNixpkgsNarHash
    # Windows: npm ships as part of the Node.js zip from ScoopInstaller/
    # Main's `nodejs` app; npm.cmd lives at the prefix root alongside
    # node.exe. The same stanza node.nim and npx.nim carry — without it a
    # `--tool-provisioning=scoop` build that declares `npm` (every
    # from-source-npm recipe) fails tool resolution on this one package.
    scoopApp(bucket = "main", app = "nodejs",
      preferredVersion = ">=20", executablePath = "npm.cmd",
      requiresExecutionProfileChecksum = false)
    # MR2: npm ships INSIDE the Node.js tarball — there is no
    # separate upstream npm distribution. Mirror node.nim's tarball
    # url + sha256 (the engine deduplicates downloads by content hash,
    # so the bytes are fetched once even though both selectors point
    # at the same URL); the only difference is ``executablePath`` which
    # picks the ``npm`` / ``npm.cmd`` shim out of the shared archive.
    # Same shape as npx.nim. Sha256 + URL come from
    # https://nodejs.org/dist/v24.24.0/SHASUMS256.txt.
    # ``version`` is npm's, not Node's: a ``uses "npm >=10"`` ranges over
    # npm. 11.21.3 is read from ``lib/node_modules/npm/package.json``
    # (``node_modules/npm/package.json`` in the zip) of each pinned archive.
    tarball url = "https://nodejs.org/dist/v24.24.0/node-v24.24.0-win-x64.zip",
      sha256 = "97cde0e6f2bfc44422cdb37ea507ca06f257b8bd70852ee532d44684e46561fc",
      archiveType = "zip",
      stripComponents = 1,
      executablePath = "npm.cmd",
      version = "11.21.3",
      packageId = "node@24.24.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:node@24.24.0:sha256:97cde0e6f2bfc44422cdb37ea507ca06f257b8bd70852ee532d44684e46561fc"
    tarball url = "https://nodejs.org/dist/v24.24.0/node-v24.24.0-linux-x64.tar.xz",
      sha256 = "e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17",
      archiveType = "tar.xz",
      stripComponents = 1,
      executablePath = "lib/node_modules/npm/bin/npm-cli.js",
      executableAlias = "npm",
      launcher = "node",
      prune = "lib/node_modules/npm/bin/npm",
      prune = "lib/node_modules/npm/bin/npm.cmd",
      prune = "lib/node_modules/npm/bin/npx",
      prune = "lib/node_modules/npm/bin/npx.cmd",
      version = "11.21.3",
      packageId = "node@24.24.0",
      cpu = "x86_64",
      os = "linux",
      lockIdentity = "tarball:node@24.24.0:sha256:e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17"
    tarball url = "https://nodejs.org/dist/v24.24.0/node-v24.24.0-darwin-arm64.tar.gz",
      sha256 = "a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14",
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/node_modules/npm/bin/npm-cli.js",
      executableAlias = "npm",
      launcher = "node",
      prune = "lib/node_modules/npm/bin/npm",
      prune = "lib/node_modules/npm/bin/npm.cmd",
      prune = "lib/node_modules/npm/bin/npx",
      prune = "lib/node_modules/npm/bin/npx.cmd",
      version = "11.21.3",
      packageId = "node@24.24.0",
      cpu = "aarch64",
      os = "macos",
      lockIdentity = "tarball:node@24.24.0:sha256:a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14"
    tarball url = "https://nodejs.org/dist/v24.24.0/node-v24.24.0-darwin-x64.tar.gz",
      sha256 = "584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272",
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/node_modules/npm/bin/npm-cli.js",
      executableAlias = "npm",
      launcher = "node",
      prune = "lib/node_modules/npm/bin/npm",
      prune = "lib/node_modules/npm/bin/npm.cmd",
      prune = "lib/node_modules/npm/bin/npx",
      prune = "lib/node_modules/npm/bin/npx.cmd",
      version = "11.21.3",
      packageId = "node@24.24.0",
      cpu = "x86_64",
      os = "macos",
      lockIdentity = "tarball:node@24.24.0:sha256:584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272"
