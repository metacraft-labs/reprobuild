## Which generation the running system was booted from.
##
## ``<state>/staged-next`` says which generation *should* boot next. It
## does not say which one did: when the staged generation fails before
## userspace, GRUB falls back to an older entry, and that boot succeeds
## with the flag still in place. So every menu entry that ``grub.nim``
## writes names its generation on the kernel command line, and
## ``confirmStagedGeneration`` compares that name with the flag.
##
## The kernel ignores a parameter it does not know when its name contains
## a dot, and does not hand it to init
## (https://docs.kernel.org/admin-guide/kernel-parameters.html), so the
## parameter changes nothing but ``/proc/cmdline``.

import std/strutils
from repro_core/paths import extendedPath

const
  GenerationParameter* = "reproos.generation"
    ## ``reproos.generation=<N>`` on the kernel command line.
  KernelCmdlinePath* = "/proc/cmdline"
  KernelBootIdPath* = "/proc/sys/kernel/random/boot_id"
    ## A random id the kernel draws once per boot
    ## (https://docs.kernel.org/admin-guide/sysctl/kernel.html#random).

type
  RunningBoot* = object
    ## The two facts about the running system that decide whether a
    ## staged generation may be confirmed.
    generation*: int    ## the generation the boot entry named; ``0``
                        ## when it named none
    bootId*: string     ## the kernel's id for this boot; ``""`` when the
                        ## host has none

proc generationParameterFor*(number: int): string =
  GenerationParameter & "=" & $number

proc generationFromCmdline*(cmdline: string): int =
  ## The generation a kernel command line names, or ``0`` when it names
  ## none, something that is not a positive number, or two different ones.
  ## A command line that contradicts itself is no evidence.
  for word in cmdline.splitWhitespace:
    if not word.startsWith(GenerationParameter & "="): continue
    let value = word[GenerationParameter.len + 1 .. ^1]
    let n = try: parseInt(value) except ValueError: 0
    if n <= 0 or (result != 0 and result != n): return 0
    result = n

proc readTextOrEmpty(path: string): string =
  try: readFile(extendedPath(path)).strip()
  except IOError, OSError: ""

proc readRunningBoot*(cmdlinePath = KernelCmdlinePath;
                      bootIdPath = KernelBootIdPath): RunningBoot =
  ## Read both facts. A file that cannot be read leaves its fact unknown.
  ## Without the generation nothing is confirmed, and without the boot id
  ## no staged generation is given up.
  RunningBoot(
    generation: generationFromCmdline(readTextOrEmpty(cmdlinePath)),
    bootId: readTextOrEmpty(bootIdPath))
