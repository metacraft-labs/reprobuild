## ``llms.txt`` is a small entry point that grows with the documentation's
## sections, and ``llms-full.txt`` is the index that links every page.
##
## WHAT IS UNDER TEST. ``scripts/render_user_docs_generated.py`` renders
## ``llms.txt`` twice -- at the repository root (committed, checked by its
## ``--check``) and, with ``--emit-web-llms``, at the documentation site's base
## URL beside ``llms-full.txt``. An agent reads ``llms.txt`` first and whole, so
## it has a budget: under 2,500 tokens, counted as characters divided by four,
## i.e. under 10,000 characters. To stay inside it as the documentation grows,
## ``llms.txt`` links the entry page of each documentation section (the
## ``index.md`` of each directory under ``docs/users/content/``) and
## ``llms-full.txt``, and ``llms-full.txt`` carries an annotated link
## (``- [title](url): description``) to every page. A generator that lists
## every page in ``llms.txt`` grows it with the number of pages; the 53-page
## corpus put it at about 19,600 characters.
##
## Held, for the committed ``llms.txt`` and for the pair the site build emits:
##
##   * ``llms.txt`` is under 10,000 characters;
##   * it links the published URL of every section entry page and of
##     ``llms-full.txt``;
##   * ``llms-full.txt`` carries an annotated link to the published URL of
##     every page under ``docs/users/content/``.
##
## The URLs are worked out here from the file tree (``a/b.md`` is published
## at ``/a/b.md``, ``a/index.md`` at ``/a.md``), not read from the generator,
## so the two cannot agree by sharing a mistake.
##
## THE CONTROL. The same checks over a three-page corpus: the real generator
## script, copied with the agent guides it reads into a scratch tree whose
## ``docs/users/content/`` holds three pages, must produce a pair that passes.
## Without it, a failure on the real corpus could come from the checks rather
## than from the size of what the generator writes.
##
## NO MOCKS. The real ``python3`` on ``PATH`` runs the real generator over the
## real content tree; like ``t_user_docs_health_table_names_every_health_check``
## it needs no documentation-framework checkouts.

import std/[algorithm, os, osproc, strutils, tempfiles, unittest]

# Running `python3` from PATH is the point of this test (it is how the site
# build and a contributor run the generator), so the ambient-execution
# wrapper says so.
from repro_core/ambient_execution import uncontrolledExecCmdEx

const
  RepoRoot = currentSourcePath().parentDir.parentDir.parentDir
  GeneratorRel = "scripts" / "render_user_docs_generated.py"
  ContentRel = "docs" / "users" / "content"
  DocsOrigin = "https://docs.reprobuild.com"
  EntryPointBudgetChars = 10_000
    ## 2,500 tokens at four characters per token.

proc publishedUrl(relPath: string): string =
  ## Where the site publishes the Markdown of the page at ``relPath`` (relative
  ## to the content directory): ``index.md`` at ``/index.md``, ``a/index.md``
  ## at ``/a.md``, every other page at its own path.
  let rel = relPath.replace('\\', '/')
  if rel == "index.md":
    DocsOrigin & "/index.md"
  elif rel.endsWith("/index.md"):
    DocsOrigin & "/" & rel[0 ..< rel.len - "/index.md".len] & ".md"
  else:
    DocsOrigin & "/" & rel

proc contentPages(contentDir: string): seq[string] =
  ## Every page under ``contentDir``, relative to it.
  for path in walkDirRec(contentDir, relative = true):
    if path.endsWith(".md"):
      result.add path.replace('\\', '/')
  result.sort()

proc sectionEntryPages(pages: seq[string]): seq[string] =
  ## The entry page of each section: the ``index.md`` of each directory.
  for page in pages:
    if page == "index.md" or page.endsWith("/index.md"):
      result.add page

