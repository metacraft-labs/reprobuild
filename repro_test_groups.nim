## The test groups this recipe names (Test-Binary-Grouping M5).
##
## Hand-edited: this is part of the recipe, like ``repro.nim``. Each entry
## names a group binary (``build/test-bin/t_group_<name>``) and exactly the
## test sources it holds. ``scripts/generate_test_edges.nim`` reads it and
## keeps every named group as written, under the same eligibility rules and
## capacity as an automatic group (``ct_test_nim_unittest/grouping``,
## "NAMED GROUPS"); a source it refuses keeps its own binary and its
## ``singleReason`` in ``repro_tests.nim`` says why. Sources named nowhere
## are chunked by the planner as before. ``repro.nim`` asserts that the
## generated table agrees with this file, so edit it, then run
## ``just regen-suite-artifacts`` and commit both.
##
## Where a grouping comes from: ``repro graph
## --view=partition-candidates --kind=test-groups`` searches for one and
## prints the entries to paste here (each candidate's ``recipe_change``);
## ``repro stats replay --layout=<file>`` replays a candidate over the
## project's history first. Reprobuild never writes this file itself
## (Build-Layout-Analysis-And-Search D1).
##
## A name is lower-case letters, digits and single underscores, and does not
## end in ``_g<digits>`` (an automatic group's form).

type
  NamedTestGroup* = object
    name*: string
    members*: seq[string]
      ## Repo-relative test sources.

const reprobuildNamedTestGroups*: seq[NamedTestGroup] = @[]
