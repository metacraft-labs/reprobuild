## ``llms.txt`` is a short entry point that links the entry page of each
## documentation section and ``llms-full.txt``; ``llms-full.txt`` carries an
## annotated link to every documentation page.
##
## WHAT IS UNDER TEST. ``scripts/render_user_docs_generated.py`` writes the
## repository-root ``llms.txt`` (``--check`` holds the committed copy to it)
## and, with ``--emit-web-llms``, the ``llms.txt`` and ``llms-full.txt`` the
## documentation site serves at its base URL. An agent reads ``llms.txt``
## first and whole, so it is kept under 2,500 tokens, counted as its length in
## characters divided by four: under 10,000 characters. It links the entry
## page of each section of ``docs/users/content/`` and ``llms-full.txt``, so
## it grows with the number of sections, not of pages. ``llms-full.txt`` is
## where every page is linked, each link annotated with what the page is for
## (``- [title](url): description``). An ``llms.txt`` that links every page
## outgrows the budget as the documentation grows.
##
## Held, over the real ``docs/users/content/``:
##
##   * the committed ``llms.txt`` and the published one are each under
##     10,000 characters;
##   * each links the documentation's home page, the ``index.md`` entry page
##     of every top-level section directory, and ``llms-full.txt``;
##   * the published ``llms-full.txt`` carries an annotated link to every
##     page under ``docs/users/content/``.
##
## The sections, their entry pages and the URL each page is published at are
## read here from the content tree, with nothing shared with the generator, so
## the two cannot agree by sharing a mistake.
##
## THE CONTROLS. The same checks over a three-page corpus the generator
## renders from a scratch directory pass, so a failure over the real corpus is
## the real corpus's size and links, not a check nothing can satisfy. And the
## checks refuse the fixture's ``llms.txt`` with its home-page link removed
## and with 10,000 characters appended, so they are not vacuous.
##
## NO MOCKS. The real ``python3`` on ``PATH`` loads the real generator script
## and renders the real content tree; nothing is stubbed. Like
## ``t_user_docs_command_rows_carry_one_line_help``, it needs no
## documentation-framework checkouts, so it runs wherever ``python3`` does.

import std/[algorithm, json, os, osproc, strutils, tempfiles, unittest]

# Running `python3` from PATH is the point of this test (it is how the site
# build and a contributor run the generator), so the ambient-execution
# wrapper says so.
from repro_core/ambient_execution import uncontrolledExecCmdEx

const
  RepoRoot = currentSourcePath().parentDir.parentDir.parentDir
  Generator = RepoRoot / "scripts" / "render_user_docs_generated.py"
  ContentDir = RepoRoot / "docs" / "users" / "content"
  CommittedLlmsTxt = RepoRoot / "llms.txt"
  DocsOrigin = "https://docs.reprobuild.com"
  LlmsFullUrl = DocsOrigin & "/llms-full.txt"
  MaxLlmsTxtChars = 10_000
    ## 2,500 tokens at four characters per token.

  ## Loads the generator as a module (its ``main`` runs only as a script),
  ## points it at the content directory given, publishes the site's
  ## ``llms.txt`` and ``llms-full.txt`` into the public directory given, and
  ## prints the repository-root ``llms.txt`` it renders for that content.
  Probe = """
import importlib.util, json, pathlib, sys
spec = importlib.util.spec_from_file_location("generator", sys.argv[1])
generator = importlib.util.module_from_spec(spec)
sys.modules["generator"] = generator
spec.loader.exec_module(generator)
content = pathlib.Path(sys.argv[2]).resolve()
public = pathlib.Path(sys.argv[3]).resolve()
generator.CONTENT_DIR = content
pages = generator.parse_docs_pages()
version = generator.declared_version()
generator.emit_web_llms_bundle(public, content, pages, version)
print(json.dumps({"repository_llms_txt": generator.render_llms_txt(pages, version, local_repo=True)}))
"""

  ## A corpus of three pages, shaped like the real one: a home page, a page
  ## at the top level and a section with its entry page.
  FixturePages = [
    ("index.md", "Fixture home", "The home page of a three-page corpus."),
    ("install.md", "Install the fixture", "How to install the fixture."),
    ("tutorials/first-build.md", "First build", "A first build, step by step."),
  ]

type
  Rendered = object
    repositoryLlmsTxt, publishedLlmsTxt, publishedLlmsFull: string

proc pageUrl(rel: string): string =
  ## The URL a page under ``docs/users/content/`` is published at, as
  ## Markdown: ``d/index.md`` at ``/d.md``, any other page at its own path.
  if rel == "index.md":
    DocsOrigin & "/index.md"
  elif rel.endsWith("/index.md"):
    DocsOrigin & "/" & rel[0 ..< rel.len - "/index.md".len] & ".md"
  else:
    DocsOrigin & "/" & rel

proc corpusPages(content: string): seq[string] =
  for path in walkDirRec(content):
    if path.endsWith(".md"):
      result.add(path.relativePath(content).replace('\\', '/'))
  result.sort()

proc sectionEntryPages(content: string): seq[string] =
  ## The documentation's home page, and the ``index.md`` of each top-level
  ## section directory that has one.
  if fileExists(content / "index.md"):
    result.add("index.md")
  var sections: seq[string] = @[]
  for kind, path in walkDir(content):
    if kind == pcDir and fileExists(path / "index.md"):
      sections.add(path.lastPathPart & "/index.md")
  sections.sort()
  result.add(sections)

