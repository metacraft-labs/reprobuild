## repro-tests-fragment: lists a test binary's tests through the ``test/2``
## protocol (when the binary's Executable Protocol Note lists it) and writes
## the dynamic graph fragment that runs each of them as an action of its own;
## each such action runs this program again, in its run mode, to run one test
## and judge it by its answer file.
##
## The listing edge of ``NimUnittestBinary.runPerTest``
## (``libs/ct_test_nim_unittest``) runs it as
##
##   repro-tests-fragment --binary=<test binary> --out=<fragment>
##     --id-prefix=<id> --collector=<id> [--stats-name=<name>] [--cwd=<dir>]
##
## that edge's collector as ``repro-tests-fragment --check=<fragment>``, and
## each created run as ``repro-tests-fragment --run-test=<test>
## --binary=<test binary> --answer=<file>``. Everything it does is
## ``ct_test_nim_unittest/tests_fragment``'s ``runProducer``; see that module
## for the fragment it writes, how a run is judged and what it refuses.

import std/os

import ct_test_nim_unittest/tests_fragment

when isMainModule:
  quit runProducer(commandLineParams())
