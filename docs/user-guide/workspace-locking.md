# Workspace Locking: Public, Team, and Personal Tiers

When your workspace has more than one repository, reprobuild records the
exact revision of each one in a **lock**, so that you (and your
teammates) can reproduce the same workspace later or on another machine.
This page is the task-oriented guide to setting locking up: choosing a
scheme, wiring a team or personal tier, reading your resolved config,
and recovering when a push is refused.

If you only ever build a single public repository, you do **not** need
this page — locking works out of the box (see
[Choosing a scheme](#choosing-a-scheme) below). Come back when you add a
private team repo or a personal side-repo to the mix.

Everything you need in order to use locking is on this page; `repro locking explain` reports the resolved tier and backend for
every repo, and which configuration layer decided it.

## The mental model: tiers and backends

Every repo in a workspace resolves to exactly one **tier**:

- **public** — anyone who clones the repo can see it.
- **team** — shared within your team/company, but not public.
- **personal** — only you use it (a side-repo, a scratch fork).

Each tier's lock lives in its own **durable backend**:

| Tier | Where its lock lives | Who can read it |
|---|---|---|
| public | the in-repo committed `repro.lock`, pushed with your code | anyone who clones the repo, including the git server |
| team | a shared private manifests repo (or any configured backend) | teammates with access to that backend |
| personal | a private manifests repo **you** create and push to | only you |

### The tier-isolation guarantee, in plain terms

**A repo's revision (its SHA) never crosses a visibility boundary.** A
personal repo's SHA never lands in a team backend; a team repo's SHA
never lands in the public `repro.lock`. This is *structural*, not a
matter of discipline: a repo's tier is decided by **which configuration
layer names it**, and the public layer simply never names a private
repo — so the public `repro.lock` *cannot* reference one. You get the
guarantee for free by declaring each private repo in the right
configuration layer.

## Choosing a scheme

Pick the smallest scheme that fits your workspace.

### Public-only (the default — nothing to configure)

A workspace of public repos needs **no configuration at all**. Each
repo's public dependencies are pinned in its own committed `repro.lock`,
which is committed and pushed with the code. This is the only tier a
config-free workspace has, and it is what every public repo gets for
free.

If that describes you, stop here.

### Add a team tier

Choose this when some repos in the workspace are shared within your
team/company but must not appear in a public lock. You point the **team
tier** at a shared backend — typically a private manifests repo. Two
equivalent ways to declare it are described in
[The team-tier workflow](#the-team-tier-workflow).

### Add a personal tier

Choose this when you have a repo only *you* use and want its revisions
pinned and restorable across your own machines, without exposing it to
teammates. You point the **personal tier** at a private manifests repo
you own. See [The personal-tier workflow](#the-personal-tier-workflow).

You can mix all three in one workspace — see the
[worked example](#worked-example-a-mixed-workspace) at the end.

## The configuration form

All locking configuration is authored in a `reprobuild.config.v1` TOML
file. Routes and `apply_if` bindings are authored as **inline-table
arrays** — `route = [{ ... }]` and `apply_if = [{ ... }]`. Do **not**
use the `[[double-bracket]]` array-of-tables form; the pinned TOML
parser rejects it for these nested arrays.

A `[locking] route` entry maps a tier to the backend that holds that
tier's lock:

```toml
schema = "reprobuild.config.v1"

[locking]
route = [
  { visibility = "team", backend = "git-checkout", path = ".repo/manifests-team", repos = ["acme-internal", "acme-shared"] },
]
```

- `visibility` — the tier: `public` | `team` (or `org`) | `personal`
  (`private` is accepted as a synonym for personal).
- `backend` — one of `committed-file`, `git-checkout`, `git-notes`,
  `separate-branch`, `external-cli`.
- `path` — the backend location (for `git-checkout`, the manifests-repo
  root; relative paths resolve against the workspace root).
- `program` — the program for an `external-cli` backend.
- `repos` — the repos this route governs, named by repo name or path.
  **Because a route names them, those repos belong to this route's
  tier** — this is the tier-by-layer rule that makes tier isolation
  structural.

### Where config files live (the layers)

Configuration composes from layers, in increasing precedence:

1. **Built-in default** — every public repo, public tier, committed
   `repro.lock`. No file.
2. **System config** (IT-maintained) — `/etc/reprobuild/config.toml`
   (override with `REPROBUILD_SYSTEM_CONFIG`; `%PROGRAMDATA%\reprobuild\config.toml`
   on Windows).
3. **User dotfiles** — `~/.config/reprobuild/config.toml` (override with
   `REPROBUILD_USER_CONFIG`).
4. **Parent workspace repo** — a `repro-workspace.toml` `[locking]`
   table in a shared `repro-workspace` repo.
5. **VCS-private local metadata** — `<git-common-dir>/repro/config.toml`
   (override with `REPROBUILD_VCS_PRIVATE_CONFIG`). Never tracked, never
   pushed — like `.git/config` or `.git/info/exclude`.

A repo's tier is an **output** of composing these layers, not a field
stamped on the repo. Layers naming different repos union; a
higher-precedence layer may refine the *backend* for a repo within the
same tier; but moving a repo *across* tiers between layers is a loud
error (it would break tier isolation).

### The `apply_if` directive

`apply_if` is a path-scoped binding — "for any workspace checked out
under folder X, apply this configuration." It is modeled directly on
Git's conditional includes (`[includeIf "gitdir:~/work/"]`). This is how
the system and dotfiles layers scope their routes to the right
workspaces:

```toml
schema = "reprobuild.config.v1"

apply_if = [{ under = "~/work/acme/", config = "team-routes.toml" }]
```

`under` matches as a normalized path-prefix: the workspace activates the
binding when its path equals `under` or is nested under it. The
referenced `config` file contributes its `[locking] route` entries.
"Team via IT system config" and "personal via dotfiles" are the **same
mechanism at different scopes** — a system `apply_if` under a broad org
path versus a user `apply_if` under a personal-projects path.

## The team-tier workflow

There are two first-class ways to obtain a team tier. Pick whichever
fits how your team already works.

### Form A — a parent `repro-workspace` repo

If your team already shares a workspace repo (the star topology),
declare the team routes in its `repro-workspace.toml` (layer 4):

```toml
# repro-workspace.toml (committed in the shared repro-workspace repo)
schema = "reprobuild.workspace.settings.v1"
[locking]
route = [
  { visibility = "team", backend = "git-checkout", path = ".repo/manifests-team", repos = ["acme-internal", "acme-shared"] },
]
```

Every teammate who checks out the workspace inherits the team route.
The team repos' locks are written as `locks/<project>/<repo>/<sha>.toml`
into the shared `git-checkout` backend and pushed on a passing
`repro push`.

### Form B — IT/system `apply_if` (team without a workspace repo)

If your team does **not** want a shared workspace repo, IT ships the
route through the system config layer instead. On each managed machine,
`/etc/reprobuild/config.toml` (layer 2) carries an `apply_if` scoped to
the org's projects path:

```toml
# /etc/reprobuild/config.toml (IT-maintained, on every managed machine)
schema = "reprobuild.config.v1"
apply_if = [{ under = "/work/acme/", config = "/etc/reprobuild/acme-team-routes.toml" }]
```

```toml
# /etc/reprobuild/acme-team-routes.toml
schema = "reprobuild.config.v1"
[locking]
route = [
  { visibility = "team", backend = "git-checkout", path = "/srv/acme/manifests-team", repos = ["acme-internal"] },
]
```

Any workspace checked out under `/work/acme/` now has a team tier — with
**no workspace repo at all**. This is a fully supported shape.

## The personal-tier workflow

The personal tier is designed so that once your dotfiles are set up, a
personal repo's participation restores on any of your machines with **no
per-repo manual step**.

**Step 1 — create a private manifests repo** you own and can push to
(e.g. a private git repo on your own account). This is the durable
backend where your personal locks live.

**Step 2 — declare a personal route** in a config file, pointing at that
backend:

```toml
# ~/dotfiles/reprobuild/personal-routes.toml
schema = "reprobuild.config.v1"
[locking]
route = [
  { visibility = "personal", backend = "git-checkout", path = "~/.repro/personal-manifests", repos = ["my-scratch-fork"] },
]
```

**Step 3 — bind it via a dotfiles `apply_if`** in your user config
(layer 3), scoped to where you keep personal projects:

```toml
# ~/.config/reprobuild/config.toml
schema = "reprobuild.config.v1"
apply_if = [{ under = "~/projects/", config = "~/dotfiles/reprobuild/personal-routes.toml" }]
```

**Step 4 — sync your dotfiles, and everything else is automatic.** Any
workspace under `~/projects/` that contains `my-scratch-fork` now pins
it to your personal backend. On a passing `repro push`, the personal
lock is written to your private manifests repo.

### Restoring a workspace on a new machine

This is the capability the two-plane design exists to deliver. On a
fresh machine:

1. **Sync your dotfiles** (which carry the personal route from step 3).
2. Clone the workspace and run `repro sync`.

Reprobuild reads the **configuration** from your synced dotfiles (the
`apply_if` route) and the **lock data** from your pushed private
manifests repo, and reconstructs the workspace **at the locked
revisions** — not the latest branch tip. No per-repo manual step is
needed: the config plane comes from dotfiles, the durable lock comes
from the pushed backend, and the two together restore the exact state.

If you skip the dotfiles sync (no route) *or* never pushed the lock (no
durable data), the repo falls back to its branch tip instead of the
locked revision — both halves are load-bearing.

## Reading your config: `repro locking explain`

To see how each repo in the current workspace resolved — its tier, its
backend, and **which configuration layer declared it** — run:

```console
$ repro locking explain
repro locking explain — resolved (tier, backend) per repo:
  acme-app (apps/acme-app): tier=public backend=committed-lock layer=built-in default
  acme-internal (libs/acme-internal): tier=team backend=git-checkout layer=parent-workspace-repo [repro-workspace.toml]
  my-scratch-fork (vendor/my-scratch-fork): tier=personal backend=git-checkout layer=dotfiles [~/dotfiles/reprobuild/personal-routes.toml]
```

Add `--json` for the machine-readable `reprobuild.locking-explain.v1`
form (one `{repo, path, tier, backend, layer, source}` object per repo).

Use this whenever a repo isn't landing in the tier you expect: the
`layer` column tells you which file to edit.

## Recovering from a refused push

`repro push` runs the client `pre-push` gate. Most refusals name the
offending repo, its tier, its backend, and a copy-pasteable next step.
The gate reports independent blockers together, so a history refusal does not
hide stale sibling pins that also need attention. The console output and the
structured check report include each refusal. Invalid workspace identity or
push protocol still stops checks that depend on it. Refused pushes do not
create, refresh or publish locks.
Here is what each one means.

### Certificates travel through the pre-push hook

[Test Certificates](test-certificates.md) covers the whole workflow; this section
is what it means for a push.

A gateway that requires test certificates reads them from git notes on the
pushed tree. It has no access to your local certificate store. The managed
`pre-push` hook gets them there: before the publication gate reports, it runs
the hook body of the
[`test_certificates`](https://github.com/metacraft-labs/test-certificates-tools)
library linked into `repro`. That publishes the store's certificates for the
commits the push introduces and pushes
`refs/notes/test-certificates/certificates` to the same remote, so the notes are
on the remote when the gateway judges the branch update. You do not need to
install anything.

`repro test` and `repro certify` only write the store: reprobuild writes no git
notes itself. `repro push` has no notes step either, because its own `git push`
runs this hook, and it prints the hook's `repro hooks: certificates:` lines and,
when a push fails, what the remote or a hook said.

The hook carries only what a push introduces: commits the remote has not got, as
far as your clone can tell. Two cases therefore carry nothing, however many
certificates the store holds:

- a certificate issued after its commit was published. `repro push` reports that
  member as `already-published`, runs no hook, and says the certificate is not in
  the local notes;
- a new branch at a commit a remote-tracking ref already reaches. A gateway at
  `required` refuses it unless the tree already has a note, and says what to run.

In both, publish and push the notes yourself, then push again if you were refused:

```sh
test-certificates notes publish <commit>
test-certificates notes push <remote>
```

`test-certificates` is the executable of the same library, and `repro` does not
install it: `nix run github:metacraft-labs/test-certificates-tools -- notes publish
<commit>` runs it without installing anything.

The hook never fails your push:

| Situation | What you see | What the gateway sees |
| --------- | ------------ | --------------------- |
| No certificate in the store for these commits | `nothing to propagate` | No note |
| The remote refuses the notes ref, or does not answer within the time budget | `NOT fully propagated`, with the reason | Whatever arrived before it stopped |
| An invalid `testCertificatesScope` declaration | `NOT fully propagated`, with the reason | No note |
| `TEST_CERTIFICATES_HOOK=off git push …` | A line saying it was not propagated | No note |
| `git push --no-verify` | Nothing: every `pre-push` hook is skipped | No note |

The time budget defaults to 60 seconds. `TEST_CERTIFICATES_HOOK_TIMEOUT` changes
it, in whole seconds, and it cannot be switched off. A gateway at `required`
refuses a push whose tree has no note, and says the note is missing rather than
asking you to certify again. A later ordinary push of the same
commit carries it, because a refused push introduced nothing on the remote.

`repro health` reports problems in that configuration in its
`certificate-propagation` row: an invalid scope declaration, a
`testCertificates.notesRef` other than the default, which sends notes to a ref
gateways do not read, `TEST_CERTIFICATES_HOOK=off` left set in the environment,
or a certificate store with no root it can resolve.

### Refreshing hooks after a protocol mismatch

The generated dispatcher, managed hook body, and `repro` CLI use hook
protocol v2 as one executable contract. If any one of them is older or only a
partial hook refresh landed, publication fails closed before the first source
repository is pushed. Refresh the complete hook pair and retry:

```console
$ repro hooks ensure --vcs <repo-or-workspace>
$ repro push --sync --rebase
```

If that command reports `refused-foreign-contract`, the installed hooks were
written by a different build of `repro`; see
[The hook does not recognize the `repro` it found](#the-hook-does-not-recognize-the-repro-it-found)
before re-anchoring them with `--re-anchor`.

If it reports `refused-checkout-through-link` for a repository, nothing was
written to that repository: its checkout path, a directory above it, or the
directory its `core.hooksPath` names inside its work tree is a symbolic link
or junction, and following it would write the hooks into a repository outside
the workspace. The other repositories are still wired and the command exits
non-zero. Remove or replace the link (it may be committed content), then run
the command again. `repro health` reports the same repositories in its
`vcs-hooks` row. A link that you made yourself at `.git/hooks`, an absolute
`core.hooksPath`, and a member that is a linked worktree are left working. A
managed hook file (`<hook>` or `<hook>.repro-managed`) that is a link is
replaced with the managed file and its target is left as it was.

Run the same `hooks ensure` command for a separately checked-out lock backend
named by the diagnostic. The command preserves existing user hooks; preserved
hooks run without Reprobuild's internal capability or legacy recursion marker
in their environment.

### The managed hooks do not run in a linked worktree

A **relative** `core.hooksPath` — typically `.git/hooks`, which the
`git-hooks.nix` installer writes — is resolved by Git against the top level
of whichever worktree is running the hook. In a linked worktree (`git worktree
add`, `repro branch`) `.git` is a *file*, so that path names nothing and Git
runs **no hooks at all** there: commits and pushes from the worktree bypass the
publication gate without a word.

Reprobuild reports it in three places. A commit or checkout in the repository
prints a `repro hooks: core.hooksPath in <repo> is the relative path …`
diagnosis and leaves the value alone (it is your git config, and you did not
run a hooks command). A `pre-push` from the main worktree rewrites the value,
or refuses the push when it cannot. And `repro health` reports the repository
as `PATH-UNSAFE` in its `vcs-hooks` row, after any `STALE` hooks and before any
shadowed or missing ones. The repair rewrites the value to the absolute path it
was meant to name, which every worktree then shares:

```console
$ repro hooks ensure --vcs <repo-or-workspace>    # or: repro health --fix
```

### The hook does not recognize the `repro` it found

A managed hook runs `$REPROBUILD_REPRO` when it is set, otherwise the `repro`
that installed it while that still exists, and otherwise whatever `repro` is on
`PATH` (hooks written by older builds skip the middle step). If that binary is
not the build the hook was generated by, the hook says so and stops rather than
letting an unidentified build speak for it:

```console
repro hooks: pre-push: the resolved 'repro' does not speak this hook's contract.
repro hooks:   resolved binary: /nix/store/…-reprobuild-0.1.3/bin/repro (resolved from PATH)
repro hooks:   hook contract:   reprobuild.managed-hook.v1.pre-push.…
```

This is worth reading closely, because the alternative is worse: an outdated
build that cannot read your current manifests refuses the push with a
diagnostic about *your files* — a TOML parse error in a file that parses
fine — and you spend the afternoon on the wrong suspect. `pre-push` refuses; a
commit hook prints the same block and still exits 0, because a hook has no
business failing a commit after the fact.

First rule out a stale dev shell. A direnv dev shell keeps serving the `repro`
it was built with until it is rebuilt, however current the workspace's pins
are now, so on a long-lived checkout the resolved binary is often *older* than
the one that wrote the hooks. Moving a pin is not the fix for that; rebuilding
the shell is:

```console
$ direnv reload    # or open a new shell
```

`repro health` shows this directly: its `hook-interpreter` row lists every
`repro` the workspace's shells resolve, by store path, and says which of them
refuse the installed hooks.

If the refusal survives that, there are two ways out. Point the hooks at the
binary you mean:

```console
$ REPROBUILD_REPRO=/path/to/current/repro git push
```

or re-anchor the hooks to it, so hook and CLI match again:

```console
$ /path/to/current/repro hooks ensure --vcs --re-anchor <repo-or-workspace>
```

Hooks that an earlier **release** of `repro` wrote need no flag. Each release
of `repro` knows the hooks every earlier release generated, so a plain
`repro hooks ensure` (including the one your shell runs on entry) replaces such
a hook with its own and reports it as `migrated-older-body`, naming the
release that wrote it:

```console
repro hooks: my-repo/pre-push: migrated-older-body: the installed body was written by reprobuild v0.2.27 through v0.2.29, an earlier release; replaced with this build's body.
```

For any other hook a different build wrote, `--re-anchor` is required. A plain
`repro hooks ensure` installs missing hooks and repairs displaced ones, but it
never replaces a hook it cannot tell is older: it leaves that hook as it is,
reports it as `refused-foreign-contract`, names both builds, and exits
non-zero. That keeps an out-of-date shell that runs `hooks ensure` on entry
from quietly replacing your hooks with its own older ones. A migration is
refused the same way as a `--re-anchor` replacement when the `repro` the new
hook would run (`REPROBUILD_REPRO`, when it is set) can service the installed
hook but not the new one.

Hooks installed by a current `repro` resolve the build that installed them
before anything on `PATH`, so a shell that puts a different `repro` first on
`PATH` does not change which build runs them. They fall back to `PATH` only
when the installing build no longer exists, for example after a Nix garbage
collection removed it. Hooks written by older builds still resolve
`REPROBUILD_REPRO` and then `PATH`, as described above.

Two releases of `repro` often generate exactly the same hook, so neither
counts the other as a different build. A plain `repro hooks ensure` from
either one, including the one a dev shell runs on entry, keeps the build the
hooks already name. The hooks' own repairs after a commit, merge or checkout
keep it too. While that build still exists, only `--re-anchor` moves the
hooks to another build. `ensure` reports such hooks as
`kept-installing-build`, names the build they stay with, and prints the
command that would move them. If the build they stay with cannot serve the
checkout (for example, it is too old to read the recipes the pre-push gate
compiles), the gate refuses and says which build it needs. Re-anchor to that
build, and the hooks stay with it whichever `repro` your shells resolve
afterwards.

The exception is a build of an earlier release. Before keeping the build the
hooks name, `ensure` asks it for its version (`version --json`). The build is
of an earlier release when the version it reports is not the running build's
own, and the running build descends from that release. Such a build is not
kept: the hooks are moved to the running build and reported as
`replaced-older-installing-build`, naming the build they left and its
release. A later release can therefore move your hooks off a build whose bugs
it fixed, and the first `ensure` it runs is enough; a dev shell entry runs
one. The hooks' own repairs after a commit do the same only when the later
build is the one running them, that is when `REPROBUILD_REPRO` names it:
otherwise a hook runs the build it is anchored to, and that build does not
replace itself. A build that keeps installing builds this way never moves
hooks off a newer build or one of its own release. Builds released before
this behaviour existed still put their own path into any hook they repair.

Until something moves them, the hooks also tell you which build ran. When the
commit-time lock refresh is run by the build your hooks are anchored to and
that is not the `repro` on your `PATH`, it prints one line naming both builds
and the `--re-anchor` command that would switch the hooks to the one on
`PATH`, if that is the build the repository should run. It prints nothing
when `REPROBUILD_REPRO` is set. The pre-push gate already names the build
that produced its verdict. Hooks installed by `repro` 0.2.31 kept running
0.2.31's commit-time lock writer from a shell whose `PATH` named another
build. That writer deleted the whole `deps` block of a lock written in the
newer layout and committed the deletion, and nothing said which build had
run.

Independently of which build runs it, a commit-time lock refresh now refuses
to write a lock with fewer `deps` records than the one it replaces
(`repro-lock refused-invalid-rewrite`), because a refresh never removes a
dependency.

Relatedly, when a dispatch *does* run and fails, the hook names the binary that
produced the failure and where it came from. If a refusal surprises you, check
that line first.

### A dependency is unpublished

A raw `git push` may publish the current repository's exact clean `HEAD` when
Git proposes one well-formed fast-forward branch update to the configured
remote. It does not make an unpublished dependency publishable. Use
`repro push` to publish the dependency closure in dependency-first order:

```console
$ repro push --sync --rebase
```

When repository dependencies form a cycle, `repro push` preflights the exact
clean commits and publishes that component together in a deterministic order:
a member whose committed lock pins another member's new commit is pushed after
that member, and otherwise the manifest's declaration order applies. Each hook
still checks the lock pins and other publication policies. A raw
`git push` cannot authorize the other unpublished members of the component.
If a later member fails, the command reports the published prefix and the
remaining work; fix the cause and retry.

Unrelated repositories outside that closure do not block the operation.

### A source push succeeded but a later step failed

`repro push` is resumable, not all-or-nothing. If a later repository or lock
backend refuses the operation, earlier source commits remain published. The
text and JSON reports name the stopped repository/stage, retain the successfully
published prefix, show any verified local-only lock-backend `HEAD`, and provide
the retry command. Fix the named cause and run that command; Reprobuild treats
the published prefix as no-ops and continues in dependency order.

If the report says an expected lock record was never created, a retry alone
does not synthesize it. Run the exact `repro workspace lock ...` command in the
report and then retry `repro push`. If a prior attempt committed a valid
lock-only chain locally but failed to push it, retry verifies every commit and
record before resuming an ordinary fast-forward backend push. Dirty, divergent,
or non-lock history is left untouched for manual inspection.

If the managed backend hook observes a destination change after Git advertised
it, publication uses the same bounded, verified recovery as a non-fast-forward
race. Integrity and workspace-policy refusals remain failures.

### `lock-backend-unreachable` (team or public backend down)

> `team repo 'acme-internal' could not be published to its git-checkout
> backend at .repo/manifests-team (push rejected: no upstream); make the
> backend reachable and re-run \`repro push\``

Your push touched a repo whose **team** (or public) backend could not be
written. Teammates depend on that backend, so the push is **refused
(exit 2)**. Remedy: make the backend reachable (fix the remote, restore
network, grant access), then re-run `repro push`.

### Personal backend unreachable — a WARNING, not a refusal

> `personal lock backend git-checkout at ~/.repro/personal-manifests is
> unreachable; personal repo 'my-scratch-fork' participation was not
> recorded — run \`repro workspace lock --workspace-root=<root>\` when it
> is reachable`

Your **personal** backend was unreachable. Because it is *your own*
backend and only you depend on it, this is a **warning — the push still
succeeds (exit 0)**. Your personal participation just wasn't recorded
this time; run `repro workspace lock` once the backend is reachable to
re-pin it. It never blocks your push to a public or team repo.

### Which lock verb? `repro workspace lock` vs `repro lock refresh`

Reprobuild has **two** lock artifacts, and they are not interchangeable.
A refusal names the verb for the artifact it is about; run the other one
and it will fail no matter how often you retry.

| Artifact | What it is | Re-pin it with |
|---|---|---|
| Committed lock | `repro.lock` at a repo root, schema `reprobuild.solved-graph-lock.v3` (v2 still read), solved from a recipe's solver inputs | `repro lock refresh [<path>]` |
| Workspace lock | `locks/<project>/<repo>/<sha>.toml` inside a tier's backend (a git-checkout manifest store, an external DB, …) | `repro workspace lock [<project>] [--workspace-root=PATH]` |

`repro lock refresh` needs solver inputs. Run at a workspace root that
has none it answers `no solver inputs found for <path> (expected a
compiled repro.lock-adjacent recipe, a repro.solver sidecar, or pass
--inputs <file>)` and exits 1 — so it is never the answer to a
team/personal backend record.

`repro lock refresh` re-observes each sibling from its checkout, but it
**never moves a committed pin backward silently**. When a sibling's
checkout is behind the revision the lock already pins, has diverged from
it, or lacks the pinned commit, the refresh writes nothing and exits 4,
naming the sibling, both commits, the checkout and the command that
brings it forward (`git -C <sibling> merge --ff-only …`, `repro ws sync
<project>`, or a fetch). A deliberate downgrade, or a move onto another
line of the sibling's history, is spelled out:
`repro lock refresh <path> --allow-pin-regression=<sibling>[,<sibling>…]`
(or `REPRO_ALLOW_PIN_REGRESSION=<sibling>`, the same variable the
`pre-commit` re-pin honors).

The managed `pre-commit` hook judges "backward" against the pin the lock
already carries, not against the checkout. When a sibling's checkout is
behind that pin, has diverged from it, or lacks the pinned commit, the hook
**keeps the pin**: the `repro.lock` entry (and the `flake.lock` node of the
same sibling) is committed exactly as the lock records it, and the commit
proceeds. A checkout older than the pin gives the hook nothing to advance
to, and keeping the pin moves nothing — which matters when several projects
share one workspace root and the sibling checkouts sit at another project's
older pins. The hook prints one notice per kept sibling, on stderr and as a
`repro-lock kept-pin:` line in `.repro/build/reports/pre-commit-lock.log`,
naming the sibling, the distance, both commits, the command that brings the
checkout forward, and
`REPRO_ALLOW_PIN_REGRESSION=<sibling> git commit --amend --no-edit`, which
runs the hook again over the commit just made and records the checkout's
revision in it when the downgrade is deliberate. Siblings that are ahead of their pins still advance in the same
commit. The push gate still compares the committed pins with the sibling
checkouts.

A pin records the commit and nothing about
branches: no `ref`, so neither a local-only branch name nor which published
branch contains the commit. Which branches a remote publishes is a fact
about your clone's remote-tracking refs, and recording it made two clones
write different bytes for the same pins and made publishing a sibling
rewrite its dependents' locks. Whether a pinned commit is published is
checked when you push. A lock written by an older `repro` may still carry a
`ref` for each entry; it is ignored, and dropped the next time a pin in that
lock is rewritten.

Refresh also names every sibling pin it removes, including pins in HEAD's
committed lock that a previous working-copy refresh already removed. The
report gives the pinned revision and the manifest checkout revisions whose
resolved `depends` closure no longer names the sibling.

Before writing, refresh checks local remote-tracking refs for the flat
manifest checkout and configured manifest layers. A manifest that lacks
commits already fetched from its upstream gets a warning naming both
revisions and `repro sync` as the remedy; refresh does not fetch or move
manifest checkouts itself. If committed sibling pins would disappear while
any manifest is known behind (including divergence), refresh leaves the lock
untouched and exits 6. To proceed deliberately, pass
`--allow-stale-manifest`; the warnings still appear. An intentional removal
using current manifests succeeds and still reports the removed pins.
`--json` puts a single report on stdout with `droppedPins` and
`behindManifests` arrays, including on this refusal; diagnostics stay on stderr.

A committed lock is solved for one platform, recorded as its `platform`
(for example `amd64-linux`). The solve reads the recipe as it evaluates on
the host, so a host of another platform cannot redo that solve, and
re-solving there would replace it with the host's own. On such a host,
`repro lock refresh` therefore **re-pins sibling revisions only**, exactly as
the managed `pre-commit` hook does. It re-observes each sibling the lock
pins, adds develop-set siblings the lock does not carry yet, and removes
nothing. It leaves `platform`, `packages`, `inputs_digest` and the lock's own
entry as committed. It says so before it writes. The pin-regression gate
(exit 4) applies as it does to a full refresh. `--repin`, `--provisioning`,
`--strategy` (and `--lowest` / `--highest`), `--inputs` and `--registry` shape
a solve, so on such a host they exit 2 and write nothing. To re-solve
anyway, refresh on a host of the lock's platform, or pass
`--platform=<host platform>` to re-target the lock to this host on purpose.

`repro lock refresh` also **refuses to write a lock from an incomplete
solve**. A recipe's `uses:` pulls sibling recipes into the solve
transitively; when a `uses:` names a develop-set sibling (a repo the
workspace declares at a path `uses:` discovery can reach, even when the
project containing it is not enabled in this workspace, or one the
committed lock already pins) whose recipe the refresh cannot read — the sibling is
not checked out, or is checked out where `uses:` discovery does not find
it — that recipe's version constraints would be missing from the solve,
and the lock would pin versions the next build in a complete workspace
refuses. The refresh then writes nothing, exits 5, and names the sibling,
the recipe whose `uses:` reaches it, and where it was expected. Check the
sibling out (`repro sync`, or `repro ws enable` the project that declares
it) and refresh again. A sibling checked out without any recipe declares
no constraints and is not a reason to refuse. `repro lock solve` without
`--write` prints the same finding as a warning.

**A sibling that CI only clones belongs in `pinned:`, not `uses:`.** The
clone steps of CI take each sibling's revision from the committed `repro.lock`
and refuse one it does not pin. A repo that clones a sibling just to run a
test harness against it can name it in a `pinned:` block of its `package`:

```nim
package consumer:
  pinned:
    "codetracer"
```

`repro lock refresh` then records the sibling like any other (its commit and
integrity, as a direct dependency of your repo), without compiling the
sibling's `repro.nim` and without recording the sibling's own dependencies,
which `uses:` would. If the sibling is not checked out and the committed lock
does not pin it, the refresh refuses, names it and writes nothing. The
pre-push gate derives the same set, so a lock that still pins a sibling the
recipe no longer names is reported as stale.

**A repo that shares a tool's name does not provide that tool.** `uses:`
discovery looks for a sibling recipe in two places only: at
`<ancestor>/<selector>` for each directory above the recipe, and at a
develop override registered for the selector (`repro develop`). Those are
the ways to say that a sibling provides a tool. A workspace can still
declare a repo whose name equals a tool selector while keeping it
elsewhere, for example a Nim compiler fork declared as `nim` but checked out
at `codetracer-nim`, beside recipes that declare the Nim tool with
`uses: "nim"`. Such a repo is not what the selector means. That holds even
when the committed lock pins a repo of that name, as an older lock may.
`repro lock refresh` does not count the pin as a sibling and drops it,
naming it on stderr. The pre-push gate reports a lock that still carries it
as stale. `repro build` resolves the selector as the tool it is, instead of
building and splicing the repo. Outside a workspace nothing says where a
repo is kept, so the committed lock's pin is taken as written.

#### `ELockConflict`: re-pin one package, not the whole lock

A committed lock is a pin, so a build refuses with `ELockConflict` when
the recipe now declares a range the lock's version does not satisfy. The
usual cause is a **new** constraint: a `uses:` line added to the project,
or a sibling it consumes, after the lock was written. A sibling consumed
as a pure-Nim-source library counts: this project's compiler compiles
its modules, so its toolchain floor (`nim >=2.2 <3.0`) binds this lock.
When the declaring package belongs to such a sibling, the diagnostic
says it is a **cross-repo producer**, so look for the constraint in that
repo's recipe, not in yours.

The first remedy the diagnostic names is the targeted re-pin:

```
repro lock refresh --repin=<package>[,<package>…]
```

It re-solves only the named packages and holds every other entry. The
solve runs with every other committed package version and variant value
supplied as a hard pin, the same pins a build applies. The written lock
differs from the committed one only in the named packages' `packages`
entries, plus **added** entries for packages the lock did not record yet
(a newly declared producer's own package, for example). It never changes
or removes another entry. Sibling revision pins (`deps`) already in the
lock, provisioning records and the certificate-policy snapshot are carried
forward; a sibling the lock does not pin yet (the newly declared producer
itself) is added at the revision the solve saw. The one
`deps` entry it rewrites is the repo's own (marked `self = "true"`), which records
the tree the lock was solved from.

- When another held pin **also** contradicts a declared range, the
  re-pin fails with that pin's `ELockConflict` and writes nothing. Add
  that package to `--repin` and run it again. The flag never re-solves a
  package you did not name.
- It needs a committed lock and package names the solve actually has.
  If either is missing it exits 2 and writes nothing.
- The incomplete-solve refusal (exit 5) applies as it does to a full
  refresh.
- `--repin` never moves a sibling revision pin, even for a name that is
  both a package and a sibling: it re-solves that name's `packages` entry
  and holds its `deps` revision. So the pin-regression gate (exit 4) does
  not run, and nothing is reported as moved. For each held sibling whose
  checkout is somewhere else, and each sibling you named, the refresh
  prints a line saying the pin was held and giving the command that moves
  it: `repro lock update <sibling> --to=<revision>`, with
  `--allow-pin-regression=<sibling>` when the checkout is behind or has
  diverged. `--allow-pin-regression` allows nothing here and is reported as
  ignored. With `--provisioning` the whole lock is re-solved, and the gate
  applies as it does to a full refresh.

A full `repro lock refresh` (every version pin and every sibling
revision pin re-solved) and relaxing the declared constraint are still
available. Use them when that is the change you want.

**When the producer's checkout is not at its pin.** A lock-pinned
producer's ranges come from the checkout of it that the build finds
beside your project, and that checkout may be at another revision than
the one your lock pins. A checkout that is behind can still declare a
floor that the pinned revision has dropped. In that case the conflict
does not mean your lock is wrong, and the diagnostic says so. It names
the checkout, its HEAD and the pinned revision, and its first remedy is
to bring the checkout to the pin:

```
git -C <checkout> checkout --detach <pinned revision>
```

You can also place a checkout at that revision beside your project. Run
the targeted re-pin only if the conflict remains once the checkout is at
the pin. Running it first would change a correct lock to fit a checkout
your lock does not name.

`repro workspace lock` resolves a bare invocation against the **current
directory**, with no upward search. The gate speaks from inside the
pushed repo, so its remedies spell out `--workspace-root=` and can be
pasted as printed.

### An intended upgrade: `repro lock update`

```
repro lock update <dependency> [--to <rev>] [--repo-root=<dir>]
                  [--allow-pin-regression=<name>[,<name>…]]
```

A recipe states a **constraint** and a lock records a **resolution**: a
`repro.nim` `uses:` range or exact version against a `repro.lock` entry,
a `flake.nix` input URL (a branch, or an exact `rev=<sha>` /
`github:o/r/<sha>`) against a `flake.lock` node. The managed `pre-commit`
hook re-pins resolutions from your sibling checkouts on every commit, but
it **never rewrites a constraint**: when an exact pin (or a range) excludes
the revision a sibling is at, it refuses the commit and names this
command, because only you know whether the newer checkout is an upgrade or
an experiment. A `repro test` or `repro certify` run that issues a test
certificate refreshes both locks before its tests with the same writers and
the same rules; where the hook would refuse the commit, that run writes
nothing and issues no certificate, and its tests still run.

`repro lock update` is that upgrade, in one step and for both systems:

- **The dependency** may be named by its `flake.nix` input name, its
  `repro.lock` dependency name or its workspace repo name. All of them must
  mean one repository, identified by canonical URL (`github:o/r`,
  `git+https://github.com/o/r` and `https://github.com/o/r.git` are one
  repository). A sibling repository is also its checkout: an input that
  reads the checkout as `git+file:../<sibling>` (or the absolute
  `git+file:///…` spelling) is the same repository as a `repro.lock` entry
  fetching it by URL. A relative path is read from the directory of the
  `flake.nix` that declares it. A `path:` input reads a directory's files
  and records no revision, so it is not a resolution this command moves. A name that means two repositories is
  refused with every candidate; name one as `input:<name>`, `dep:<name>` or
  `repo:<name>`.
- **The target** is `--to <rev>`, a full commit id (40 or 64 hex digits;
  a ref or a short id is refused, because the value reaches `git`);
  else the sibling checkout's `HEAD`; else, for a flake input that
  follows a branch, the tip nix resolves. A `repro.lock`
  dependency entry with no checkout needs `--to`: the entry records a
  checkout's revision, and the solver selects package versions, never a
  dependency's revision.
- **Every resolution moves**: each `flake.lock` root input and each
  `repro.lock` dependency entry of that repository.
- **An exact pin that excludes the target is rewritten** in whichever recipe
  states it. In `flake.nix` the revision in the input's URL changes and
  nothing else in the file does; the node is then re-locked through nix
  (`nix flake update <input>`), which is what computes its new `narHash`. In
  `repro.nim` an exact `uses:` version is replaced by the version whose
  producer `versions:` entry maps to the target; if none does, the command
  refuses (exit 3) and asks you to add that entry.
- **A pin you removed is finished for you.** To switch a `flake.nix` input
  from an exact revision to a branch, remove the revision from its URL and
  run this command. nix keeps the removed revision in the node's
  `original.rev` until it re-locks the node, so the command re-locks it
  through nix (`nix flake update <input>`) and then moves it to the target
  like any branch-following input, under the same rules below.
- **A `uses:` range is never rewritten.** One that admits the target is left
  alone; one that excludes it is refused (exit 3), naming the line, because
  widening a range is the author's decision.
- **A pin never moves backward silently**: a target behind, or diverged
  from, a current resolution is refused (exit 4) unless
  `--allow-pin-regression=<name>` or `REPRO_ALLOW_PIN_REGRESSION=<name>`
  names the dependency (any of its names). A move whose direction cannot be
  judged — there is no checkout of the repository to judge it in, or git
  cannot relate the two revisions — is refused the same way, and the
  refusal says the direction could not be judged rather than calling it
  backward.
- **A pin names published content.** A target that exists only in the
  sibling checkout (reachable from no remote-tracking ref, judged locally,
  never over the network) is refused (exit 1) when a `flake.lock`
  resolution would name it, because nix cannot fetch it for anyone else;
  the message names the `git push` that publishes it. A move of
  `repro.lock` alone is written with a warning, and the push gate refuses
  the push until the target is published.
- **A modified checkout is not its `HEAD`.** When the target defaults to the
  sibling's `HEAD` and that checkout has uncommitted changes, the command
  refuses (exit 1); commit or stash them, or name the commit with `--to`.
- **All or nothing.** If anything fails — nix is missing or cannot fetch
  the target, a rewrite does not land, the result would not pass the
  recipe/lock consistency checks — every file is put back byte for byte
  (exit 1). The result is left in the working tree; nothing is staged or
  committed.

When the target is not what the sibling checkout is at, the command says
so: unless a recipe pins the dependency exactly, the next commit's re-pin
records whatever is checked out, so check the sibling out at the target
before committing.

`repro flake refresh-lock --only=<names>` does the same for each input it
names, with the sibling's `HEAD` as the target (`--record-downgrade` allows
a target behind the current pin). Without an explicit
`--only`, `refresh-lock` keeps refreshing only the branch-following inputs
and declines an exact pin.

### A temporary experiment: develop overrides and exact pins

```
repro develop --only=<dependency>     # substitute one dependency, pinned or not
repro develop --all                   # substitute the lock set, exact pins excepted
repro develop --drop=<dependency> [--workspace-root=<dir>] [--project-root=<dir>]
```

When materializing a consumer's dependencies, `repro develop` keeps the
revisions in that consumer's `repro.lock`. A participating producer's own
self-record may fill a missing pin, but cannot replace a consumer dependency
pin. Workspace inventory queries continue to aggregate producer self-records.

Debugging against a sibling checkout uses a develop override, which never
writes a recipe or a lock. How it meets an exact recipe pin depends on how
the dependency was selected:

- **A bulk selection skips an exact pin.** `repro develop --all` (and every
  other mode or pattern selection) does not substitute a dependency whose
  `flake.nix` pins a revision (`rev=<sha>`, `github:o/r/<sha>`) or whose
  `repro.nim` pins an exact `uses:` version. It records no override for it
  and lists it as `pinned by recipe at <file>:<line>`; so do `--dry-run`,
  `--list` (state `pinned`) and their `--json` forms. The flake override
  verb's automatic mode (`repro flake override-args --all`, which
  `useFlakeDevShell` runs at shell entry) leaves such an input on its
  `flake.lock` pin in the same way. A pin means "this revision, not whatever
  is checked out", and building against the checkout anyway would quietly
  build something the recipe disclaims. The managed hooks do not compare a
  skipped pin with its checkout, so a sibling that has moved on neither
  re-pins nor refuses a commit.
- **An explicit selection substitutes it.** `repro develop --only=<dependency>`
  does, and so does `repro flake override-args --only=<dependency>` or an
  explicit `overrideInputs` entry of `useFlakeDevShell`. This is how a pinned
  dependency is debugged. Once the checkout moves past the pin, the next
  commit is refused (H3), so the experiment is not published by accident.
- **Dropping the override ends the experiment.** `repro develop
  --drop=<dependency>` removes that dependency's override from the
  workspace's `.repro/develop-overrides.toml` and from the per-project
  override documents (`repro develop <dependency> --into`) of the workspace
  root and of `--project-root` (default: the project you are in). It matches
  an entry by the dependency's name or by its checkout, as the hooks do. It
  writes neither a checkout nor a lock, and naming a dependency with no
  override is a reported no-op. It does not undo a pin an earlier commit
  recorded: the next commit still re-pins every sibling entry the committed
  `repro.lock` carries to its checkout's `HEAD`, and only `repro lock
  refresh` changes which entries the lock carries. The H3 refusal prints
  this command, with the right roots, as its "temporary experiment" remedy.

Which kind of selection recorded an override is kept in its `provenance`:
`repro develop --only=<dependency>` for an explicit one, `repro develop --all`
for a bulk one. **Overrides recorded before this distinction existed count
as bulk**, because `--all` and `--only` both wrote `repro develop --all`
then and the two cannot be told apart; so does an entry with no provenance.
After upgrading, an exact pin under such an entry is therefore not
substituted: the hooks do not compare it with its checkout, the flake override
verbs leave it on its pin, `repro build` resolves it from the lock rather
than the checkout (and says so once, naming the two commands below), and
`--list` shows it `pinned` and names the ignored entry. An explicit entry
still substitutes it in `repro build`, and an override of a dependency that is
not exactly pinned is followed exactly as before, whatever its provenance. To
keep substituting it, run `repro develop --only=<dependency>` again, which
records the explicit provenance; to clear it, run `repro develop
--drop=<dependency>`.

### Reaching a dependency's files: `.repro/deps/` and `dependencyRoot`

A dependency your `repro.nim` names in `uses:` lives in one of two places.
In develop mode it is your checkout of it. Otherwise it is the revision
your `repro.lock` pins, fetched once per machine into the reprobuild store
(`<store root>/sources/<name>/<revision>/`, read-only and shared by every
workspace on the machine that pins the same revision; `$REPRO_STORE_ROOT`
moves the store). Never write `../<dependency>` to reach it: that path
exists only when the dependency happens to be checked out beside you, and
then it is whatever revision that checkout holds, not your pin.

Reach it through one of these instead. Each adapts on its own when you
turn develop mode on or off, and no file of your repository changes:

- **`.repro/deps/<name>`** — a link to the dependency's root, kept in your
  repository's `.repro/` (which git should ignore). Use it wherever a path
  is fixed in a file, for example a Cargo `path` dependency:

  ```toml
  [dependencies]
  codetracer_trace_types = { path = ".repro/deps/codetracer-trace-format/codetracer_trace_types" }
  ```

  A path dependency's `Cargo.lock` entry has no `source`, so `Cargo.lock`
  does not change when the link moves.
- **`REPRO_DEP_<NAME>`** — the same root in the environment of every build
  edge and of `repro shell`, `repro exec` and `repro run`. `<NAME>` is the
  dependency's name upper-cased with each other character replaced by `_`
  (`REPRO_DEP_CODETRACER_TRACE_FORMAT_NIM`).
- **`dependencyRoot("<name>")`** — the same root as a value in `repro.nim`,
  for a call that takes a directory. A recipe module of the dependency is
  imported by name (`import build_writer_artifacts`) after naming the
  dependency with a nested `uses: "<name>"`; the compile finds it through
  the same link.

`repro build`, `repro test`, `repro exec` and entering the dev shell bring
`.repro/deps/` up to date before they run anything. A plain `cargo` in a
terminal that has not re-entered the shell since your lock changed can see
an old link until then; `repro health` lists every link that does not match
your lock and develop overrides, with the target it has and the one
expected. On Windows the links in your repository are directory junctions,
and the links reprobuild makes inside the store are symbolic links, which
need Developer Mode (Settings > System > For developers).

A dependency built from the store builds in a separate directory beside it
(`<store root>/builds/<name>/<revision>/`), so its build products never land
in the shared source tree, and it reads its own dependencies at its own
pins, through its own `.repro/deps/`.

### Exact pins of workspace siblings: guidance, never a refusal

An exact revision in a recipe is legitimate, so no rule refuses one. But a
repository you develop side by side as a workspace sibling is usually better
tracked through the lock: the recipe names it on a branch (or a range), and the
commit-time re-pin moves the lock as you work. Reprobuild says so in two
places, and neither changes whether anything is refused or the exit status:

- **In refusals.** An H1, H2 or H3 refusal about an exact pin of a repository
  that has a sibling checkout adds one `Guidance:` line naming the sibling and
  the conversion: replace the exact revision with a branch reference (a range
  in `repro.nim`), then run the printed `repro lock update <dependency>`. That
  one command finishes the job for a `flake.nix` input too: a `flake.lock`
  node that still records the removed revision (`original.rev`) is re-locked
  through nix from `flake.nix` before it is moved.
- **In `repro check` and `repro health`.** Every exact recipe pin of a
  workspace sibling, in `flake.nix` and in `repro.nim`, is listed as an
  informational finding with its file and line, and with the comment written
  beside the pin, or `no reason stated` when there is none. `repro check`
  prints each as a `repro check: info:` line and in the `findings` array of
  its JSON report; `repro health` lists them in its `sibling-exact-pins` row,
  which is always `ok`. Write the reason next to a pin you mean to keep.

Both point to "your organisation's dependency guidelines". Set
`REPRO_DEPENDENCY_GUIDELINES_URL` to make them name your guidelines' address
instead.

### `committed_lock_self_pin_not_ancestor` (a self pin this push does not publish)

The entry of `repro.lock` marked `self = "true"` names the commit the lock
was refreshed on. The pre-push gate reads `repro.lock` from each commit the
push sets a ref to (from `HEAD` when the check runs without Git's pre-push
records), and refuses (exit 2) when that revision is not an ancestor of the
commit, or is not a full commit id. It asks `git merge-base --is-ancestor` in
your clone and makes no network call. The evidence ends with
`[self=<rev> pushed=<commit> relation=<relation>]`, where the relation is
`not-ancestor`, `absent` (your clone does not have the revision), `malformed`,
or `unknown` (git could not answer; its message is in the evidence).

The usual cause is a rebase or amend after `repro lock refresh`: the commit
the refresh recorded was replaced, so the push would publish a lock that names
a commit nobody else can fetch. Re-pin and push again **without rebasing**:

1. integrate upstream first (for example `git rebase origin/<branch>` after a
   fetch);
2. run `repro lock refresh <repo>` on the commit you are pushing (it records
   `HEAD` as the self entry);
3. commit `repro.lock` and push.

Where the refresh cannot run, set the self entry's `revision` and its
`git-sha1:` (or `git-sha256:`) integrity by hand to a published ancestor of
the pushed commit, such as `git rev-parse origin/<branch>`, and commit.

A revision that a shallow clone does not have is not judged by this check:
the gate reports it as `locked-integrity-mismatch` with
`cause=shallow-checkout` (below).

A pushed commit that is already published is not judged either, because
this push does not introduce its lock: pushing a new tag or branch at old
history is not refused over a lock that history already carries. "Already
published" means a remote-tracking ref of the remote you push to
(`refs/remotes/<remote>/…`) reaches the commit, asked locally with no fetch.
Such a commit is reported as a notice ending in
`[self=<rev> pushed=<commit> relation=already-published
tracking-ref=refs/remotes/<remote>/<branch> would-be=<relation>]`. This
applies only when you push to a configured remote by name. A push to a URL
has no remote-tracking refs that say what that destination holds, so every
pushed commit is judged, as is the commit `repro check` judges when you run
it by hand. A stale remote-tracking ref only shifts the answer between
"judged" and "skipped" for a commit that remote did have; a commit no
tracking ref reaches is always judged.

### `locked-integrity-mismatch` (a lock that no longer verifies)

This **refuses (exit 2)** for every tier, including personal (a
corruption is not a mere unreachable backend). The diagnostic names the
tier, the backend, and a machine-readable `cause=` in its evidence.
The causes below are not repaired the same way.

**`cause=locked-revision-unreachable` — the revision is not in the checkout.**

> `the locked revision 8f0786b5… for '<repo>' is not present in the
> checkout, so the locked record cannot be verified (tier=team
> backend=git-checkout location=…). Fetch it from the repository's
> remote (\`git fetch <remote> <rev>\`) and retry. If the remote no
> longer has it (a force-push or history rewrite), push it back from a
> clone that still has it, or accept the new history and re-pin with
> \`repro workspace lock --workspace-root=<root>\``

The checkout is not shallow and does not have the commit the lock pins.
That alone says nothing about the remote: a clone that has not fetched
since the lock was refreshed is in the same state. Fetch first. Only if
the remote no longer has the commit, either push it back from a clone
that still has it, or accept the new history and re-pin.

**`cause=shallow-checkout` — the revision cannot be seen from here.**

The locked revision is absent, but the checkout is shallow (a
depth-limited clone, such as CI's default `actions/checkout`), so its
absence says nothing about upstream. Fetch the full history
(`git fetch --unshallow`, or `fetch-depth: 0` on `actions/checkout`) and
retry; do not re-pin, because the lock is not wrong.

Certification (`repro test --certify`) does not verify the lock's own
root entry: that entry names the commit the lock was refreshed on, which
is the parent of the commit carrying the lock, and a certificate binds
the tested content instead. A shallow CI checkout can therefore be
certified even though a push from it would be refused with this cause.

**`cause=content-mismatch` — the content changed under a revision that
is still there.**

> `the content at the locked coordinates no longer matches the recorded
> integrity for '<repo>' (tier=team backend=git-checkout location=…);
> restore the locked revision in the team backend or run \`repro
> workspace lock --workspace-root=<root>\` to re-pin`

The record or the materialized content was rewritten after it was
locked. Investigate before re-pinning — this is the shape a tamper
takes.

A **public / committed-lock** entry reports the same two causes, but its
remedy names `repro lock refresh` because the committed `repro.lock` is
the artifact that failed.

### `lock_references_private_repo` (private repo in the public lock)

> `the pushed public repro.lock references the private-only repo
> '<repo>' (visibility=personal); a public-only clone cannot reproduce
> it — remove it from the public lock or publish it under a non-public
> tier's backend`

The committed `repro.lock` you tried to push references a private-only
repo. A public-only clone could never reproduce it, so it is refused —
and the **server-side `pre-receive` gate refuses it too** (see
[The hook boundary](#the-hook-boundary)). Remedy: give the private repo
a proper team/personal route so it lands in that tier's backend instead
of the public lock.

### `lock-failure` on an unrouted private repo

> `no locking backend configured for personal repo '<repo>': a personal
> repo's participation cannot be recorded in the public committed lock.
> Add a \`[locking] route\` entry with visibility="personal" (e.g.
> backend="git-checkout" or backend="external-cli") to a configuration
> layer …`

A private (non-public) repo in the pushed closure is not named by any
route in any configuration layer, so reprobuild refuses to silently drop
it into the public lock. Remedy: add a `[locking] route` (or an
`apply_if`-referenced routes file) naming the repo under the right tier —
then re-run `repro locking explain` to confirm it resolved.

## Migrating a workspace with a record store but no team route

A record store that is a **git checkout** at `.repro/records` (or the older
`.repro/manifests`) is already the team route. `repro workspace lock` writes
its `locks/...` records into it, with no `[locking]` configuration and no
warning.

When one of those directories exists but is **not** a git checkout, and no
configuration layer declares a route, the workspace is public-only.
Reprobuild does not let that happen silently. It warns once, naming the
directory it found:

> `repro: WARNING — this workspace has a \`.repro/records\` directory that
> is not a record-store checkout, and NO team route declared in any
> configuration layer.`

The remedy is to make that directory a git checkout of the workspace's
record repository (`[records] url`). The checkout alone declares the route.

To declare the route explicitly as well, run the scaffold over the
checkout:

```console
$ repro locking adopt-manifest
repro locking adopt-manifest: wrote team route for 4 repo(s) → git-checkout at `.repro/records`
  config layer (VCS-private, never pushed): <git-common-dir>/repro/config.toml
  run `repro locking explain` to verify the resolved (tier, backend) for each repo.
```

This writes a team `[locking] route` for the existing record-store checkout
into the **VCS-private config layer** (layer 5, never pushed), so your
workspace keeps it as its team backend instead of going public-only.
Verify with `repro locking explain`.

The store must be a git checkout of the record repository. If the directory
is a plain directory, `adopt-manifest` refuses and writes nothing, because a
git-checkout route to it could not record anything. Make it a checkout first,
for example with `git clone` of the workspace's `[records] url`. A checkout
at its conventional location already serves as the team route, so nothing
then needs adopting.

## The hook boundary

Separate Git-checkout record stores have a publication boundary. Their managed
hook set contains only `pre-push`, which permits new lock records and refuses
changes to records already published at the destination. Workspace lock
refresh, dependency publication, and source-cache hooks do not run there.
Other files in the store, including membership metadata, remain editable.
Lock records must be regular files; symlinks and submodules within `locks/`
are refused because they can hide records behind editable targets. Duplicate
paths anywhere in the lock namespace, including its directories, are refused
because Git's lookup could otherwise shadow a published record. The guard
reads the actual destination refs and objects, so a stale local tracking ref,
a new branch name, or a local replacement ref cannot exempt an existing record.

`repro hooks ensure --vcs <store>` recognizes the conventional `.repro/records`
checkout and the legacy `.repro/manifests` checkout, as well as configured
Git-checkout backends. For a standalone or custom checkout, register it with:

```console
$ repro hooks ensure --vcs --record-store <store>
```

Registration writes `reprobuild.recordStore = true` in Git's local config.
Later hook repair retains this identity and removes obsolete managed workspace
hooks while restoring any displaced user hooks. A participating workspace
repository cannot register as a record store. The lock publisher also registers
backend identity for the checkout it explicitly selects before publication,
using `reprobuild.recordStoreBackend = true`. A legacy backend that shares
workspace duties retains the full workspace hook set; its pre-push enforces
record immutability before the workspace publication gate. An internal nested
publication capability cannot exempt it from record verification. A separate
store's verified additions also pass with an expired or malformed internal token;
that token is cleanup bookkeeping, and the record guard decides the push. The managed
pre-push contract includes its immutable-record policy, so a servicing build
that predates this guard refuses the hook instead of silently allowing a push.

Three VCS hooks participate in locking. Knowing what each does — and
what it can and cannot see — is what makes the refusal messages above
make sense.

- **post-commit** (local only, never blocks the commit) — best-effort
  refreshes each repo's lock record in its tier's backend *locally*
  (never over the network) and fires the async shared-cache push. For an
  evidence-only repo it publishes only a source-free evidence triple and
  is excluded from the cache push (its source objects are never
  propagated). Any failure is logged; the commit always succeeds.

  Because post-commit cannot publish, it never reports a bare success for
  writing a record. Its outcome — in
  `.repro/build/reports/post-commit-lock.log` and
  `.repro/build/reports/post-commit-report.json` — says what became of the
  record:

  | Outcome | Meaning |
  |---|---|
  | `published` | The record is present in the lock store's last-known upstream. The only success. |
  | `written-pending-publish` | Written to a publishable store; not upstream yet. The normal state between a commit and a push — pre-push publishes it. |
  | `written-local-only` | Written, but the store is not publishable (not its own checkout, or no upstream). The record will not leave this machine. |
  | `written-publication-unknown` | Written; the publication check itself failed. Treat as unpublished. |
  | `no-manifest-record` | The lock writer succeeded but wrote no manifest record — records are routed per-repo, or the workspace is public-only and carries its lock in the in-repo `repro.lock`. |
  | `no-lock-dirty-siblings` | **No lock exists.** An in-scope repo has uncommitted changes; a lock recorded over them would not reproduce the tree it claims. Commit or stash them and run `repro workspace lock`. |
  | `no-lock-failed` | **No lock exists.** The lock writer failed; the diagnostic names the reason (commonly a declared repo with no checkout). A triggering checkout that no project declares lands here too: there is no repo name to key a record on, so a record somebody would have looked for cannot be written. |
  | `skipped-membership-repo` | **No lock is due.** The commit landed in the workspace's membership repo — the checkout carrying `projects/` and `repos/`, which no project declares as one of its repos. It is not a project repo, so it has no name to encode as the `<repo>` component of `locks/<project>/<repo>/<sha>.toml` and belongs to no tier's partition; a membership commit therefore anchors no trigger-keyed record at all. Nothing failed and nothing is pending. The repos whose pins the commit changes each record their own lock when they are pushed. Logged, with no stderr warning: this is a designed steady state, and a warning on every manifest commit teaches you to stop reading them. |
  | `skipped-no-workspace` | Not a workspace; the hook does not apply here. **Reported on stderr only** — see below. |
  | `skipped-git-operation-in-progress` | Git was mid-rebase / mid-cherry-pick / mid-bisect in the repo that fired the hook. The commit the hook saw is one of that operation's intermediate commits, so nothing was written into the working tree and no ref was pushed. The diagnostic names the marker that proved it. The pre-push gate refreshes the lock before anything is published, so no lock is lost. |
  | `inert-git-state-unknown` | The hook could not determine whether a git operation was in progress (git unresolvable, or the repo path is not a checkout). It did nothing and said so on stderr — "I could not tell" is not the same answer as "nothing is happening". |

  The report also counts the trigger repo's unpublished records in the
  store (`pendingRecords`) and sorts the ones whose commit has **already
  been pushed** into two kinds:

  - `strandedRecords`: no published record of the repo sits at that
    commit or at any commit between it and the repo's upstream (`@{u}`).
    A push went out and published nothing at or above it, so publication
    is not merely pending: it is not running.
  - `heldRecords`: the commit lies *below* a published record. The push
    that published that record examined this draft too and kept it back,
    usually because it pins a sibling revision no remote had yet (see
    **pre-push** below), or an older `repro` left it behind. The next
    push of the repo examines it again. A held record is not a broken
    publisher, and it does not make the hook loud.

  The count looks at no more than 256 unpublished records; the published
  records beside them do not count toward that limit. When there are more,
  `backlogTruncated` is `true` and every count in the log line carries a
  `+`, because each is then a lower bound. Any stranded record, any
  refusal, and any writer failure also prints a line to stderr, which git
  shows you at the terminal. The commit still succeeds in every case.

  That stderr line is easy to miss, so `repro health` reads the log for
  you. Its `lock-writer` row sorts the outcomes above into *wrote*
  (`published`, `written-*`), *refused* (`no-lock-dirty-siblings`,
  `no-lock-failed`) and *no record due* (`no-manifest-record`, the
  `skipped-*` outcomes and `inert-git-state-unknown`, which change
  nothing), and counts the refusals since the last written record.
  `no-manifest-record` is not a refusal: the record lives elsewhere, in
  the in-repo `repro.lock` of a public-only workspace or in a per-repo
  route. One refusal is a `warn`; two or more in a row are a `fail`. The
  row lists every distinct refusal reason in that run, newest first,
  because fixing the reason on the last line can leave an older one
  standing. A log that exists but cannot be read is a `warn` naming the
  error. The row reads only the last 4 MiB of the log and never changes
  anything: after fixing the reason, run `repro workspace lock` to confirm
  the writer succeeds.

  **`skipped-no-workspace` has no report file, by design.** When the hook
  decides the root is not a workspace, it writes nothing at all and says so
  on stderr instead. There is no workspace to own a `.repro/build/reports/`
  tree, so the report used to be filed at the nearest `.repro/` shell at or
  above the committing repo — inside a repo the engine had just disclaimed.
  Two things were wrong with that and only one of them is about tidiness.
  The files are untracked content in a git checkout: the dirt the lock
  publisher refuses on, regenerated by the hook its own next commit fires.
  And nothing reads them — no command may read a report back to decide
  anything, and a report inside a repo nothing considers a workspace has no
  reader by construction. Its sibling gate already rules this way: `repro
  check --mode=pre-push` answers a non-workspace with one stderr line and
  exit 0, writing no artifact. If you see this line, the managed hooks are
  installed somewhere they have nothing to do: finish the bootstrap (`repro
  workspace init`) or remove them.

- **pre-push** (client gate; `--no-verify` bypasses it) — the currency +
  publication check for the whole publication boundary. It reads each
  in-scope repo's locked SHA from **its own tier's backend**, verifies
  integrity, and publishes each tier's records to its backend. A public
  or team backend that is unreachable **refuses** the push; a personal
  one **warns and allows** (see
  [Recovering from a refused push](#recovering-from-a-refused-push)).

  A push publishes more than the record of the commit it pushes. For
  every *other* commit of the pushed repo that the pushed commit reaches,
  it also publishes the draft `post-commit` wrote for that commit, if one
  is still unpublished in the record store and it passes three checks: it
  is a workspace lock of this project, its entry for the pushed repo
  names the commit the record is filed under, and every other revision it
  pins is reachable from a remote-tracking ref of that repo's checkout in
  this workspace. Such a draft is published exactly as `post-commit`
  wrote it. A draft that fails a check stays a draft, the push output
  names it and the reason (for example, it pins a sibling commit you have
  not pushed yet), and the push still succeeds; the next push of the repo
  checks it again, so it is published once that sibling commit is on its
  remote. A draft is never rewritten to look current, and the push never
  writes a record for a commit that has no draft: it cannot know which
  sibling revisions that commit was developed against.

  Published records are never changed. If another workspace has already
  published a record for one of those commits, the push leaves that
  record as it is: identical content needs nothing, and different content
  is reported, removed from this workspace's store so that it can take the
  published record, and does not fail the push. The record of the pushed
  commit itself is still held to the strict rule: a different record
  already published under it refuses the push.

- **pre-receive** (server gate; `--no-verify`-proof) — runs on the bare
  receiving repo, so `git push --no-verify` cannot bypass it. **It gates
  the public tier only.** It rejects a push whose committed `repro.lock`
  references a private-only repo (`lock_references_private_repo`) or
  whose received lock fails its integrity recompute
  (`locked-integrity-mismatch`), and it verifies test certificates. It
  makes **no claim** about the team, personal, or evidence backends —
  the server cannot read them. Their reproducibility is enforced entirely
  by the client `pre-push` gate and by each backend's own access control.

  The integrity recompute covers only the lock entries that designate the
  **pushed repository itself**: the entry marked `self = "true"`, and any
  other entry whose URL names the same repository (as the self entry's URL
  or the gateway's upstream does, compared the way `repro sync` compares
  repository identities). Such an
  entry's revision must be among the objects the gateway holds for this
  repository, so a self pin at a commit the push never delivered is
  refused. An entry that pins **another repository** (a sibling) is
  outside what the server received: the push is not refused for it, and
  the gateway names it in its output, for example

  ```text
  remote: reprobuild gateway: refs/heads/main: public-tier lock gate: 'lib-b' NOT verified server-side — it pins another repository, whose objects this push does not carry; the client pre-push gate verifies it
  ```

  Entries with no git-native integrity at a concrete revision are named the
  same way. Verifying them is the client `pre-push` gate's job.

## Worked example: a mixed workspace

A single workspace with one public app, one team library, and one
personal fork. The public repo needs no config. The team route lives in
the shared workspace repo; the personal route comes from your dotfiles.

```toml
# repro-workspace.toml (committed in the shared repro-workspace repo)
schema = "reprobuild.workspace.settings.v1"
[locking]
route = [
  { visibility = "team", backend = "git-checkout", path = ".repo/manifests-team", repos = ["acme-internal"] },
]
```

```toml
# ~/.config/reprobuild/config.toml (your dotfiles, layer 3)
schema = "reprobuild.config.v1"
apply_if = [{ under = "~/work/acme/", config = "~/dotfiles/reprobuild/personal-routes.toml" }]
```

```toml
# ~/dotfiles/reprobuild/personal-routes.toml
schema = "reprobuild.config.v1"
[locking]
route = [
  { visibility = "personal", backend = "git-checkout", path = "~/.repro/personal-manifests", repos = ["my-scratch-fork"] },
]
```

`repro locking explain` for a workspace checked out under
`~/work/acme/`:

```console
$ repro locking explain
repro locking explain — resolved (tier, backend) per repo:
  acme-app (apps/acme-app): tier=public backend=committed-lock layer=built-in default
  acme-internal (libs/acme-internal): tier=team backend=git-checkout layer=parent-workspace-repo [repro-workspace.toml]
  my-scratch-fork (vendor/my-scratch-fork): tier=personal backend=git-checkout layer=dotfiles [~/dotfiles/reprobuild/personal-routes.toml]
```

On `repro push`: `acme-app`'s pins go into the committed `repro.lock`
pushed with the repo; `acme-internal`'s SHA goes into the team
manifests-team backend; `my-scratch-fork`'s SHA goes into your personal
manifests repo — **each record in its own backend, and no other**. If
your personal backend is offline you still push successfully (with a
warning); if the team backend is offline the push is refused until you
fix it.

## Related documentation

- [Reprobuild docs home](../README.md).
- [Reading your config: `repro locking explain`](#reading-your-config-repro-locking-explain) —
  the resolved tier and backend for every repo, and the configuration
  layer that decided it.
- `repro hooks ensure --vcs <repo-or-workspace>` — installing and
  repairing the VCS hooks.
- `repro push` — outgoing-HEAD handling, lock recovery, and partial
  publication semantics, described above.

## Restore a project set in a fresh directory

`repro ws restore` checks out a selected project union at the exact commits in
a workspace lock or named snapshot:

```sh
repro ws restore ../workspace ../restored --projects=compiler,tools \
  --record=/path/to/record.toml
repro ws restore https://example.com/org/workspace.git ../release \
  --at=<metadata-commit> --projects=compiler,tools --snapshot=release
```

A local source uses its committed metadata `HEAD`; `--at` selects another
metadata revision and is required for URL sources. Uncommitted source changes
are ignored. Relative record paths resolve from the invoking directory.
Alternatively, `--record=project/repo@<full-commit>` reads the exact record from
a separate record store. Local sources discover `.repro/records` (with the
legacy `.repro/manifests` fallback); `--record-store=PATH|URL` selects one
explicitly. Automatic discovery covers only those conventional local locations;
configured Git stores elsewhere require `--record-store`. Read its committed
`HEAD` or `--record-store-at=REV`; URL stores
require the revision flag. The resolved store commit is reported and retained
at `<destination>/.repro/records`.

Every selected Git repository must have a matching full commit pin. Checkouts
are detached, the active project selection is recorded, and output lists the
verified commit for each checkout. Other VCS members are refused. The
source workspace is preserved. Use an absent or empty destination outside the
local source workspace and input repositories, with an existing parent directory. Failed restores
remove staging and preserve an initially empty destination.

## Detecting a repository renamed on GitHub

GitHub redirects an old repository URL after a rename or transfer. Git can
clone and fetch successfully while your manifest still names the old owner
or repository. `repro health` reports these redirects in its
`repository-identities` row, using the composed manifest fetch URL and the
canonical name returned by `gh api`. It compares GitHub names without regard
to case and reports both identities when they differ.

Update the declaration's URL composition to the canonical owner/repository.
If you also change the manifest repo name or checkout path, record the old
values so sync can recognize the existing checkout:

```toml
[extensions]
previously = [{ name = "old-name", path = "old-path" }]
```

Before sync relocates the checkout, the pre-push gate recognizes its declared
previous path, linked worktrees sharing that checkout's Git common directory,
or a unique declared previous URL. It reports the prior identity and recommends
`repro ws sync` to complete relocation. These recovery matches apply only while
the current declared path is absent; an occupied path must be reconciled first.
The usual cleanliness, publication and lock checks still apply.

Keeping the checkout path is valid; `previously` does not by itself change
the fetch URL. Health only reports the finding, including under `--fix`.
It never migrates a checkout or shared clone for this row.

The check supports public `github.com` HTTP(S), SSH, Git and SCP URLs. Other
forges and nonstandard ports are explicitly unconfirmed; local repositories
need no forge check. Install and authenticate GitHub CLI (`gh auth login
--hostname github.com`) to enable resolution. API/authentication failures and
timeouts are reported as unconfirmed warnings. Each query has a five-second
deadline; after a timeout, remaining queries are explicitly unconfirmed.

`repro health --offline` skips these API queries and reports that identities
were not confirmed. This flag applies to forge identity queries; other health
checks retain their existing fetch behavior. Use `--verbose` for every
finding and its remedy, or `--json` for complete structured results.

## Moving a checkout between shared clone pools

`repro ws shared-clones rewire` adds the canonical pool for each manifest URL.
It preserves existing alternates, and reports an incomplete migration when a
checkout still borrows from another pool (including an old organisation or
repository name under the same cache root).

Run `repro ws shared-clones consolidate [<project>]` to finish the migration.
It copies the checkout's reachable and reflog objects into its own store,
hydrates promised objects through the available upstreams, replaces its local
commit graph, and verifies connectivity before removing the old alternates.
Tags, safety refs, linked worktrees, reflogs, the index and working files are
preserved. `repro-pool` then points at the canonical pool. An unresolved object
or dangling symbolic ref refuses migration and preserves the old wiring;
repair the reported corruption and rerun the command. The command never deletes
refs or changes a foreign shared pool.

`repro health` reports how many checkouts with alternates it examined out of
all checked-out participating repositories. It names foreign pools and reports
broken connectivity even when the checkout does not yet use reprobuild's pool.
