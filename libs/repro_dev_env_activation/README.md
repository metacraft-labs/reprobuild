# repro_dev_env_activation

Development-environment activation helpers.

This library renders shell fragments from canonical development-environment
artifacts. It supports POSIX shells, fish, PowerShell, and JSON inspection output.

`runActivatedCommand` starts a command and waits, returning its exit status to
the library caller. `execActivatedCommand` replaces the caller's process image
on POSIX, so supervisors can signal the command through the original PID and
observe its normal exit or signal termination directly. On Windows it starts
the command and waits. Both preserve the activated argv, environment and working
directory. Replacement failures raise an error and restore the caller's working
directory.

`spawnActivatedShell` starts an interactive shell. The shell is the caller's
choice, not the environment's, so `callerShellExecutable` finds it on the
caller's side before anything starts: a name without a directory on the
caller's `PATH` only (an empty entry never stands for the current directory),
and a relative path under the caller's current directory. A shell the
caller's environment does not provide raises an error. It is never handed to
the operating system's own lookup, which runs after the start has changed into
the environment's working directory, and so could start a file of that name
from the project. The shells that run development-environment tasks are found
the same way.

On Windows x64, command activation also locates the existing Visual Studio
host facility for declared MSVC consumers. It reuses the platform environment
merger, preserving caller and recipe compiler/linker choices. MinGW-only and
inactive tool declarations do not activate MSVC, and this adds no native ARM
activation. An unavailable host toolset remains diagnosed by the existing
locator; no installer is run. Printed artifact data remains project data, not
a snapshot of the current host's Visual Studio installation.
