## What the home adapter and the add-on realisation carry from a profile's
## declarations, as a caller of the public API observes them:
##
## * a host's `applies:` declaration reaches the adapted home profile, an
##   empty one included, and a host without one is reported undeclared;
## * each home resource records its 1-based position in the intent;
## * a system block that disables distribution units is refused on an
##   add-on host, naming the field.
##
## Pure: intents are built directly, nothing is compiled or written.

import std/[options, tables, unittest]

import repro_home_intent
import repro_profile
import repro_profile_compile
import repro_infra/addon_diagnostics

proc hostsBlockOf(prof: Profile): IntentNode =
  for child in prof.root.children:
    if child.kind == nkHostsBlock:
      return child
  nil

proc hostEntry(hosts: IntentNode; name: string): IntentNode =
  for entry in hosts.hostsEntries:
    if entry.hostName == name:
      return entry
  nil

suite "a host's applies declaration is carried into the home profile":

  test "declared, declared-empty and undeclared hosts stay distinct":
    var intent = ProfileIntent(name: "applies")
    intent.activities.add ActivityIntent(name: "default")
    intent.hosts["laptop"] = @["default"]
    intent.hosts["kiosk"] = @["default"]
    intent.hosts["server"] = @["default"]
    intent.hostApplies["laptop"] = @["packages"]
    # Declared, but Reprobuild applies nothing there.
    intent.hostApplies["kiosk"] = @[]
    let prof = profileIntentToHomeProfile(intent, "/x/home.nim")
    let hosts = hostsBlockOf(prof)
    require hosts != nil
    let laptop = hostEntry(hosts, "laptop")
    let kiosk = hostEntry(hosts, "kiosk")
    let server = hostEntry(hosts, "server")
    require laptop != nil and kiosk != nil and server != nil
    check laptop.hostAppliesDeclared
    check laptop.hostApplies == @["packages"]
    check kiosk.hostAppliesDeclared
    check kiosk.hostApplies.len == 0
    check not server.hostAppliesDeclared

suite "each home resource records its 1-based position in the intent":

  test "the first resource is ordinal 1, the next ordinal 2":
    var intent = ProfileIntent(name: "ordinals")
    for address in ["first", "second", "third"]:
      var r = ResourceIntent(kind: "env.userPath", address: address)
      r.fields["entries"] = strField("/opt/" & address & "/bin")
      intent.resources.add r
    let prof = profileIntentToHomeProfile(intent, "/x/home.nim")
    let entries = findResourcesBlock(prof).get.resourcesEntries
    require entries.len == 3
    check entries[0].resourceAddress == "first"
    check entries[0].resourceIntentOrdinal == 1
    check entries[1].resourceAddress == "second"
    check entries[1].resourceIntentOrdinal == 2
    check entries[2].resourceAddress == "third"
    check entries[2].resourceIntentOrdinal == 3

suite "an add-on host refuses a system block that disables base services":

  test "services.disableList is refused, naming the field":
    var refused: ref EAddOnOutOfScope = nil
    try:
      discard projectMachineConfig(addOnDebianProfile(), SystemIntent(
        services: SystemServiceList(disableList: @["apt-daily.timer"])))
    except EAddOnOutOfScope as e:
      refused = e
    require refused != nil
    checkpoint(refused.msg)
    check refused.field == "services.disableList"

  test "a system block that sets no service list is not refused for it":
    let projection = projectMachineConfig(addOnDebianProfile(),
      SystemIntent(extraPackages: @["htop"]))
    for entry in projection.entries:
      check entry.field != "services.disableList"
