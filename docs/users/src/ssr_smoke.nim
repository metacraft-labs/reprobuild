## reprobuild/docs/users -- one-shot server-side render of a route, for a quick
## check without the static build: `just serve-docs`.
##
## This entry is not named `ssr.nim` because the framework's render module is:
## Nim resolves an import from the importing file's own directory first, so
## `import ssr` from a file called `src/ssr.nim` would name itself. With the
## names distinct, the framework module resolves through the `--path` entries
## of `src/config.nims`, like every other framework import of the site, and
## REPRO_DOCS_SIBLING_ROOT decides the one isonim-docs tree that is compiled.

when defined(js):
  {.error: "ssr_smoke.nim is a C-target (server-side) entry point".}

import ssr as frameworkSsr
import ./docs_config

proc renderRoute*(path: string; contentDir = "content"): tuple[status: int, html: string] =
  frameworkSsr.renderRoute(path, contentDir, cfg = reprobuildDocsConfig())

when isMainModule:
  let (status, html) = renderRoute("/")
  echo "SSR smoke: GET / -> ", status, " (", html.len, " bytes)"