proc checkTheIndexPair(contentDir, llmsTxt, llmsFullTxt: string) =
  ## The three properties the module documentation names, for one pair.
  let pages = contentPages(contentDir)
  let entries = sectionEntryPages(pages)
  require pages.len > 0
  require entries.len > 0
  let index = readFile(llmsTxt)
  let full = readFile(llmsFullTxt)
  checkpoint llmsTxt & ": " & $index.len & " characters (budget " &
    $EntryPointBudgetChars & ")"
  # Each verdict is bound to a name before it is checked, so a failure names
  # what is missing instead of printing the whole file.
  let underBudget = index.len < EntryPointBudgetChars
  check underBudget
  let linksFull = ("](" & DocsOrigin & "/llms-full.txt)") in index
  check linksFull
  var unlinkedEntries: seq[string]
  for entry in entries:
    if ("](" & publishedUrl(entry) & ")") notin index:
      unlinkedEntries.add entry
  checkpoint llmsTxt & " does not link the section entry pages " &
    $unlinkedEntries
  check unlinkedEntries.len == 0
  var unlinkedPages: seq[string]
  for page in pages:
    if ("](" & publishedUrl(page) & "): ") notin full:
      unlinkedPages.add page
  checkpoint llmsFullTxt & " has no annotated link to " & $unlinkedPages.len &
    " of " & $pages.len & " pages: " & $unlinkedPages
  check unlinkedPages.len == 0

proc emitWebBundle(repoRoot, publicDir: string): tuple[output: string,
    exitCode: int] =
  ## Run the generator's site-build entry point, as ``docs/users/src/build.nim``
  ## does, writing ``llms.txt`` and ``llms-full.txt`` into ``publicDir``. The
  ## staged-content directory does not exist, so the pages are read from the
  ## content directory itself.
  uncontrolledExecCmdEx(
    "python3 " & quoteShell(repoRoot / GeneratorRel) & " --emit-web-llms " &
      quoteShell(publicDir) & " " & quoteShell(publicDir / "no-staged-content"),
    options = {poStdErrToStdOut}, workingDir = repoRoot)

proc writePage(contentDir, rel, title, description: string) =
  let path = contentDir / rel
  createDir(path.parentDir)
  writeFile(path, "---\ntitle: " & title & "\ndescription: " & description &
    "\norder: 0\n---\n\n# " & title & "\n\nBody of " & rel & ".\n")

suite "llms.txt fits the entry-point budget and llms-full.txt links every page":
  test "the committed llms.txt and the site's pair over the real corpus":
    let publicDir = createTempDir("llms-txt-budget-real-", "")
    defer: removeDir(publicDir)
    let (output, exitCode) = emitWebBundle(RepoRoot, publicDir)
    checkpoint output
    require exitCode == 0
    # The committed root llms.txt is checked against the site's llms-full.txt:
    # it links the site's copy, there being none at the repository root.
    checkTheIndexPair(RepoRoot / ContentRel, RepoRoot / "llms.txt",
      publicDir / "llms-full.txt")
    checkTheIndexPair(RepoRoot / ContentRel, publicDir / "llms.txt",
      publicDir / "llms-full.txt")

  test "control: the same checks pass over a three-page corpus":
    # A scratch tree with the generator and the inputs it reads (the version
    # declaration and the agent guides), and a content directory of three
    # pages: the site's index, the install page and the first tutorial.
    let scratch = createTempDir("llms-txt-budget-fixture-", "")
    defer: removeDir(scratch)
    let fixture = scratch / "fixture"
    createDir(fixture / "scripts")
    copyFile(RepoRoot / GeneratorRel, fixture / GeneratorRel)
    copyFile(RepoRoot / "reprobuild.nimble", fixture / "reprobuild.nimble")
    copyDir(RepoRoot / "docs" / "agents", fixture / "docs" / "agents")
    copyDir(RepoRoot / "docs" / "user-guide", fixture / "docs" / "user-guide")
    let contentDir = fixture / ContentRel
    writePage(contentDir, "index.md", "Fixture documentation",
      "The fixture site's home page.")
    writePage(contentDir, "install.md", "Install", "How to install.")
    writePage(contentDir, "tutorials/first-build.md", "Your first build",
      "The first tutorial.")
    check contentPages(contentDir).len == 3
    let publicDir = scratch / "fixture-public"
    createDir(publicDir)
    let (output, exitCode) = emitWebBundle(fixture, publicDir)
    checkpoint output
    require exitCode == 0
    checkTheIndexPair(contentDir, publicDir / "llms.txt",
      publicDir / "llms-full.txt")
