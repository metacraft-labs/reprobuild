# Mutation register — `libs/repro_workspace_vcs`

**What is under test.** The workspace-VCS library's public behaviour: the
argv/path guards committed content passes through (`vcs_argv_values`), the
failure-atomic fast-forward (`git_fast_forward`), the nested-checkout walk
(`nested_checkouts`), the git subprocess environment and input-file command
(`git_tool`), the clone-integrity verdicts and multi-pack-index reader
(`clone_integrity`), the managed `.git/info/exclude` block
(`sibling_ignores`), the shared clone pool's URL identity (`shared_clones`),
the relocation checks (`repo_relocation`), the evidence codec (`evidence`)
and the checkout-link refusal, staging path and fetch refspec
(`git_actions`).

**What this pass found.** Before this change the module's five test files
killed 12 of 76 mutants (15.8 %): whole files (`repo_relocation`,
`evidence`) were imported by no test, and most of the guards in the others
could be deleted without a test going red. After it, 74 of 76 are killed
(97.4 %); the two survivors are recorded below as equivalent, each with its
reason. No mutant exposed a defect in the production code.

**How to re-measure one leg.** From the repository root, inside the dev
shell, with the siblings `config.nims` resolves:

```
t=libs/repro_workspace_vcs/src/<file>; cp $t /tmp/leg.bak && sha256sum $t   # record first
# apply the replacement below (python3 str.replace, exactly once; not a regex)
nim c --nimcache:/tmp/leg-nc --out:/tmp/leg-bin libs/repro_workspace_vcs/tests/<killer>.nim
/tmp/leg-bin                                    # the named case must FAIL
cp /tmp/leg.bak $t && sha256sum $t               # must match the first hash
```

Restoration is **by file copy against a hash recorded first**, never by
re-editing. Every leg below was restored that way and the hash checked before
the next leg was applied.

**How the pass ran.** One mutation at a time. For each, the tests that
import the mutated module (directly or through another module of this
library) were compiled and run in order -- direct importers first -- and the
first test to exit non-zero killed it. A mutant only counts as SURVIVED after
every such test compiled and passed. Each compile and run was under
`timeout` (900 s and 300 s). Mutants in a module no test imports are
recorded as survived without a run in the BEFORE column, because no test can
see them.

Measured on **2026-12-10** against `agents` at `2075be954`. BEFORE: the
module's five existing test files. AFTER: those five plus the ten files
committed with this register, byte-identical to the ones measured (one was
edited afterwards and its legs re-measured; see the end of this file):

| test file (first to go red in the AFTER pass) | mutants | of which survived BEFORE |
|---|---|---|
| `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` (new) | FF01, FF02, FF03, FF04, FF05, FF06, FF07, FF08, FF09, FF10 | 10 |
| `t_checkout_never_written_through_a_link` (new) | GA01, GA02, GA03, GA04, GA05 | 5 |
| `t_clone_integrity_classifies_and_describes_findings` (new) | CI01, CI02, CI03, CI04, CI05, CI06, CI07, CI08 | 3 |
| `t_git_tool_scrubs_repository_env_and_quotes_input_files` (new) | GT01, GT02, GT03, GT04, GT05 | 5 |
| `t_lock_fetch_url_is_canonical` | SC04, SC05, SC06 | 0 |
| `t_nested_checkouts_are_found_and_excluded_by_exact_pattern` (new) | NC01, NC02, NC03, NC04, NC06 | 5 |
| `t_remote_identity_folds_only_what_names_one_repository` (new) | SC01, SC02, SC03 | 3 |
| `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` (new) | RR01, RR02, RR03, RR04, RR05, RR06, RR07, RR08, RR09, RR10 | 10 |
| `t_sibling_ignore_block_renders_and_reads_back` (new) | SI03, SI04, SI05, SI07 | 3 |
| `t_vcs_argv_values_refuse_what_committed_content_cannot_be` (new) | VA01, VA02, VA03, VA04, VA05, VA06, VA07, VA08, VA09, VA10, VA11, VA12, VA14, VA15 | 14 |
| `t_workspace_sibling_ignore_set` | SI01, SI02, SI06 | 0 |
| `t_workspace_vcs_evidence_round_trips_and_refuses_malformed_envelopes` (new) | EV01, EV02, EV03, EV04 | 4 |

