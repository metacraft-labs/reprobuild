## The fixture's test binary: three `testCase`s and a `main:`, built with
## `main` and `tests` (`-d:entrypoint=main,tests`), so a bare run runs `main`
## alone and the tests answer `test/2`. Each test prints a marker no other
## test prints, and so does `main`, so a run's output says what it ran.

import entrypoints
import entrypoints/tests

testCase "alpha":
  echo "CSM14MARKER alpha"

testCase "beta":
  echo "CSM14MARKER beta" # beta's body

testCase "gamma":
  echo "CSM14MARKER gamma"

main:
  echo "CSM14MARKER main"
