/*
 * A preloaded library that removes itself from LD_PRELOAD as it loads.
 *
 * repro_test_support's foreign-preload guard reads the preload variable, and
 * a library that unsets it in its constructor leaves the variable proving
 * nothing. The guard must still find it in the loader's own list of loaded
 * objects. `t_run_tests_strips_foreign_preload` preloads this library into a
 * copy of itself and requires the copy to refuse, naming it.
 *
 * It does nothing else: unsetenv(3) on the process's environ, so a program
 * that reads its environment through getenv(3) sees no variable.
 */
#include <stdlib.h>

__attribute__((constructor)) static void hide_from_the_preload_variable(void) {
  unsetenv("LD_PRELOAD");
}
