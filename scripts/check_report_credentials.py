#!/usr/bin/env python3
"""Refuse a tracked suite report that carries captured test output, an
environment value or a credential-shaped string.

`benchmarks/reports/reprobuild-suite-m0-inventory.json`, its build-free half
`benchmarks/reports/reprobuild-suite-m0-inventory-sources.json` and
`benchmarks/reports/reprobuild-suite-m0-baseline.md` are committed, so
everything in them is published with the repository. They are written by
`scripts/reprobuild_suite_inventory.py` from a test run, and a test run
happens in somebody's shell: a failing test's output can quote its
environment, and Nix quotes a malformed `NIX_CONFIG` line, `access-tokens`
value included, in its own warnings.

The generator keeps that text out by construction. A failing test's captured
output (`stdout`, `runner_diagnosis`, its checkpoints and exception) reaches
the tracked documents only as the SHA-256 and length of its bytes and a fixed
failure category, while the text itself goes to the build-local, untracked
`build/reprobuild-suite-case-catalog.json`; the environment is recorded by the
shape rules of `TRACKED_ENVIRONMENT`; and every string written to a tracked
document is redacted first. This script is the check on the result. It reads
the documents as committed and refuses one that holds

  * a captured-output field (`stdout`, `stderr`, `runner_diagnosis`,
    `checkpoints`, `exception`, `harness_error`, `status_disagreement`,
    `skip_reason`) anywhere in a JSON document, unless its value is the
    digest record that stands in for the text;
  * an `environment` record whose value is not of a recordable shape: a
    count, a flag, an absolute path, or a record that says the variable is
    set and leaves the value out;
  * a credential-shaped string anywhere: a forge, cloud or service token, a
    JSON Web Token, a PEM block, an `Authorization:` header, a bearer
    credential, a `user:password@` URL, a Nix `access-tokens` value, a
    `NIX_CONFIG` value, a credential-named variable assigned a value, or a
    long high-entropy value assigned to a credential-named key;
  * a long high-entropy string under a JSON key whose name says it holds a
    credential.

A finding names the document, the place and the rule, and never repeats the
matched text: this script's output ends up in CI and hook logs.

    python3 scripts/check_report_credentials.py [--root DIR] [PATH ...]

With no PATH, the three tracked suite documents are checked. A `.json` path
is read as JSON; anything else as text. Exit status: 0 when every document is
clean, 1 when there is a finding, 2 when a document cannot be read.

The rules are `CREDENTIAL_RULES` and `scan_report_json` in the generator,
which redacts with the same rules before it writes and refuses to write a
tracked document they would refuse. They live there so the generator stays
complete on its own; this script loads the generator that sits beside it.
"""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path


def load_generator():
    path = Path(__file__).resolve().with_name("reprobuild_suite_inventory.py")
    spec = importlib.util.spec_from_file_location("reprobuild_suite_inventory", path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    # Registered before it runs: its dataclasses look their module up.
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


if __name__ == "__main__":
    raise SystemExit(load_generator().check_report_credentials_main(sys.argv[1:]))
