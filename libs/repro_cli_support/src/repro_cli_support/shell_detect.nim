## The shell detector moved to `repro_home_resources/shell_detect` so that
## `repro home apply`, which writes a completion block for each present
## shell, uses the same detector as `repro hooks`. This module re-exports it
## for the hooks code that imports it from here.

import repro_home_resources/shell_detect
export shell_detect
