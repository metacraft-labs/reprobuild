# How Repro Replaces Build Systems (Bazel, Buck2, BuildXL, Tup)

> **Status:** Conceptual mapping guide for developers familiar with monorepo and sandbox build systems.

Reprobuild integrates compilation, caching, and execution under a single native engine, replacing complex monorepo runners.

## Conceptual Mapping

Reprobuild models the workspace as a directed acyclic graph (DAG) of type-checked build targets. It reaches the dependency correctness of sandboxed engines by observing every file an action touches rather than by confining the action, and adds the performance of shared-memory caches.

| Modern Build System Concept | Reprobuild Equivalent | How Repro Solves It |
|---|---|---|
| **Starlark / BUILD files** (Bazel/Buck2) | Project DSL (`repro.nim`) | Declarative, statically type-checked rules written in standard Nim. |
| **Sandboxed Execution** (Bazel) | Environment Activation | Runs each action with only its locked, isolated tool paths in its environment. This gives the reproducibility of a sandbox, not its isolation (see "Not a security boundary"). |
| **OS-Level Interception / Sandbox** (BuildXL/Tup) | Filesystem Shim | Preloads `librepro_monitor_shim` in user-space to observe read/write syscalls without kernel drivers. Mismatched/undeclared inputs trigger build errors. |
| **Action Cache** (Buck2) | Shared-memory index over a per-edge disk store | A host-wide grow-only set of record references, mapped by every engine, answers "this edge has no record" without a syscall. No daemon. |
| **Remote Build Execution** (Bazel RBE) | Binary Caches | Secure HTTP/TLS publishing and substitution via `repro-binary-cache`. |

## Not a security boundary

A local action runs as your user, with your user's access to files, credentials and the network. The monitor shim runs inside the action's own processes: it observes dependencies so that an undeclared input fails the build, and code that sets out to evade it can (a static binary, a direct system call). Build a repository you do not trust the way you would run any untrusted program: under a separate user, in a VM or in a container.

## Key Commands

- `repro build [target]` — compile and materialize build targets.
- `repro test [target]` — execute tests with dynamic dependency rebuilding.
- `repro develop` — toggle develop mode to resolve dependencies to local checkouts.

## Using It Well

[Idiomatic Reprobuild](../../user-guide/idiomatic-reprobuild.md) covers
the patterns that are not transferable from Bazel or Make: edge
granularity, why declared inputs are a hint rather than the input set,
blessing a non-deterministic tool, when `cacheable = false` is the
honest answer, and (§10) why a prerequisite built by a shell script is
worse than uncached — it cannot be invalidated, downstream edges cannot
depend on it, and its monitor evidence attaches to the wrong action.
