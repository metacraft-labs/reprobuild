## First-party provenance of a workspace repository, for the `first_party`
## field of `repro workspace repos list --json`. The owners come from the
## workspace settings file's `[provenance] first_party_owners`, a list of
## `<host>/<owner>` entries (`repro_workspace_manifests/settings.nim`).
##
## A repository is first-party when its fetch URL is under an owner the
## workspace settings list as `<host>/<owner>`. It is provenance, not a
## security verdict: it says who publishes the repository, as the
## workspace's own manifests declare it, and never what its contents are
## safe for. The checkout path never counts.
import std/[options, strutils, tables]
import repro_workspace_manifests
import shared_clones

proc ownerOfUrl*(url: string): string =
  ## `<host>/<owner>` of the fetch URL `url`, lowercased, in any spelling
  ## `canonicalRemoteIdentity` folds (`https://`, `ssh://`, scp-like,
  ## userinfo, a trailing `.git` or `/`). "" for a local path or a URL with
  ## no owner segment, which no owner entry can match.
  let identity = canonicalRemoteIdentity(url)
  let parts = identity.split('/')
  if parts.len < 2 or parts[0].len == 0 or parts[0] == "_local_" or
      parts[1].len == 0:
    return ""
  (parts[0] & "/" & parts[1]).toLowerAscii

proc isFirstPartyUrl*(url: string; owners: openArray[string]): bool =
  ## Whether `url` is under one of `owners` (already lowercased by the
  ## settings reader). False for an empty URL and for an empty list.
  if url.len == 0:
    return false
  let owner = ownerOfUrl(url)
  owner.len > 0 and owner in owners

proc composeFetchUrl(prefixUrl, suffix: string): string =
  ## `url_prefix + "/" + url_suffix`, as the resolver composes it.
  var base = prefixUrl
  while base.len > 1 and base.endsWith("/"):
    base.setLen(base.len - 1)
  base & "/" & suffix

proc fragmentFetchUrl*(repo: RepoBody; fragmentName: string;
                       urlPrefixes: Table[string, string]): string =
  ## The fetch URL of a repo fragment's primary binding: the url prefix its
  ## `url_prefix` names (or the deprecated `remote`, the same name), with its
  ## `url_suffix` or else its name; else its first `remotes` entry that names
  ## a url prefix. "" when no prefix it names is declared, so an unresolved
  ## repository is never first-party.
  let name = if repo.name.len > 0: repo.name else: fragmentName
  let prefixName = repo.url_prefix.get(repo.remote.get(""))
  if prefixName.len > 0:
    if prefixName notin urlPrefixes:
      return ""
    return composeFetchUrl(urlPrefixes[prefixName],
      repo.url_suffix.get(name))
  for entry in repo.remotes:
    if entry.url_prefix.len > 0:
      if entry.url_prefix notin urlPrefixes:
        return ""
      let suffix = if entry.url_suffix.len > 0: entry.url_suffix else: name
      return composeFetchUrl(urlPrefixes[entry.url_prefix], suffix)
  ""
