## A recipe that declares no `executable` and no `cli:` block: a package
## whose only statement is a flake dev shell (see
## `t_recipe_without_cli_block_compiles_against_clispec`).
import repro_project_dsl
import repro_dsl_stdlib/foreign_env

package recipeWithoutCliBlock:
  devEnv:
    useFlakeDevShell()
