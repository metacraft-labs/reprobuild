# The site's tests compile against the same sibling checkouts as its entry
# points: the paths and defines are the ones in ../src/config.nims, included
# rather than repeated. Like every site recipe, the tests compile with
# --skipParentCfg, so the reprobuild engine's config.nims at the repository
# root does not apply.
include "../src/config.nims"
