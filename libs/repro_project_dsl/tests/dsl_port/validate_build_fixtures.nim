## Fixture packages for ``t_dsl_validate_runs_before_the_package_emits``.
##
## They live in their own module so the ``runPackageProvider`` shim the
## ``package`` macro emits under ``when defined(reproProviderMode) and
## isMainModule`` does not fire in the test binary.
##
## Each package declares a ``port`` configurable whose default (70000)
## violates its ``validate:`` predicate (``port <= 65535``), and one
## build action whose command reads ``port``. The two packages differ
## only in how the predicate is spelled:
##
## * ``validatePortClosure`` -- the closure form, ``proc(): bool = ...``,
##   reading the configurable through ``readConfigurable``;
## * ``validatePortExpression`` -- the plain-expression form the
##   Configurable System spec uses (``activeAtBoot in desktopKind.value``),
##   naming the ``config:`` field directly.
##
## Each ``build:`` body counts its runs, so the test can tell whether
## the body -- and so the action it declares -- ran at all.

import repro_project_dsl

var validatePortClosureBodyRuns* = 0
var validatePortExpressionBodyRuns* = 0

package validatePortClosure:
  config:
    port: int = 70000

  validate:
    proc(): bool =
      readConfigurable[int]("package.validatePortClosure.port") <= 65535

  build:
    inc validatePortClosureBodyRuns
    shell "serve --port " &
      $readConfigurable[int]("package.validatePortClosure.port")

package validatePortExpression:
  config:
    port: int = 70000

  validate:
    port <= 65535

  build:
    inc validatePortExpressionBodyRuns
    shell "serve --port " &
      $readConfigurable[int]("package.validatePortExpression.port")