Direct importers of the mutated module run first, so where an older file
and a new one both kill a leg, the table credits whichever ran first.

## Totals

| | mutants | killed | survived | equivalent | kill rate |
|---|---|---|---|---|---|
| before | 76 | 12 | 64 | — | 15.8 % |
| after | 76 | 74 | 0 | 2 | 97.4 % (100 % of non-equivalent) |

## Legs

`⏎` in a cell stands for a newline. Leading indentation is left out of the
cells; the replace text, so stripped, occurs exactly once in its file, and
the replacement keeps the indentation of the text it replaces (after a `⏎`,
the following line keeps its own).

| id | target | what the mutant does | replace | with | before | after |
|---|---|---|---|---|---|---|
| VA01 | `vcs_argv_values.nim` | gitOptionShaped ignores leading whitespace | `` value.strip(leading = true, trailing = false).startsWith("-") `` | `` value.startsWith("-") `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: a value that git would read as an option is option-shaped, leading whitespace included |
| VA02 | `vcs_argv_values.nim` | argvValueShown truncation boundary 120 | `` if value.len > 120: `` | `` if value.len >= 120: `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: a shown value is escaped, quoted and bounded at 120 characters |
| VA03 | `vcs_argv_values.nim` | pathComponentRejection misses DEL | `` if ch.ord < 0x20 or ch.ord == 0x7f: `` | `` if ch.ord < 0x20: `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: one path component: every documented refusal, and an ordinary name accepted |
| VA04 | `vcs_argv_values.nim` | pathComponentRejection misses backslash | `` if '/' in value or '\\' in value: `` | `` if '/' in value: `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: one path component: every documented refusal, and an ordinary name accepted |
| VA05 | `vcs_argv_values.nim` | pathComponentRejection misses interior '..' | `` if ".." in value: `` | `` if false and ".." in value: `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: one path component: every documented refusal, and an ordinary name accepted |
| VA06 | `vcs_argv_values.nim` | pathComponentRejection accepts leading '-' | `` if value[0] in {'.', '-'}: `` | `` if value[0] in {'.'}: `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: one path component: every documented refusal, and an ordinary name accepted |
| VA07 | `vcs_argv_values.nim` | pathComponentRejection empty check dropped | `` if value.len == 0:⏎    return "is empty" `` | `` if false:⏎    return "is empty" `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: one path component: every documented refusal, and an ordinary name accepted |
| VA08 | `vcs_argv_values.nim` | isExactObjectId rejects SHA-256 ids | `` value.len in [40, 64] and `` | `` value.len in [40] and `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: an exact object id is 40 or 64 hex digits and nothing else |
| VA09 | `vcs_argv_values.nim` | isExactObjectId accepts non-hex | `` value.len in [40, 64] and value.allCharsInSet(HexDigits) `` | `` value.len in [40, 64] `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: an exact object id is 40 or 64 hex digits and nothing else |
| VA10 | `vcs_argv_values.nim` | strictlyInside sibling-prefix (/a/bc under /a/b) | `` if r[^1] notin {DirSep, AltSep}: r.add(DirSep) `` | `` if r[^1] notin {DirSep, AltSep}: discard `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: strictly inside never means the root itself or a sibling sharing its prefix |
| VA11 | `vcs_argv_values.nim` | strictlyInside boundary > -> >= | `` p.len > r.len and p.startsWith(r) `` | `` p.len >= r.len and p.startsWith(r) `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: strictly inside never means the root itself or a sibling sharing its prefix |
| VA12 | `vcs_argv_values.nim` | containedPathRejection walks through a symlinked directory | `` if symlinkExists(extendedPath(cur)): `` | `` if false and symlinkExists(extendedPath(cur)): `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: a contained delete: beneath the root, the root beneath the anchor, no link on the way |
| VA13 | `vcs_argv_values.nim` | containedPathRejection resolved-path containment dropped | `` if not strictlyInside(resolved, resolvedRoot.path): `` | `` if false: `` | survived | survived — EQUIVALENT: on this filesystem every target the lexical walk admits (no symbolic link from the anchor down to the parent, root beneath anchor, no `..`) resolves inside the resolved root; the realpath check differs only under a link swapped in between the walk and the resolve (a race) or a bind mount, neither testable here without timing or privileges. Defence in depth, kept. |
| VA14 | `vcs_argv_values.nim` | containedPathRejection root-outside-anchor accepted | `` if rootPath != anchorPath and not strictlyInside(rootPath, anchorPath): `` | `` if false: `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: a contained delete: beneath the root, the root beneath the anchor, no link on the way |
| VA15 | `vcs_argv_values.nim` | removeContainedPath removes despite refusal | `` let why = containedPathRejection(path, root, anchor)⏎  if why.len > 0: `` | `` let why = containedPathRejection(path, root, anchor)⏎  if false: `` | survived | killed by `t_vcs_argv_values_refuse_what_committed_content_cannot_be` — red case: removeContainedPath refuses with REFUSED: and removes nothing; a leaf link is unlinked, not followed |
| FF01 | `git_fast_forward.nim` | atomicFastForward proceeds on a dirty tree | `` if clean.output.len > 0: `` | `` if false: `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a dirty working tree is refused and nothing moves |
| FF02 | `git_fast_forward.nim` | atomicFastForward ignores skip-worktree/assume-unchanged | `` if entry.len > 0 and entry[0] != 'H': `` | `` if false: `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a skip-worktree entry is refused: it would prevent a safe restoration |
| FF03 | `git_fast_forward.nim` | atomicFastForward ignores ignored-path collisions | `` if local.len > 0 and (local == path or `` | `` if false and local.len > 0 and (local == path or `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a local ignored file at an upstream-added path is refused by name |
| FF04 | `git_fast_forward.nim` | atomicFastForward misses ignored file under an upstream-added path | `` local.startsWith(path & "/") or `` | `` false or `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a local ignored file BENEATH an upstream-added file path is refused as a collision |
| FF05 | `git_fast_forward.nim` | atomicFastForward reports success as not ok | `` if merged.code == 0:⏎    result.ok = true `` | `` if merged.code == 0:⏎    result.ok = false `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a clean checkout is fast-forwarded and reported ok |
| FF06 | `git_fast_forward.nim` | atomicFastForward does not reset after a failed merge | `` "reset", "--hard", oldHead], false) `` | `` "rev-parse", "HEAD"], false) `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a merge that fails after moving HEAD is rolled back, additions and all |
| FF07 | `git_fast_forward.nim` | atomicFastForward claims restoration that failed | `` if cleanup.code == 0 and restored.code == 0 and afterHead.code == 0 and `` | `` if true or cleanup.code == 0 and restored.code == 0 and afterHead.code == 0 and `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a restoration that fails says so, and names the commands that finish it |
| FF08 | `git_fast_forward.nim` | atomicFastForward proceeds when status cannot be read | `` clean.code != 0 or flags.code != 0: `` | `` flags.code != 0: `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a status that cannot be read is refused, never taken as clean |
| FF09 | `git_fast_forward.nim` | atomicFastForward ignores a pre-existing untracked path | `` if oldEntry.code != 0 or not oldEntry.output.startsWith("040000 tree "): `` | `` if false: `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: a pre-existing untracked path that git status cannot see is refused |
| NC01 | `nested_checkouts.nim` | registered submodule reported as nested checkout | `` if line.startsWith("160000 ") and line[tab + 1 .. ^1] == rel: `` | `` if false: `` | survived | killed by `t_nested_checkouts_are_found_and_excluded_by_exact_pattern` — red case: a hand-made clone is reported; the tree's own submodule is not, but a clone inside it is |
| NC02 | `nested_checkouts.nim` | gitCleanExcludePattern leaves '*' unescaped | `` if ch in {'*', '?', '[', ']', '\\', ' '}: `` | `` if ch in {'?', '[', ']', '\\', ' '}: `` | survived | killed by `t_nested_checkouts_are_found_and_excluded_by_exact_pattern` — red case: the exclude pattern is anchored, escapes glob characters and spaces, and ends in a slash |
| NC03 | `nested_checkouts.nim` | gitCleanExcludePattern drops the trailing slash | `` result.add('/') `` | `` discard `` | survived | killed by `t_nested_checkouts_are_found_and_excluded_by_exact_pattern` — red case: the exclude pattern is anchored, escapes glob characters and spaces, and ends in a slash |
| NC04 | `nested_checkouts.nim` | nested checkout inside a submodule reported relative to the submodule | `` result.add(relSlash(path, tree)) `` | `` result.add(relSlash(path, owner)) `` | survived | killed by `t_nested_checkouts_are_found_and_excluded_by_exact_pattern` — red case: a hand-made clone is reported; the tree's own submodule is not, but a clone inside it is |
| NC05 | `nested_checkouts.nim` | walk descends into .git | `` if path.lastPathPart == ".git":⏎        continue `` | `` if false:⏎        continue `` | survived | survived — EQUIVALENT: the walk only reports a directory that has a `.git` entry; nothing in git's own `.git` layout (objects, refs, `modules/<name>`, `worktrees/<name>`) has one, so descending into `.git` costs time and reports nothing extra. |
| FF10 | `git_fast_forward.nim` | atomicFastForward does not clean additions a failed merge left | `` created.add(":(literal)" & path) `` | `` discard path `` | survived | killed by `t_atomic_fast_forward_refuses_unsafe_checkouts_and_restores_failures` — red case: an addition a failed merge left untracked is cleaned, though HEAD never moved |
| NC06 | `nested_checkouts.nim` | walk follows a symlinked directory | `` if kind != pcDir: `` | `` if kind notin {pcDir, pcLinkToDir}: `` | survived | killed by `t_nested_checkouts_are_found_and_excluded_by_exact_pattern` — red case: a symbolic link to a checkout is not followed, and a missing tree has none |
| GA01 | `git_actions.nim` | checkoutLinkRefusal accepts a link at the checkout path | `` if linkAtTarget and symlinkExists(extendedPath(target)): `` | `` if false: `` | survived | killed by `t_checkout_never_written_through_a_link` — red case: a link AT the checkout is refused, except to a clone |
| GA02 | `git_actions.nim` | checkoutLinkRefusal accepts a link above the checkout | `` containedPathRejection(target, checkoutLinkBase(target, cwd), act = "") `` | `` discard checkoutLinkBase(target, cwd)⏎  "" `` | survived | killed by `t_checkout_never_written_through_a_link` — red case: a link above the checkout is refused by name |
| GA03 | `git_actions.nim` | checkoutLinkBase walks the operator's workspace spelling | `` if strictlyInside(target, cwd): cwd `` | `` if false: cwd `` | survived | killed by `t_checkout_never_written_through_a_link` — red case: real directories all the way down are accepted, also below a workspace root spelled through the operator's link |
| GA04 | `git_actions.nim` | cloneStagingPath not hidden | `` head / ("." & tail & ".repro-clone-staging") `` | `` head / (tail & ".repro-clone-staging") `` | survived | killed by `t_checkout_never_written_through_a_link` — red case: a clone stages in a hidden sibling named after its target |
| GA05 | `git_actions.nim` | branchFetchRefspec not forced | `` "+refs/heads/" & branchName & ":refs/remotes/" & remoteName & "/" & `` | `` "refs/heads/" & branchName & ":refs/remotes/" & remoteName & "/" & `` | survived | killed by `t_checkout_never_written_through_a_link` — red case: the branch refspec is forced, so a rewritten upstream branch still refreshes |
| GT01 | `git_tool.nim` | hasGitEntry misses a .git file (worktree/submodule) | `` dirExists(entry) or fileExists(entry) or symlinkExists(entry) `` | `` dirExists(entry) or symlinkExists(entry) `` | survived | killed by `t_git_tool_scrubs_repository_env_and_quotes_input_files` — red case: a .git directory, a gitdir file and a link all make a checkout; nothing else does |
| GT02 | `git_tool.nim` | GIT_CONFIG_KEY_n not scrubbed | `` if key.startsWith(prefix): `` | `` if key == prefix: `` | survived | killed by `t_git_tool_scrubs_repository_env_and_quotes_input_files` — red case: repository-local variables are scrubbed, the config-pair family by prefix |
| GT03 | `git_tool.nim` | object-store env kept without preserveObjectStore | `` (preserveObjectStore and isGitObjectStoreEnvKey(key)) `` | `` (isGitObjectStoreEnvKey(key)) `` | survived | killed by `t_git_tool_scrubs_repository_env_and_quotes_input_files` — red case: repository-local variables are scrubbed, the config-pair family by prefix |
| GT04 | `git_tool.nim` | repository-local env never scrubbed | `` if not isRepositoryLocalGitEnvKey(key) or `` | `` if true or `` | survived | killed by `t_git_tool_scrubs_repository_env_and_quotes_input_files` — red case: repository-local variables are scrubbed, the config-pair family by prefix |
| GT05 | `git_tool.nim` | gitInputFileCommand input file unquoted | `` script.add(" < " & quoteGitShellWord(inputFile)) `` | `` script.add(" < " & inputFile) `` | survived | killed by `t_git_tool_scrubs_repository_env_and_quotes_input_files` — red case: an input file whose path has spaces and quotes reaches git as one word |
| CI01 | `clone_integrity.nim` | remote-tracking ref not classified refetchable | `` if name.startsWith("refs/remotes/"): brkRefetchable `` | `` if false: brkRefetchable `` | killed by `t_clone_integrity_reads_and_rewrites_a_stale_multi_pack_index` | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: a broken ref is classified by where it lives |
| CI02 | `clone_integrity.nim` | HEAD not classified lost commit | `` elif name.startsWith("refs/heads/") or name.startsWith("HEAD"): brkLostCommit `` | `` elif name.startsWith("refs/heads/"): brkLostCommit `` | killed by `t_clone_integrity_reads_and_rewrites_a_stale_multi_pack_index` | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: a broken ref is classified by where it lives |
| CI03 | `clone_integrity.nim` | isCorrupt ignores missing-object refs | `` if b.kind != brkRefetchable: return true `` | `` if b.kind == brkLostCommit: return true `` | killed by `t_clone_integrity_reads_and_rewrites_a_stale_multi_pack_index` | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: a tag naming a missing object is corruption, and described as such |
| CI04 | `clone_integrity.nim` | hasFindings ignores broken refs | `` r.index.stale.len > 0 or r.brokenRefs.len > 0 `` | `` r.index.stale.len > 0 `` | killed by `t_clone_integrity_reads_and_rewrites_a_stale_multi_pack_index` | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: only refetchable refs: a finding, but not corruption |
| CI05 | `clone_integrity.nim` | describeRefetchable silent for one ref | `` if refetchable.len > 0: `` | `` if refetchable.len > 1: `` | survived | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: only refetchable refs: a finding, but not corruption |
| CI06 | `clone_integrity.nim` | reflog note never shown | `` if b.reflogMessage.len > 0: `` | `` if false: `` | killed by `t_clone_integrity_reads_and_rewrites_a_stale_multi_pack_index` | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: a lost commit names the reflog's last entry when there is one |
| CI07 | `clone_integrity.nim` | MIDX pack-count mismatch accepted | `` if result.len != packCount: `` | `` if false: `` | survived | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: the PNAM chunk's names are read, and a header that disagrees is refused |
| CI08 | `clone_integrity.nim` | MIDX stale check ignores a missing .pack | `` if not fileExists(idx) or not fileExists(idx.changeFileExt("pack")): `` | `` if not fileExists(idx): `` | survived | killed by `t_clone_integrity_classifies_and_describes_findings` — red case: a pack that lost only its .pack makes the multi-pack-index stale |
| SI01 | `sibling_ignores.nim` | symlinked sibling gets a directory-only pattern | `` if symlinked: "/" & normalized `` | `` if false: "/" & normalized `` | killed by `t_workspace_sibling_ignore_set` | killed by `t_workspace_sibling_ignore_set` — red case: symlinked_checkout_uses_the_no_slash_form |
| SI02 | `sibling_ignores.nim` | tracked directory is ignored | `` if gitTracksPath(gitBin, workspaceRoot, key):⏎      return `` | `` if false:⏎      return `` | killed by `t_workspace_sibling_ignore_set` | killed by `t_workspace_sibling_ignore_set` — red case: tracked_directory_is_not_ignored |
| SI03 | `sibling_ignores.nim` | trailing blank lines not trimmed (not idempotent) | `` while remaining.len > 0 and remaining[^1].strip().len == 0: `` | `` while false: `` | killed by `t_workspace_sibling_ignore_set` | killed by `t_sibling_ignore_block_renders_and_reads_back` — red case: an existing file keeps its own lines, sheds trailing blanks and re-renders to itself |
| SI04 | `sibling_ignores.nim` | managedEntriesIn returns banner comments | `` if inside and line.strip().len > 0 and not line.startsWith("#"): `` | `` if inside and line.strip().len > 0: `` | survived | killed by `t_sibling_ignore_block_renders_and_reads_back` — red case: reading the block back yields the entries and not the banner |
| SI05 | `sibling_ignores.nim` | default exclude header not written | `` for line in GitDefaultExcludeHeader:⏎      remaining.add(line) `` | `` discard `` | survived | killed by `t_sibling_ignore_block_renders_and_reads_back` — red case: a new file starts with git's default header, then the block |
| SI06 | `sibling_ignores.nim` | unchanged file rewritten / changed=true | `` if hadFile and previous == rendered: `` | `` if false: `` | killed by `t_workspace_sibling_ignore_set` | killed by `t_workspace_sibling_ignore_set` — red case: regeneration_is_idempotent |
| SI07 | `sibling_ignores.nim` | declared '.' path considered | `` if rel.len == 0 or rel == ".": `` | `` if rel.len == 0: `` | survived | killed by `t_sibling_ignore_block_renders_and_reads_back` — red case: a declared '.' is the workspace root, never an entry |
| SC01 | `shared_clones.nim` | canonicalRemoteIdentity keeps a default port | `` if parts.port.len > 0 and parts.port != defaultPortForScheme(parts.scheme): `` | `` if parts.port.len > 0: `` | survived | killed by `t_remote_identity_folds_only_what_names_one_repository` — red case: the documented folds: scheme, .git, trailing slash, userinfo, host case, default port, empty segments |
| SC02 | `shared_clones.nim` | canonicalRemoteIdentity host case-sensitive | `` var authority = parts.host.toLowerAscii `` | `` var authority = parts.host `` | survived | killed by `t_remote_identity_folds_only_what_names_one_repository` — red case: the documented folds: scheme, .git, trailing slash, userinfo, host case, default port, empty segments |
| SC03 | `shared_clones.nim` | normalizeFetchUrl keeps an upper-case .GIT | `` if result.toLowerAscii.endsWith(".git"): `` | `` if result.endsWith(".git"): `` | survived | killed by `t_remote_identity_folds_only_what_names_one_repository` — red case: the documented folds: scheme, .git, trailing slash, userinfo, host case, default port, empty segments |
| SC04 | `shared_clones.nim` | canonicalLockFetchUrl keeps a non-numeric port | `` if not port.allCharsInSet(Digits): port = "" `` | `` discard `` | killed by `t_lock_fetch_url_is_canonical` | killed by `t_lock_fetch_url_is_canonical` — red case: odd but well-formed spellings |
| SC05 | `shared_clones.nim` | drive-letter path treated as a host | `` if url.len >= 2 and url[0] in {'a'..'z', 'A'..'Z'} and url[1] == ':': `` | `` if false: `` | killed by `t_lock_fetch_url_is_canonical` | killed by `t_lock_fetch_url_is_canonical` — red case: local remotes are written as spelled |
| SC06 | `shared_clones.nim` | isLocalRemoteSpelling slash/colon order inverted | `` slash >= 0 and slash < colon `` | `` slash >= 0 and slash > colon `` | killed by `t_lock_fetch_url_is_canonical` | killed by `t_lock_fetch_url_is_canonical` — red case: every network spelling of one repository is one URL |
| RR01 | `repo_relocation.nim` | isBoilerplatePath case-sensitive | `` if upper.startsWith(prefix): `` | `` if base.startsWith(prefix): `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: template files are boilerplate whatever their case; ordinary sources are not |
| RR02 | `repo_relocation.nim` | empty blob sample satisfied | `` sampled > 0 and present >= min(relocationBlobQuorum, sampled) `` | `` present >= min(relocationBlobQuorum, sampled) `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: the blob quorum is capped at the sample and never met by an empty one |
| RR03 | `repo_relocation.nim` | quorum not capped at relocationBlobQuorum | `` sampled > 0 and present >= min(relocationBlobQuorum, sampled) `` | `` sampled > 0 and present >= sampled `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: the blob quorum is capped at the sample and never met by an empty one |
| RR04 | `repo_relocation.nim` | empty canonicalSource relocates every path | `` if root.len > 0 and isAtOrUnder(path, root): `` | `` if isAtOrUnder(path, root): `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: a worktree inside the source moved with it; a neighbour sharing its prefix did not |
| RR05 | `repo_relocation.nim` | isAtOrUnder sibling-prefix | `` path == root or path.startsWith(root & DirSep) or `` | `` path == root or path.startsWith(root) or `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: a worktree inside the source moved with it; a neighbour sharing its prefix did not |
| RR06 | `repo_relocation.nim` | sameState ignores stashes | `` if a.stashes != b.stashes: `` | `` if false: `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: two captures differing only in their stashes are not the same state |
| RR07 | `repo_relocation.nim` | retainedSourcePath first suffix | `` var counter = 2⏎ `` | `` var counter = 1⏎ `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: the retained source is stamped in UTC and numbered from 2 when taken |
| RR08 | `repo_relocation.nim` | treeDifference ignores permissions | `` if modeA != modeB: `` | `` if false: `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: a different mode is a difference |
| RR09 | `repo_relocation.nim` | treeDifference ignores symlink targets | `` if targetA != targetB: `` | `` if false: `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: a symlink with another target is a difference |
| RR10 | `repo_relocation.nim` | treeDifference ignores same-size content changes | `` if not sameFileContent(a, b): `` | `` if false: `` | survived (no test imports the module) | killed by `t_repo_relocation_verifies_the_copy_before_setting_the_source_aside` — red case: same size, different bytes: the content difference is named |
| EV01 | `evidence.nim` | SSZ encodes isClean as isPublished | `` isPublished: (if value.isPublished: 1'u8 else: 0'u8), `` | `` isPublished: (if value.isClean: 1'u8 else: 0'u8), `` | survived (no test imports the module) | killed by `t_workspace_vcs_evidence_round_trips_and_refuses_malformed_envelopes` — red case: every field survives the SSZ envelope and the JSON inspection form |
| EV02 | `evidence.nim` | trailing bytes after the SSZ payload accepted | `` if pos + int(payloadLen) != bytes.len: `` | `` if pos + int(payloadLen) > bytes.len: `` | survived (no test imports the module) | killed by `t_workspace_vcs_evidence_round_trips_and_refuses_malformed_envelopes` — red case: trailing bytes after the declared body are refused, and so is a short body |
| EV03 | `evidence.nim` | unknown schema version accepted | `` if schemaVersion != WorkspaceVcsEvidenceSchemaVersion: `` | `` if false: `` | survived (no test imports the module) | killed by `t_workspace_vcs_evidence_round_trips_and_refuses_malformed_envelopes` — red case: another schema version is refused |
| EV04 | `evidence.nim` | non-boolean isClean byte accepted | `` if value.isClean > 1'u8: `` | `` if false: `` | survived (no test imports the module) | killed by `t_workspace_vcs_evidence_round_trips_and_refuses_malformed_envelopes` — red case: a boolean byte that is neither 0 nor 1 is refused |

## Equivalent mutants

* **VA13** (`containedPathRejection` without its final realpath
  containment check). On this filesystem every target the lexical walk
  admits -- the root beneath the anchor, no `..`, and no symbolic link from
  the anchor down to the parent -- also resolves inside the resolved root.
  The check differs only when a link is swapped in between the walk and the
  resolve (a race) or under a bind mount, and neither can be tested here
  without timing or privileges. It is defence in depth, and it stays.
* **NC05** (the nested-checkout walk descends into `.git`). The walk
  reports only a directory that has a `.git` entry, and nothing in git's own
  `.git` layout (objects, refs, `modules/<name>`, `worktrees/<name>`) has
  one. Descending costs time and reports nothing extra.

## Re-measured legs

`EV01`–`EV04` were measured once more after
`t_workspace_vcs_evidence_round_trips_and_refuses_malformed_envelopes` had
its helper-only assertions inlined (so that `check_vacuous_test_cases.py`
can see them). All four went red again, on the cases named above.
