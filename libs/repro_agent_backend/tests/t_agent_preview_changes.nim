## ReproOS-Agent-Harbor-Integration M4 deliverable 1: what counts as a
## change to the recipe, which lines of a diff name changed paths, and what
## an HCR decision reports. Pure decision logic; nothing to mock.

import std/[strutils, unittest]

import repro_agent_backend
import repro_hcr_agent/protocol

const Profile = "linux-x86_64-elf-direct-hcr-v1"

proc advertising(): HcrAdvertisement =
  HcrAdvertisement(connected: true, supportProfile: Profile,
                   capabilities: @["direct-patch-injection", "source-reload"])

suite "M4 — what counts as a change, and what HCR reports":
  test "the HCR decision names the profile it relies on":
    let d = choosePreviewStrategy(Profile, advertising(), @["greeter/src/main.c"])
    check Profile in d.reason

  test "a recipe is repro.nim at any depth, including the top, and only that":
    check touchesDefinition(@["repro.nim"])
    check touchesDefinition(@["a/b/repro.nim"])
    check not touchesDefinition(@["greeter/notrepro.nim"])
    check choosePreviewStrategy(Profile, advertising(), @[
        "repro.nim"]).strategy == psRestart

  test "only header lines name changed paths":
    # A change that adds a patch file: its content lines quote headers.
    let diff = "diff --git a/greeter/fix.patch b/greeter/fix.patch\n" &
      "--- /dev/null\n+++ b/greeter/fix.patch\n@@ -0,0 +1,2 @@\n" &
      "+diff --git a/inner/x.c b/inner/x.c\n" &
      " diff --git a/context/y.c b/context/y.c\n"
    check changedPathsOf(diff) == @["greeter/fix.patch"]
    # A header that does not separate its two sides names no path.
    check changedPathsOf("diff --git a/\n").len == 0
    check changedPathsOf("diff --git a/ b/x\n").len == 0

  test "this host's direct profile is the one its agent advertises":
    check hostDirectProfile() == defaultDirectSupportProfile()
    when defined(linux) and defined(amd64):
      check hostDirectProfile() == Profile
