## The settings a retired per-user `runquotad` hands to its replacement, so
## that a budget an operator pinned by flag is not dropped at an image
## change: the flags read back from a daemon's `topology` report, the file they are
## left in, and how they meet the auto-spawn's own budget flags. The daemon
## end to end is `tests/integration/t_runquota_daemon_from_another_build_makes_way.nim`.
##
## MOCK POLICY -- NO MOCKS. The topology reports are written as the daemon
## writes them (`topologyJson`, runquota `runquota_daemon.nim`); the file is a
## real file in a scratch directory.

import std/[json, os, tempfiles, unittest]

import repro_runquota

proc topology(pinned: seq[string]; memory = 17179869184'i64; cpu = 4000'i64;
              pools: JsonNode = newJArray()): JsonNode =
  %*{"machines": [{"id": "local", "memory_bytes": memory,
                   "cpu_milli": cpu}],
     "pools": pools,
     "host_config": {"path": "/etc/runquota/runquotad.toml", "source": "",
                     "pinned_by_flags": pinned}}

suite "the flags a daemon's pins are carried as":

  test "memory, cpu and a pool pinned by flag become the flags that set them":
    let got = carriedDaemonSettings(topology(
      @["machine.memory_bytes", "machine.cpu_milli", "pools.gpu"],
      pools = %*[{"name": "gpu", "units": 2, "source": "flag"},
                 {"name": "net", "units": 4, "source": "host-file"}]))
    check got.uncarried.len == 0
    check got.args == @["--memory-bytes", "17179869184", "--cpu-milli",
      "4000", "--pool", "gpu=2"]

  test "nothing pinned carries nothing, and keeps nothing from retiring":
    let got = carriedDaemonSettings(topology(@[]))
    check got.args.len == 0
    check got.uncarried.len == 0

  test "a pin no flag reproduces keeps the daemon from being asked":
    for key in ["admission.max-wait", "machine", "pools.missing",
                "pools.bad name"]:
      checkpoint key
      let got = carriedDaemonSettings(topology(@[key]))
      check got.uncarried == @[key]

  test "a daemon that does not report its pins is not asked either":
    var old = topology(@[])
    old.delete("host_config")
    check carriedDaemonSettings(old).uncarried.len == 1
    check carriedDaemonSettings(newJNull()).uncarried.len == 1

suite "the file the carried flags are left in":
  var dir: string
  setup:
    dir = createTempDir("repro-carried-", "")
  teardown:
    removeDir(dir)

  test "written, read back, and cleared":
    let socket = dir / "runquotad.sock"
    let args = @["--memory-bytes", "17179869184", "--pool", "gpu=2"]
    writeCarriedSettings(socket, args)
    check fileExists(carriedSettingsPath(socket))
    check getFilePermissions(carriedSettingsPath(socket)) ==
      {fpUserRead, fpUserWrite}
    let read = readCarriedSettings(socket)
    check read.warning == ""
    check read.args == args
    clearCarriedSettings(socket)
    check not fileExists(carriedSettingsPath(socket))
    check readCarriedSettings(socket).args.len == 0

  test "writing nothing removes what an earlier request left":
    let socket = dir / "runquotad.sock"
    writeCarriedSettings(socket, @["--cpu-milli", "4000"])
    writeCarriedSettings(socket, @[])
    check not fileExists(carriedSettingsPath(socket))

  test "anything but the three budget flags is not applied":
    let socket = dir / "runquotad.sock"
    for text in ["--host-config\n/tmp/evil.toml\n",
                 "--memory-bytes\n16GiB\n",
                 "--memory-bytes\n",
                 "--pool\ngpu\n",
                 "--pool\n../x=1\n",
                 "--memory-bytes\n1\n--socket\n/tmp/other\n"]:
      checkpoint text
      writeFile(carriedSettingsPath(socket), text)
      let read = readCarriedSettings(socket)
      check read.args.len == 0
      check read.warning.len > 0

suite "carried flags meet the auto-spawn's own":

  test "carried flags are added when the auto-spawn sets none":
    check withCarriedSettings(@[], @["--memory-bytes", "1", "--pool",
      "gpu=2"]) == @["--memory-bytes", "1", "--pool", "gpu=2"]

  test "an explicit override wins over the carried value of its flag":
    check withCarriedSettings(@["--memory-bytes", "8"],
      @["--memory-bytes", "16", "--cpu-milli", "4000"]) ==
      @["--memory-bytes", "8", "--cpu-milli", "4000"]
    check withCarriedSettings(@["--pool", "gpu=1"],
      @["--pool", "gpu=2", "--pool", "net=3"]) ==
      @["--pool", "gpu=1", "--pool", "net=3"]