proc linksTo(text, url: string): bool =
  ("](" & url & ")") in text

proc hasAnnotatedLink(text, url: string): bool =
  ## A Markdown list item ``- [title](url): description`` with a non-empty
  ## title and description.
  for line in text.splitLines:
    let at = line.find("](" & url & "): ")
    if line.startsWith("- [") and at > "- [".len and
        line[at + url.len + "](): ".len .. ^1].strip.len > 0:
      return true

proc entryPointProblems(llmsTxt: string; entries: openArray[string]):
    seq[string] =
  ## What keeps ``llms.txt`` from being the entry point: its size, and each
  ## section entry page and ``llms-full.txt`` it does not link.
  if llmsTxt.len >= MaxLlmsTxtChars:
    result.add("llms.txt is " & $llmsTxt.len & " characters (about " &
      $(llmsTxt.len div 4) & " tokens); the budget is under " &
      $MaxLlmsTxtChars & " characters (2,500 tokens)")
  for rel in entries:
    if not llmsTxt.linksTo(pageUrl(rel)):
      result.add("llms.txt does not link the section entry page " & rel &
        " (" & pageUrl(rel) & ")")
  if not llmsTxt.linksTo(LlmsFullUrl):
    result.add("llms.txt does not link " & LlmsFullUrl)

proc pageIndexProblems(llmsFull: string; pages: openArray[string]):
    seq[string] =
  ## Each page ``llms-full.txt`` carries no annotated link to.
  for rel in pages:
    if not llmsFull.hasAnnotatedLink(pageUrl(rel)):
      result.add("llms-full.txt carries no annotated link to " & rel &
        " (" & pageUrl(rel) & ")")

proc render(content: string): Rendered =
  ## Runs the real generator over ``content``, publishing into a scratch
  ## directory of this test case's own.
  let public = createTempDir("reprobuild-llms-public-", "")
  defer: removeDir(public)
  let (output, exitCode) = uncontrolledExecCmdEx(
    "python3 -c " & quoteShell(Probe) & " " & quoteShell(Generator) & " " &
      quoteShell(content) & " " & quoteShell(public),
    options = {}, workingDir = RepoRoot)
  checkpoint output
  doAssert exitCode == 0, "the generator could not render " & content &
    ":\n" & output
  result.repositoryLlmsTxt = parseJson(output)["repository_llms_txt"].getStr
  result.publishedLlmsTxt = readFile(public / "llms.txt")
  result.publishedLlmsFull = readFile(public / "llms-full.txt")

proc writeFixture(): string =
  result = createTempDir("reprobuild-llms-fixture-", "")
  for (rel, title, description) in FixturePages:
    createDir(parentDir(result / rel))
    writeFile(result / rel, "---\ntitle: " & title & "\ndescription: " &
      description & "\nkind: explanation\npersona: developer\norder: 0\n" &
      "---\n\n# " & title & "\n\n" & description & "\n")

proc report(problems: seq[string]) =
  for problem in problems:
    checkpoint problem

suite "user docs: llms.txt links sections, llms-full.txt links pages":
  test "the committed llms.txt is the entry point":
    let entries = sectionEntryPages(ContentDir)
    # Not vacuous: the home page and the five section directories.
    require entries.len > 1
    let problems = entryPointProblems(readFile(CommittedLlmsTxt), entries)
    report(problems)
    check problems.len == 0

  test "the published llms.txt is the entry point":
    let entries = sectionEntryPages(ContentDir)
    require entries.len > 1
    let problems = entryPointProblems(render(ContentDir).publishedLlmsTxt,
      entries)
    report(problems)
    check problems.len == 0

  test "the published llms-full.txt links every page":
    let pages = corpusPages(ContentDir)
    # Not vacuous: more pages than sections.
    require pages.len > sectionEntryPages(ContentDir).len
    let problems = pageIndexProblems(render(ContentDir).publishedLlmsFull,
      pages)
    report(problems)
    check problems.len == 0

  test "control: the same checks pass over a three-page corpus":
    let fixture = writeFixture()
    defer: removeDir(fixture)
    let pages = corpusPages(fixture)
    require pages.len == FixturePages.len
    let entries = sectionEntryPages(fixture)
    require "index.md" in entries
    let rendered = render(fixture)
    var problems = entryPointProblems(rendered.repositoryLlmsTxt, entries)
    problems.add(entryPointProblems(rendered.publishedLlmsTxt, entries))
    problems.add(pageIndexProblems(rendered.publishedLlmsFull, pages))
    report(problems)
    check problems.len == 0

  test "negative control: the checks refuse a missing link and an overrun":
    let fixture = writeFixture()
    defer: removeDir(fixture)
    let entries = sectionEntryPages(fixture)
    let rendered = render(fixture)
    let unlinked = rendered.publishedLlmsTxt.replace(
      "](" & pageUrl("index.md") & ")", "]()")
    check unlinked != rendered.publishedLlmsTxt
    let missing = entryPointProblems(unlinked, entries)
    report(missing)
    check missing.len == 1
    check missing.len == 1 and "index.md" in missing[0]
    let overrun = entryPointProblems(
      rendered.publishedLlmsTxt & repeat('x', MaxLlmsTxtChars), entries)
    report(overrun)
    check overrun.len == 1
    check overrun.len == 1 and "characters" in overrun[0]
    let unindexed = pageIndexProblems(rendered.publishedLlmsFull,
      ["tutorials/not-a-page.md"])
    check unindexed.len == 1
