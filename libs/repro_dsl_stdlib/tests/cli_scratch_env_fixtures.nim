## Fixture tools for ``t_cli_scratch_env_directive``: one per door onto the
## ``scratchEnv`` directive of a ``cli:`` block.
##
## Not named ``t_*`` / ``test_*``, so ``scripts/generate_test_edges.nim`` does
## not register it as a test binary of its own; a separate module from the
## test main because a ``package`` block's generated provider shim is guarded
## by ``when isMainModule`` (as ``cli_env_passthrough_fixtures``).
##
## Each tool declares the directive at the ROOT of its ``cli:`` scope and again
## in a nested ``subcmd`` (repeating the root name). The ``plain`` subcommand
## declares nothing of its own, so it carries exactly what it inherited.

import repro_project_dsl

# The `package … : executable … : cli:` door (`parseCliCommandExtension`).
package `scratchenvprobe`:
  executable scratchenvprobe:
    cli:
      scratchEnv "HOME"
      subcmd "run":
        scratchEnv "TMPDIR", "HOME"
        flag output is string,
          alias = "-o",
          role = output,
          required = true
        outputs output
      subcmd "plain":
        flag output is string,
          alias = "-o",
          role = output,
          required = true
        outputs output

# The transitional `defineCliInterface` door (`parseInterfaceCommand`).
defineCliInterface scratchEnvIface, "scratchenv-iface":
  scratchEnv "HOME"
  subcmd "run":
    scratchEnv "TMPDIR", "HOME"
    flag output is string,
      alias = "-o",
      role = output,
      required = true
    outputs output
  subcmd "plain":
    flag output is string,
      alias = "-o",
      role = output,
      required = true
    outputs output

export scratchenvprobe
export scratchEnvIface
