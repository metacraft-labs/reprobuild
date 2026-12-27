## The precondition of every test that runs the Maven convention offline:
## the pinned `maven-help-plugin` is usable from the local repository.
##
## The Maven convention asks Maven where its products go with an offline
## `help:evaluate` of the effective POM, through a pinned
## `maven-help-plugin` (`output_discovery.MavenHelpEvaluate` in
## repro_standard_provider). `dependency:go-offline` does not resolve that
## plugin, so warming it once online is an operator step. A test that builds
## a Maven project skips with this module's reason when the step has not been
## done, rather than failing on Maven's "has not been downloaded from it
## before".
##
## WHAT "USABLE" MEANS. The plugin's jar is in the local repository. Its
## version directory is not enough: Maven's resolver creates that directory
## when a download FAILS too, and leaves its failure markers there
## (`maven-help-plugin-<v>.jar.lastUpdated`, `.pom.lastUpdated`). The local
## repository layout is
## https://maven.apache.org/repositories/layout.html:
## `<groupId as path>/<artifactId>/<version>/<artifactId>-<version>.jar`.
##
## The local repository checked is the default one, `.m2/repository` under
## the home the test runs with (`getHomeDir`, so `HOME`, or `USERPROFILE` on
## Windows; https://maven.apache.org/guides/mini/guide-configuring-maven.html).
## A `localRepository` in settings.xml, `-Dmaven.repo.local`, or a JVM that
## takes its home from the account entry rather than `HOME`, is not followed;
## the gates this replaced did not follow them either.

import std/os
from repro_core/ambient_execution import uncontrolledFindExe

const MavenHelpPluginVersion* = "3.5.1"
  ## The version the Maven convention pins. It cannot be imported from
  ## repro_standard_provider here (this library sits under it), so
  ## test_delegated_build_outputs.nim checks that the two agree.

const MavenHelpPluginWarmCommand* =
  "mvn org.apache.maven.plugins:maven-help-plugin:" & MavenHelpPluginVersion &
    ":evaluate -Dexpression=project.version -q -DforceStdout"
  ## The operator's warm step, run once online.

proc mavenHelpPluginJar*(home: string): string =
  ## Where the pinned plugin's jar is in the default local repository of
  ## the user whose home is `home`.
  home / ".m2" / "repository" / "org" / "apache" / "maven" / "plugins" /
    "maven-help-plugin" / MavenHelpPluginVersion /
    ("maven-help-plugin-" & MavenHelpPluginVersion & ".jar")

proc mavenOfflineMissing*(home = getHomeDir()): string =
  ## "" when a test can run the Maven convention offline here, else the
  ## reason to skip: `mvn` or `javac` is not on PATH, or the pinned
  ## plugin's jar is not in the local repository (with the warm step).
  # Through the ambient PATH on purpose: the test's Maven is the operator's,
  # found the way the Maven convention's own discovery finds it.
  if uncontrolledFindExe("mvn").len == 0 or
      uncontrolledFindExe("javac").len == 0:
    return "mvn or javac not on PATH"
  let jar = mavenHelpPluginJar(home)
  if not fileExists(jar):
    return "maven-help-plugin " & MavenHelpPluginVersion & " is not usable " &
      "from the local repository: " & jar & " is missing (warm it once " &
      "online: " & MavenHelpPluginWarmCommand & ")"
  ""
