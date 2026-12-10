## The RunQuota command stats id of a recipe's provider compile.
##
## RunQuota learns one memory peak per command stats id and caps a run at a
## multiple of it, so the id has to stand for runs that do comparable work.
## Every project's provider compile used to send one shared id; a project's
## compile was then judged against the largest peak any project had reached
## on the host, and a larger provider that grew past it was killed. The id
## therefore names the project whose recipe is compiled.

import std/[os, strutils]

import repro_core/command_stats_id

const ProviderCompileStatsIdBase* = "repro provider compile edge"
  ## The part every provider compile's id shares, and the whole id of a
  ## recipe whose directory has no name.

const MaxProviderCompileStatsIdBytes* = MaxCommandStatsIdBytes
  ## RunQuota's limit for a command stats id (`repro_core/command_stats_id`,
  ## which pulls in no RunQuota code). Its decoder truncates a longer id
  ## silently and `runquota expect-growth` refuses one, so an id built here
  ## never exceeds it.

const ShortenedNameDigestChars = 8
  ## Hex digits of the full name's hash kept when a name is shortened.

proc isStatsIdSafe(ch: char): bool =
  ch in {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '+', '-'}

proc fnv1a32(text: string): uint32 =
  ## FNV-1a, 32-bit (http://www.isthe.com/chongo/tech/comp/fnv/). Used
  ## instead of `std/hashes` because the id is stored by RunQuota across
  ## reprobuild builds, and `hash(string)` may change between Nim versions.
  result = 2166136261'u32
  for ch in text:
    result = (result xor uint32(ord(ch))) * 16777619'u32

proc providerCompileProjectName*(recipeModulePath: string): string =
  ## The project a provider compile of `recipeModulePath` builds: the name of
  ## the directory holding the recipe (the project root), never its path, so
  ## it is the same on every host and in every checkout of the project under
  ## the same directory name. Empty for a recipe whose directory has no name
  ## (a recipe at a filesystem root).
  let absolute =
    if recipeModulePath.len == 0: ""
    else: absolutePath(recipeModulePath)
  normalizedPath(absolute.parentDir).extractFilename

proc providerCompileStatsId*(recipeModulePath: string): string =
  ## The command stats id the provider compile of `recipeModulePath` sends:
  ## `repro provider compile edge@<project>`, where `<project>` is
  ## `providerCompileProjectName` with every byte outside
  ## `[A-Za-z0-9._+-]` replaced by `_`. A name too long for RunQuota's limit
  ## is shortened and suffixed with `~` and eight hex digits of its hash, so
  ## two long names that share a prefix still get different ids.
  let project = providerCompileProjectName(recipeModulePath)
  if project.len == 0:
    return ProviderCompileStatsIdBase
  var safe = newStringOfCap(project.len)
  for ch in project:
    safe.add(if isStatsIdSafe(ch): ch else: '_')
  let id = ProviderCompileStatsIdBase & "@" & safe
  if id.len <= MaxProviderCompileStatsIdBytes:
    return id
  # The hash is of the unsanitized name, so two names that sanitize alike
  # but differ still differ here.
  boundCommandStatsId(id,
    toHex(fnv1a32(project).int64, ShortenedNameDigestChars))
